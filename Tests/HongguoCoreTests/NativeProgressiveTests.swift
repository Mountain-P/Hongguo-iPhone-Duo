// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import Testing
@testable import HongguoCore

private actor ProgressiveBytes: NativeRangeFetching {
    let bytes: Data
    var ranges: [Range<Int>] = []
    var changeAfter: Int?
    var delay = false
    var delayDuration = Duration.milliseconds(50)
    var cancellations = 0
    var failure: (any Error)?
    private let beforeFetch: (@Sendable () async throws -> Void)?
    init(_ bytes: Data, beforeFetch: (@Sendable () async throws -> Void)? = nil) {
        self.bytes = bytes; self.beforeFetch = beforeFetch
    }
    func setChanged() { changeAfter = ranges.count }
    func setDelay(_ duration: Duration = .milliseconds(50)) { delay = true; delayDuration = duration }
    func setFailure(_ error: (any Error)?) { failure = error }
    func fetch(range: Range<Int>) async throws -> NativeRangeResponse {
        ranges.append(range)
        do {
            try await beforeFetch?()
            if delay { try await Task.sleep(for: delayDuration) }
        } catch is CancellationError {
            cancellations += 1
            throw CancellationError()
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        let actual = range.lowerBound..<min(bytes.count, range.upperBound)
        return NativeRangeResponse(data: bytes.subdata(in: actual), range: actual, totalLength: bytes.count,
            validators: .init(etag: changeAfter.map { ranges.count > $0 } == true ? "changed" : "fixture"))
    }
}

struct NativeProgressiveTests {
    private func source(key: Data? = nil) -> NativeMediaSource {
        .init(url: URL(string: "https://unit.fqnovelvod.com/video.mp4")!, contentKey: key, userAgent: "Fixture", codec: "h264", quality: "1080p")
    }

    private func waitForFetch(_ count: Int, on fixture: ProgressiveBytes) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await fixture.ranges.count < count {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func foregroundReadersShareOneRetriedChunkAndDeliverTheRequestedBytesExactlyOnce() async throws {
        let chunk = 512 * 1024
        let payload = Data((0..<(2 * chunk)).map { UInt8(truncatingIfNeeded: $0) })
        let fixture = streamFixture(payload: payload, samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let first = (chunk - 12)..<chunk, crossing = (chunk - 12)..<(chunk + 35)
        #expect(try await stream.read(range: first) == fixture.data.subdata(in: first))
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.network)
        let reader = Task { try await stream.read(range: crossing, retriesTransientReads: true) }
        try await waitForFetch(before + 1, on: bytes)
        let overlapping = (chunk + 5)..<(chunk + 23)
        async let other = stream.read(range: overlapping, retriesTransientReads: true)
        let cancelled = Task { try await stream.read(range: crossing, retriesTransientReads: true) }
        let joinDeadline = ContinuousClock.now + .seconds(3)
        while await stream.pendingReaderCount < 3 || !stream.transferSnapshot.isRetryingForegroundRead {
            guard ContinuousClock.now < joinDeadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(stream.transferSnapshot.isRetryingForegroundRead)
        #expect(stream.transferSnapshot.lastValidatedForegroundRequestStartedAt == nil)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await bytes.setFailure(nil)
        let output = try await reader.value
        let overlap = try await other
        #expect(output == fixture.data.subdata(in: crossing))
        #expect(overlap == fixture.data.subdata(in: overlapping))
        #expect(!stream.transferSnapshot.isRetryingForegroundRead)
        let onlineStart = try #require(stream.transferSnapshot.lastValidatedForegroundRequestStartedAt)
        _ = try await stream.read(range: overlapping, retriesTransientReads: true)
        #expect(stream.transferSnapshot.lastValidatedForegroundRequestStartedAt == onlineStart)
        let fetched = await bytes.ranges.dropFirst(before)
        #expect(Array(fetched) == Array(repeating: chunk..<(2 * chunk), count: 2))
    }

    @Test(arguments: [401, 403, 429])
    func foregroundReadDoesNotRetryDeniedStatus(_ status: Int) async throws {
        let fixture = streamFixture(payload: Data(count: 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.httpStatus(status))
        await #expect(throws: NativeMediaError.httpStatus(status)) {
            try await stream.read(range: 600_000..<600_017, retriesTransientReads: true)
        }
        #expect(await bytes.ranges.count == before + 1)
    }

    @Test func changedVersionDuringForegroundRetryStopsWithoutDeliveringTheNewBytes() async throws {
        let fixture = streamFixture(payload: Data(count: 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.network)
        let reader = Task { try await stream.read(range: 600_000..<600_017, retriesTransientReads: true) }
        try await waitForFetch(before + 1, on: bytes)
        await bytes.setChanged()
        await bytes.setFailure(nil)
        await #expect(throws: NativeProgressiveError.changedSource) { try await reader.value }
        #expect(await bytes.ranges.count == before + 2)
    }

    @Test func cancellingLastForegroundWaiterStopsScheduledRetry() async throws {
        let fixture = streamFixture(payload: Data(count: 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.network)
        let reader = Task { try await stream.read(range: 600_000..<600_017, retriesTransientReads: true) }
        try await waitForFetch(before + 1, on: bytes)
        reader.cancel()
        await #expect(throws: CancellationError.self) { try await reader.value }
        try await Task.sleep(for: .milliseconds(650))
        #expect(await bytes.ranges.count == before + 1)
    }

    @Test func persistentlyUnavailableForegroundChunkStopsAfterFourRetries() async throws {
        let fixture = streamFixture(payload: Data(count: 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.httpStatus(503))
        await #expect(throws: NativeMediaError.httpStatus(503)) {
            try await stream.read(range: 600_000..<600_017, retriesTransientReads: true)
        }
        #expect(await bytes.ranges.count == before + 5)
    }

    @Test func foregroundRetryDeadlineAlsoCancelsASlowNetworkAttempt() async throws {
        let fixture = streamFixture(payload: Data(count: 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        let before = await bytes.ranges.count
        await bytes.setFailure(NativeMediaError.network)
        let start = ContinuousClock.now
        let reader = Task { try await stream.read(range: 600_000..<600_017, retriesTransientReads: true) }
        try await waitForFetch(before + 1, on: bytes)
        await bytes.setDelay(.seconds(60))
        await #expect(throws: NativeMediaError.network) { try await reader.value }
        let elapsed = start.duration(to: .now)
        #expect(elapsed >= .seconds(8))
        #expect(elapsed < .seconds(12))
        #expect(await bytes.cancellations == 1)
        #expect(await bytes.ranges.count == before + 2)
    }

    @Test(arguments: [false, true])
    func testedDirectMirrorIsTriedFirstAndCanFailBack(_ directFails: Bool) async throws {
        let fixture = streamFixture(payload: Data([1, 2, 3]), samples: 1)
        let directBytes = ProgressiveBytes(fixture.data), routedBytes = ProgressiveBytes(fixture.data)
        let direct = NativeMediaSource(url: URL(string: "https://v11-reading-videocdn302.qznovelvod.com/file.mp4")!,
                                       contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p")
        let routed = NativeMediaSource(url: URL(string: "https://v5-reading-video-b.qznovelvod.com/file.mp4")!,
                                       contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p", alternateSources: [direct])
        if directFails { await directBytes.setFailure(NativeProgressiveError.changedSource) }
        let media = NativeProgressiveMedia(makeFetcher: { $0.url == direct.url ? directBytes : routedBytes })
        let stream = try await media.preparePlayback(source: routed, episodeID: "123", fresh: false)
        #expect(try await stream.read(range: 0..<fixture.data.count) == fixture.data)
        #expect(await directBytes.ranges.count == 1)
        #expect(await routedBytes.ranges.count == (directFails ? 1 : 0))
    }

    @Test func aRejectedRouteCanUseItsMirrorButDenialAndPrefetchStop() async throws {
        let fixture = streamFixture(payload: Data([1, 2, 3]), samples: 1)
        let primaryBytes = ProgressiveBytes(fixture.data), backupBytes = ProgressiveBytes(fixture.data)
        let backup = source()
        let primary = NativeMediaSource(url: URL(string: "https://primary.qznovelvod.com/file.mp4")!,
                                        contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p", alternateSources: [backup])
        let media = NativeProgressiveMedia(makeFetcher: { $0.url == primary.url ? primaryBytes : backupBytes })
        await primaryBytes.setFailure(CatalogError.httpStatus(403))
        await #expect(throws: CatalogError.httpStatus(403)) {
            try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
        }
        await primaryBytes.setFailure(NativeMediaError.unsafeURL)
        await #expect(throws: NativeMediaError.unsafeURL) {
            try await NativePrefetchContext.$maximumBytes.withValue(1_048_576) {
                try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
            }
        }
        #expect(await backupBytes.ranges.isEmpty)
        let stream = try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
        #expect(try await stream.read(range: 0..<fixture.data.count) == fixture.data)
        #expect(await backupBytes.ranges.count == 1)
    }

    enum RouteFailure: CaseIterable, Sendable { case validatorChanged, unsafeURL, starvation }

    @Test(arguments: RouteFailure.allCases)
    func freshPreparationAvoidsTheHostThatFailedMidstream(_ failure: RouteFailure) async throws {
        let primaryFixture = streamFixture(payload: Data(repeating: 0x11, count: 900_000), samples: 1)
        let backupFixture = streamFixture(payload: Data(repeating: 0x22, count: 900_000), samples: 1)
        let primaryBytes = ProgressiveBytes(primaryFixture.data), backupBytes = ProgressiveBytes(backupFixture.data)
        let backup = source()
        let primary = NativeMediaSource(url: URL(string: "https://primary.qznovelvod.com/file.mp4")!,
                                        contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p", alternateSources: [backup])
        let clock = ProgressiveClock()
        let media = NativeProgressiveMedia(now: { clock.now }, makeFetcher: { $0.url == primary.url ? primaryBytes : backupBytes })
        let original = try await media.preparePlayback(source: primary, episodeID: "123", fresh: false)
        let range = 600_000..<600_020
        switch failure {
        case .validatorChanged:
            await primaryBytes.setChanged()
            await #expect(throws: NativeProgressiveError.changedSource) { try await original.read(range: range) }
        case .unsafeURL:
            await primaryBytes.setFailure(NativeMediaError.unsafeURL)
            await #expect(throws: NativeMediaError.unsafeURL) { try await original.read(range: range) }
            await primaryBytes.setFailure(nil)
        case .starvation:
            original.noteBufferStarvation()
        }
        let recoverableError = await original.recoverableTerminalError
        #expect((recoverableError != nil) == (failure != .starvation))
        let primaryRequests = failure == .starvation ? 1 : 2
        #expect(await primaryBytes.ranges.count == primaryRequests)
        #expect(await backupBytes.ranges.isEmpty)

        let recovered = try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
        #expect(recovered != original)
        #expect(try await recovered.read(range: range) == backupFixture.data.subdata(in: range))
        #expect(await primaryBytes.ranges.count == primaryRequests)
        #expect(await backupBytes.ranges.count == 2)

        _ = try await media.preparePlayback(source: primary, episodeID: "124", fresh: true)
        #expect(await primaryBytes.ranges.count == primaryRequests + 1)
        clock.advance(61)
        _ = try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
        #expect(await primaryBytes.ranges.count == primaryRequests + 2)
    }

    @Test func preparationFetchesOnlyPrefixAndFirstReadsUseThatPrefix() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x55, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        #expect(await bytes.ranges == [0..<(256 * 1024)])
        #expect(stream.totalLength == fixture.data.count)
        #expect(stream.assetURL.scheme == "hongguo-native")
        #expect(try await stream.read(range: 0..<1024) == fixture.data.prefix(1024))
        #expect(await bytes.ranges.count == 1)
        let offset = 700_000
        #expect(try await stream.read(range: offset..<(offset + 127)) == fixture.data.subdata(in: offset..<(offset + 127)))
        #expect(await bytes.ranges.count == 2)
        _ = try await stream.read(range: offset..<(offset + 20))
        #expect(await bytes.ranges.count == 2)
    }

    @Test func largeMoovIsSupplementedAndEOFIsClampedDuringPreparation() async throws {
        var size = UInt32(300_008).bigEndian
        let padding = withUnsafeBytes(of: &size) { Data($0) } + Data("free".utf8) + Data(count: 300_000)
        let fixture = streamFixture(payload: Data(repeating: 7, count: 400_000), samples: 1, extraTable: padding)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        #expect(await bytes.ranges.count == 2)
        #expect(await bytes.ranges[1].lowerBound == 256 * 1024)
        #expect(try await stream.read(range: 0..<300_100) == fixture.data.prefix(300_100))
        let small = streamFixture(payload: Data([1, 2, 3]), samples: 1)
        let tiny = try await NativeProgressiveMedia().prepare(source: source(), fetcher: ProgressiveBytes(small.data))
        #expect(tiny.totalLength == small.data.count)
        #expect(try await tiny.read(range: 0..<small.data.count) == small.data)
        #expect(try await tiny.read(range: small.data.count..<small.data.count).isEmpty)
    }

    @Test func requestedChunksMatchWholeCENCDecryption() async throws {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c"), iv = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        let ciphertext = hex("874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff")
        let fixture = streamFixture(payload: ciphertext, iv: iv, samples: 3, external: true)
        let stream = try await NativeProgressiveMedia().prepare(source: source(key: key), fetcher: ProgressiveBytes(fixture.data))
        let whole = try NativeMP4.decrypt(data: fixture.data, contentKey: key, codec: "h264")
        for range in [0..<17, 13..<fixture.data.count, fixture.media[1]] {
            #expect(try await stream.read(range: range) == whole.subdata(in: range))
        }
    }

    @Test func externalAuxiliaryBytesAreFetchedWithoutDownloadingTheMedia() async throws {
        let key = hex("2b7e151628aed2a6abf7158809cf4f3c"), iv = hex("f0f1f2f3f4f5f6f7f8f9fafbfcfdfeff")
        let ciphertext = hex("874d6191b620e3261bef6864990db6ce9806f66b7970fdff8617187bb9fffdff")
        var size = UInt32(300_008).bigEndian
        let padding = withUnsafeBytes(of: &size) { Data($0) } + Data("free".utf8) + Data(count: 300_000)
        let fixture = streamFixture(payload: ciphertext, iv: iv, samples: 3, external: true, extraTable: padding)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(key: key), fetcher: bytes)
        let ranges = await bytes.ranges
        let auxiliary = try #require(fixture.auxiliary)
        #expect(ranges.count >= 3)
        #expect(ranges.dropFirst(2).allSatisfy { $0.lowerBound >= auxiliary.lowerBound && $0.upperBound <= auxiliary.upperBound })
        #expect(ranges.last?.upperBound == auxiliary.upperBound)
        #expect(ranges.allSatisfy { $0.upperBound <= auxiliary.upperBound })
        let whole = try NativeMP4.decrypt(data: fixture.data, contentKey: key, codec: "h264")
        #expect(try await stream.read(range: fixture.media[1]) == whole.subdata(in: fixture.media[1]))
    }

    @Test func chunkCacheEvictsLeastRecentlyUsedDataAndRejectsChangedObject() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x55, count: 11 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        for index in 1...18 { _ = try await stream.read(range: (index * 524_288)..<(index * 524_288 + 16)) }
        #expect(await bytes.ranges.count == 19)
        _ = try await stream.read(range: 524_288..<(524_288 + 16))
        #expect(await bytes.ranges.count == 20)
        await bytes.setChanged()
        await #expect(throws: NativeProgressiveError.changedSource) { try await stream.read(range: 10_000_000..<10_000_001) }
        let count = await bytes.ranges.count
        await #expect(throws: NativeProgressiveError.changedSource) { try await stream.read(range: 600_000..<600_001) }
        #expect(await bytes.ranges.count == count)
    }

    @Test func cancellationOfOneReadDoesNotCancelAnotherRead() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x22, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        await bytes.setDelay()
        let cancelled = Task { try await stream.read(range: 600_000..<600_020) }
        let retained = Task { try await stream.read(range: 1_200_000..<1_200_020) }
        try await Task.sleep(for: .milliseconds(10)); cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await retained.value == fixture.data.subdata(in: 1_200_000..<1_200_020))
    }

    @Test func overlappingReadsShareOneChunkAndOneCancelledWaiterDoesNotCancelIt() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x31, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        await bytes.setDelay()
        let cancelled = Task { try await stream.read(range: 600_000..<600_020) }
        let retained = Task { try await stream.read(range: 600_010..<600_040) }
        try await waitForReaders(2, in: stream)
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await retained.value == fixture.data.subdata(in: 600_010..<600_040))
        #expect(await bytes.ranges == [0..<(256 * 1024), 524_288..<1_048_576])
        #expect(await bytes.cancellations == 0)
    }

    @Test func cancellingEveryWaiterCancelsTheSharedFetchAndAllowsAnotherRead() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x32, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        await bytes.setDelay()
        let first = Task { try await stream.read(range: 600_000..<600_020) }
        let second = Task { try await stream.read(range: 600_010..<600_040) }
        try await waitForReaders(2, in: stream)
        first.cancel(); second.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await #expect(throws: CancellationError.self) { try await second.value }
        for _ in 0..<100 {
            if await bytes.cancellations > 0 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await bytes.cancellations == 1)
        #expect(try await stream.read(range: 600_000..<600_020) == fixture.data.subdata(in: 600_000..<600_020))
        #expect(await bytes.ranges.count == 3)
    }

    @Test func reusablePrefixHonorsLRUTTLFreshAndClear() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x33, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let clock = ProgressiveClock()
        let media = NativeProgressiveMedia(now: { clock.now }, makeFetcher: { _ in bytes })
        let first = try await media.prepare(source: source(), episodeID: "1")
        #expect(try await media.prepare(source: source(), episodeID: "1") == first)
        #expect(await bytes.ranges.count == 1)
        _ = try await media.prepare(source: source(), episodeID: "2")
        _ = try await media.prepare(source: source(), episodeID: "3")
        #expect(await media.reusableEntryCount == 2)
        let evicted = try await media.prepare(source: source(), episodeID: "1")
        #expect(evicted != first)
        let fresh = try await media.prepare(source: source(), episodeID: "1", fresh: true)
        #expect(fresh != evicted)
        clock.advance(31)
        let expired = try await media.prepare(source: source(), episodeID: "1")
        #expect(expired != fresh)
        await media.clearReusableCache()
        #expect(await media.reusableEntryCount == 0)
        #expect(try await media.prepare(source: source(), episodeID: "1") != expired)
        #expect(await bytes.ranges.count == 7)
    }

    @Test func reusablePrefixSeparatesQualityPoliciesWhenTheirExactMediaVariantMatches() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x32, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let media = NativeProgressiveMedia(makeFetcher: { _ in bytes })
        let automatic = source()
        let saverFallback = NativeMediaSource(url: automatic.url, contentKey: automatic.contentKey,
            userAgent: automatic.userAgent, codec: automatic.codec, quality: automatic.quality,
            preference: .dataSaver, qualityFallback: true)
        let first = try await media.prepare(source: automatic, episodeID: "1")
        let second = try await media.prepare(source: saverFallback, episodeID: "1")
        #expect(first != second)
        #expect(first.variant.preference == .automatic)
        #expect(second.variant.preference == .dataSaver)
        #expect(second.variant.quality == first.variant.quality)
        #expect(second.variant.qualityFallback)
        #expect(try await media.prepare(source: automatic, episodeID: "1") == first)
        #expect(try await media.prepare(source: saverFallback, episodeID: "1") == second)
        #expect(await bytes.ranges.count == 2)
        #expect(await media.reusableEntryCount == 2)
    }

    @Test func preparationBudgetStopsBeforeFetchingAnOversizedIndex() async throws {
        var size = UInt32(1_100_008).bigEndian
        let padding = withUnsafeBytes(of: &size) { Data($0) } + Data("free".utf8) + Data(count: 1_100_000)
        let fixture = streamFixture(payload: Data(repeating: 0x34, count: 2 * 1024 * 1024), samples: 1, extraTable: padding)
        let bytes = ProgressiveBytes(fixture.data)
        await #expect(throws: PlaybackPrefetchError.budgetExceeded) {
            try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes,
                byteLimit: NativePlaybackPrefetch.maximumPreparationBytes)
        }
        #expect(await bytes.ranges == [0..<(256 * 1024)])
    }

    @Test func deniedOrChangedStreamsAreNotReused() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x35, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let media = NativeProgressiveMedia(makeFetcher: { _ in bytes })
        let original = try await media.prepare(source: source(), episodeID: "1")
        await bytes.setChanged()
        await #expect(throws: NativeProgressiveError.changedSource) { try await original.read(range: 600_000..<600_020) }
        let replacement = try await media.prepare(source: source(), episodeID: "1")
        #expect(replacement != original)
        #expect(await bytes.ranges.count == 3)
    }

    @Test func reusablePreparationIsBoundToTheExactSourceAndOversizedHeadersAreNotRetained() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x36, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let media = NativeProgressiveMedia(makeFetcher: { _ in bytes })
        let first = try await media.prepare(source: source(), episodeID: "1")
        let other = NativeMediaSource(url: URL(string: "https://unit.fqnovelvod.com/other.mp4")!, contentKey: nil,
                                      userAgent: "Fixture", codec: "h264", quality: "1080p")
        #expect(try await media.prepare(source: other, episodeID: "1") != first)
        #expect(await bytes.ranges.count == 2)
        await media.clearReusableCache()
        #expect(try await first.read(range: 0..<100) == fixture.data.prefix(100))

        var size = UInt32(2_200_008).bigEndian
        let padding = withUnsafeBytes(of: &size) { Data($0) } + Data("free".utf8) + Data(count: 2_200_000)
        let large = streamFixture(payload: Data(repeating: 0x37, count: 3 * 1024 * 1024), samples: 1, extraTable: padding)
        let largeBytes = ProgressiveBytes(large.data)
        let limited = NativeProgressiveMedia(makeFetcher: { _ in largeBytes })
        let stream = try await limited.prepare(source: source(), episodeID: "1")
        #expect(stream.preparationByteCount > NativeProgressiveMedia.maximumReusablePreparationBytes)
        #expect(await limited.reusableEntryCount == 0)
    }

    @Test func validatorFailureFailsEveryPendingChunkAndPreventsFurtherPrefixReads() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x38, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        await bytes.setChanged(); await bytes.setDelay()
        let first = Task { try await stream.read(range: 600_000..<600_020) }
        let second = Task { try await stream.read(range: 1_200_000..<1_200_020) }
        await #expect(throws: NativeProgressiveError.changedSource) { try await first.value }
        await #expect(throws: NativeProgressiveError.changedSource) { try await second.value }
        await #expect(throws: NativeProgressiveError.changedSource) { try await stream.read(range: 0..<100) }
    }

    @Test func authorizationDenialEvictsReusableStreamAndUnsupportedRangesStopCachedReads() async throws {
        let fixture = streamFixture(payload: Data(repeating: 0x39, count: 2 * 1024 * 1024), samples: 1)
        let bytes = ProgressiveBytes(fixture.data)
        let media = NativeProgressiveMedia(makeFetcher: { _ in bytes })
        let stream = try await media.prepare(source: source(), episodeID: "1")
        await bytes.setFailure(CatalogError.httpStatus(403))
        await #expect(throws: CatalogError.httpStatus(403)) { try await stream.read(range: 600_000..<600_020) }
        await #expect(throws: CatalogError.httpStatus(403)) { try await media.prepare(source: source(), episodeID: "1") }
        #expect(await media.reusableEntryCount == 0)
        #expect(await bytes.ranges.count == 3)

        let unsupported = ProgressiveBytes(fixture.data)
        let other = try await NativeProgressiveMedia().prepare(source: source(), fetcher: unsupported)
        await unsupported.setFailure(NativeProgressiveError.unsupportedRange)
        await #expect(throws: NativeProgressiveError.unsupportedRange) { try await other.read(range: 600_000..<600_020) }
        await #expect(throws: NativeProgressiveError.unsupportedRange) { try await other.read(range: 0..<100) }
    }

    @Test func rangeHeadersRejectIgnoredRangesMismatchesAndDenialBeforeBody() throws {
        func response(_ status: Int, _ headers: [String: String]) -> HTTPURLResponse {
            HTTPURLResponse(url: source().url, statusCode: status, httpVersion: nil, headerFields: headers)!
        }
        let correct = ["Content-Range": "bytes 0-15/100", "Content-Length": "16", "ETag": "one"]
        let parsed = try NativeRangeHeaders.parse(response(206, correct), requested: 0..<16, knownTotal: nil, validators: nil)
        #expect(parsed.range == 0..<16)
        #expect(throws: NativeProgressiveError.unsupportedRange) { try NativeRangeHeaders.parse(response(200, correct), requested: 0..<16, knownTotal: nil, validators: nil) }
        #expect(throws: CatalogError.httpStatus(403)) { try NativeRangeHeaders.parse(response(403, ["Content-Type": "application/json", "Content-Length": "999999999"]), requested: 0..<16, knownTotal: nil, validators: nil) }
        #expect(throws: NativeProgressiveError.changedSource) { try NativeRangeHeaders.parse(response(206, correct), requested: 0..<16, knownTotal: 101, validators: nil) }
        #expect(throws: NativeProgressiveError.changedSource) { try NativeRangeHeaders.parse(response(206, correct), requested: 0..<16, knownTotal: 100, validators: .init(etag: "other")) }
        for header in ["bytes 1-16/100", "bytes 0-14/100", "bytes 0-15/*", "bytes 0-15/0", "bytes 0-15/99999999999999999999999999999"] {
            #expect(throws: NativeProgressiveError.invalidRange) { try NativeRangeHeaders.parse(response(206, ["Content-Range": header]), requested: 0..<16, knownTotal: nil, validators: nil) }
        }
    }

    private func hex(_ value: String) -> Data {
        Data(stride(from: 0, to: value.count, by: 2).map { offset in
            let start = value.index(value.startIndex, offsetBy: offset)
            return UInt8(value[start..<value.index(start, offsetBy: 2)], radix: 16)!
        })
    }

    private func waitForReaders(_ count: Int, in stream: NativeMediaStream) async throws {
        for _ in 0..<500 {
            if await stream.pendingReaderCount >= count { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(await stream.pendingReaderCount >= count)
    }
}

private final class ProgressiveClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSince1970: 1_000)
    var now: Date { lock.withLock { value } }
    func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }

}

/// A single waiting task, released by either a test event or task-group cancellation.
private struct RecoveryRaceGate: Sendable {
    private let signal = AsyncStream<Void>.makeStream()
    func open() { signal.continuation.yield(()); signal.continuation.finish() }
    func wait() async throws {
        var events = signal.stream.makeAsyncIterator()
        guard await events.next() != nil else { throw CancellationError() }
        try Task.checkCancellation()
    }
}

struct NativeRecoveryRaceTests {
    private func source() -> NativeMediaSource {
        .init(url: URL(string: "https://race-backup.fqnovelvod.com/video.mp4")!, contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p")
    }
    @Test(arguments: [false, true])
    func foregroundRacesBoundedIndependentStreamsAndCancelsTheSlowLoser(fresh: Bool) async throws {
        let primaryStarted = RecoveryRaceGate(), holdPrimary = RecoveryRaceGate()
        let firstBytes = ProgressiveBytes(streamFixture(payload: Data(repeating: 0x11, count: 400_000), samples: 1).data) {
            primaryStarted.open()
            try await holdPrimary.wait()
        }
        let fastFixture = streamFixture(payload: Data(repeating: 0x22, count: 400_000), samples: 1)
        let fastBytes = ProgressiveBytes(fastFixture.data)
        let backup = source()
        let primary = NativeMediaSource(url: URL(string: "https://race-delayed.qznovelvod.com/file.mp4")!,
            contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p", alternateSources: [backup])
        let media = NativeProgressiveMedia(waitForAlternate: { try await primaryStarted.wait() },
                                          makeFetcher: { $0.url == primary.url ? firstBytes : fastBytes })
        let stream = try await PlaybackTransferContext.$raceAlternates.withValue(true) {
            try await media.preparePlayback(source: primary, episodeID: "123", fresh: fresh)
        }
        #expect(try await stream.read(range: 0..<fastFixture.data.count) == fastFixture.data)
        #expect(await firstBytes.cancellations == 1)
        #expect(await firstBytes.ranges.count == 1)
    }

    @Test func streamDistinguishesPermanentDenialFromRecoverableRouteFailure() async throws {
        let bytes = ProgressiveBytes(streamFixture(payload: Data(repeating: 1, count: 900_000), samples: 1).data)
        let stream = try await NativeProgressiveMedia().prepare(source: source(), fetcher: bytes)
        await bytes.setFailure(CatalogError.httpStatus(403))
        await #expect(throws: CatalogError.httpStatus(403)) { try await stream.read(range: 600_000..<600_020) }
        #expect(await stream.recoverableTerminalError == nil)
        #expect(await stream.unrecoverableTerminalError as? CatalogError == .httpStatus(403))
    }

    @Test func recoveryRaceDoesNotRetryAnExplicitProviderDenial() async throws {
        let alternateWaiting = RecoveryRaceGate(), releaseAlternate = RecoveryRaceGate()
        let fixture = streamFixture(payload: Data([1,2,3]), samples: 1)
        let bytes = ProgressiveBytes(fixture.data) { try await alternateWaiting.wait() }
        let backupBytes = ProgressiveBytes(fixture.data)
        await bytes.setFailure(CatalogError.httpStatus(403))
        let backup = source()
        let primary = NativeMediaSource(url: URL(string: "https://race-denial.qznovelvod.com/file.mp4")!,
            contentKey: nil, userAgent: "Fixture", codec: "h264", quality: "1080p", alternateSources: [backup])
        let media = NativeProgressiveMedia(waitForAlternate: {
            alternateWaiting.open()
            try await releaseAlternate.wait()
        }, makeFetcher: { $0.url == primary.url ? bytes : backupBytes })
        await #expect(throws: CatalogError.httpStatus(403)) {
            try await PlaybackTransferContext.$raceAlternates.withValue(true) {
                try await media.preparePlayback(source: primary, episodeID: "123", fresh: true)
            }
        }
        #expect(await bytes.ranges.count == 1)
        #expect(await backupBytes.ranges.isEmpty)
    }

}
