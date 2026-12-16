import Testing
import Foundation
import HongguoCore
@testable import HongguoPlayback

private actor BusyReadAheadProbe {
    private let failures: Int
    private let failure: NativeMediaError
    private(set) var requests: [Range<Int>] = []

    init(failures: Int, failure: NativeMediaError = .busy) {
        self.failures = failures
        self.failure = failure
    }

    func prefetch(_ range: Range<Int>) throws {
        requests.append(range)
        if requests.count <= failures { throw failure }
    }
}

@Suite struct NativeReadAheadTests {
    private let chunk = 512 * 1024

    @Test func aBusyCacheRetriesTheSameRangeWithNoNewDemand() async throws {
        let probe = BusyReadAheadProbe(failures: 2)
        let range = chunk..<(2 * chunk)
        try await NativeMediaAssetLoader.prefetchWithBackoff(range) { try await probe.prefetch($0) }
        #expect(await probe.requests == [range, range, range])
    }

    @Test func aCacheThatStaysBusyStopsAfterFourRetries() async {
        let probe = BusyReadAheadProbe(failures: 5)
        let range = chunk..<(2 * chunk)
        await #expect(throws: NativeMediaError.busy) {
            try await NativeMediaAssetLoader.prefetchWithBackoff(range) { try await probe.prefetch($0) }
        }
        #expect(await probe.requests == Array(repeating: range, count: 5))
    }

    @Test func aBriefNetworkDropRecoversTheSameRangeWithoutNewDemand() async throws {
        let probe = BusyReadAheadProbe(failures: 2, failure: .network)
        let range = chunk..<(2 * chunk)
        let clock = ContinuousClock()
        let start = clock.now
        try await NativeMediaAssetLoader.prefetchWithBackoff(range) { try await probe.prefetch($0) }
        #expect(await probe.requests == [range, range, range])
        #expect(start.duration(to: clock.now) >= .seconds(1))
    }

    @Test func persistentNetworkFailureStopsAfterTheDelayedRetry() async {
        let probe = BusyReadAheadProbe(failures: 3, failure: .network)
        let range = chunk..<(2 * chunk)
        await #expect(throws: NativeMediaError.network) {
            try await NativeMediaAssetLoader.prefetchWithBackoff(range) { try await probe.prefetch($0) }
        }
        #expect(await probe.requests == [range, range, range])
    }

    @Test func cancellingReadAheadDuringTheDelayDoesNotFetchAgain() async {
        let probe = BusyReadAheadProbe(failures: 2, failure: .network)
        let range = chunk..<(2 * chunk)
        let secondAttempt = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { secondAttempt.continuation.finish() }
            try await NativeMediaAssetLoader.prefetchWithBackoff(range) { range in
                do { try await probe.prefetch(range) }
                catch {
                    if await probe.requests.count == 2 { secondAttempt.continuation.yield(()) }
                    throw error
                }
            }
        }
        var attempts = secondAttempt.stream.makeAsyncIterator()
        _ = await attempts.next()
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await probe.requests == [range, range])
    }

    @Test(arguments: [403, 429])
    func deniedReadAheadDoesNotRetry(status: Int) async {
        let error = NativeMediaError.httpStatus(status)
        let probe = BusyReadAheadProbe(failures: 3, failure: error)
        let range = chunk..<(2 * chunk)
        await #expect(throws: error) {
            try await NativeMediaAssetLoader.prefetchWithBackoff(range) { try await probe.prefetch($0) }
        }
        #expect(await probe.requests == [range])
    }

    @Test(arguments: [(rate: Float(1), count: 4), (rate: Float(2), count: 8)])
    func memoryReadAheadStaysWithinItsRateBudgetFromAnUnalignedCursor(rate: Float, count: Int) throws {
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        let length = 10 * chunk
        let cursor = chunk + 1
        window.extend(after: cursor, totalLength: length, memoryOnly: true, playbackRate: rate)
        window.skipConsumedChunks(before: cursor)
        var confirmed: Range<Int>?
        for index in 1...count {
            let candidate = window.nextRange(after: confirmed, totalLength: length)
            let next = try #require(candidate)
            #expect(next == (index * chunk)..<((index + 1) * chunk))
            confirmed = next
        }
        let next = window.nextRange(after: confirmed, totalLength: length)
        #expect(next == nil)
    }

    @Test func fullItemCachingExtendsTheDiskWindowToTheEndOfTheFile() throws {
        let length = 200 * chunk            // 100 MiB, beyond the 64 MiB disk window cap
        // Without whole-item caching the disk window stays within its budget cap.
        var bounded = NativeMediaAssetLoader.ReadAheadWindow()
        bounded.extend(after: 0, totalLength: length, duration: 600)
        var boundedChunks = 0
        var confirmed: Range<Int>?
        while let next = bounded.nextRange(after: confirmed, totalLength: length) { confirmed = next; boundedChunks += 1 }
        #expect(boundedChunks < 200 && confirmed!.upperBound < length)
        // With whole-item caching the window covers every chunk through EOF.
        var whole = NativeMediaAssetLoader.ReadAheadWindow()
        whole.extend(after: 0, totalLength: length, cacheToEnd: true, duration: 600)
        var wholeChunks = 0
        confirmed = nil
        while let next = whole.nextRange(after: confirmed, totalLength: length) { confirmed = next; wholeChunks += 1 }
        #expect(wholeChunks == 200 && confirmed?.upperBound == length)
    }

    @Test func memoryOnlyReadAheadIgnoresWholeItemCaching() throws {
        let length = 200 * chunk
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        // cacheToEnd must not apply in memory-only mode: it stays within the small
        // in-memory budget so an unmetered-off / low-power session never bulk-downloads.
        window.extend(after: 0, totalLength: length, memoryOnly: true, cacheToEnd: true, playbackRate: 1)
        var chunks = 0
        var confirmed: Range<Int>?
        while let next = window.nextRange(after: confirmed, totalLength: length) { confirmed = next; chunks += 1 }
        #expect(chunks == 4)                // 2 MiB memory budget at 1x
    }

    @Test func temporaryFailureKeepsTheAttemptedChunkEligibleAtTheNextDemand() throws {
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        let length = 10 * chunk
        let initialDemandEnd = chunk + 1
        window.extend(after: initialDemandEnd, totalLength: length)
        window.skipConsumedChunks(before: initialDemandEnd)
        let firstAttempt = window.nextRange(after: nil, totalLength: length)
        let first = try #require(firstAttempt)
        #expect(first == chunk..<(2 * chunk))

        // A failed worker returns without confirming that first range. Playback can
        // deliver another slice in the same chunk before the next speculative run.
        let laterDemandEnd = chunk + chunk / 2
        window.extend(after: laterDemandEnd, totalLength: length)
        window.skipConsumedChunks(before: laterDemandEnd)
        let retryAttempt = window.nextRange(after: nil, totalLength: length)
        let retried = try #require(retryAttempt)
        #expect(retried == first)
        let next = window.nextRange(after: retried, totalLength: length)
        #expect(next == (2 * chunk)..<(3 * chunk))
    }

    @Test func laterDemandDoesNotRetryChunksPlaybackHasAlreadyConsumed() throws {
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        let length = 10 * chunk
        window.extend(after: 1, totalLength: length)
        let attempted = window.nextRange(after: nil, totalLength: length)
        #expect(attempted == 0..<chunk)

        window.extend(after: chunk + 1, totalLength: length)
        window.skipConsumedChunks(before: chunk + 1)
        let next = window.nextRange(after: nil, totalLength: length)
        #expect(next == chunk..<(2 * chunk))
    }

    @Test func aLateReadAheadCompletionCannotMoveTheWindowBehindPlayback() throws {
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        let length = 10 * chunk
        window.extend(after: 1, totalLength: length)
        let first = window.nextRange(after: nil, totalLength: length)
        let attempted = try #require(first)

        let demandEnd = 3 * chunk + 1
        window.extend(after: demandEnd, totalLength: length)
        window.skipConsumedChunks(before: demandEnd)
        let next = window.nextRange(after: attempted, totalLength: length)
        #expect(next == (3 * chunk)..<(4 * chunk))
    }

    @Test func confirmingTheFinalPartialChunkFinishesTheWindow() throws {
        var window = NativeMediaAssetLoader.ReadAheadWindow()
        let length = chunk + 120
        window.extend(after: chunk + 1, totalLength: length)
        window.skipConsumedChunks(before: chunk + 1)
        let finalAttempt = window.nextRange(after: nil, totalLength: length)
        let final = try #require(finalAttempt)
        #expect(final == chunk..<length)
        let next = window.nextRange(after: final, totalLength: length)
        #expect(next == nil)
        #expect(!window.hasPendingRange)
    }
}
