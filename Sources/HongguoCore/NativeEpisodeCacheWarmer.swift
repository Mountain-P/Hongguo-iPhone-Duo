// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Fully downloads a few upcoming episodes into the raw disk cache so advancing
/// to them plays without rebuffering, even at high speed. This complements the
/// opening warm in NativePlaybackPrefetch (which stages only the next episode's
/// first seconds into the hot cache for an instant start): the warmer keeps
/// filling whole episodes to disk in the background, yielding to foreground reads.
///
/// The active player owns the trigger, order and network/power/preview policy and
/// cancels the warmer when it scrolls away, pauses or the policy changes.
public actor NativeEpisodeCacheWarmer {
    private var task: Task<Void, Never>?
    private var activePlan: [String] = []
    /// ≤ 8 MiB per prefetch call (the stream's per-call ceiling).
    private let chunkBytes = 4 * 1024 * 1024

    public init() {}
    deinit { task?.cancel() }

    /// Downloads `episodeIDs` fully to disk, in order. Re-planning with the same
    /// list is a no-op; `allowed == false` or an empty list cancels. Best effort:
    /// an episode that fails to resolve is skipped, and a disk that cannot store
    /// chunks stops the whole plan quietly.
    public func warm(episodeIDs: [String], seriesID: String, service: any CatalogService,
                     allowed: Bool, rate: Float) {
        guard allowed, !episodeIDs.isEmpty else { cancel(); return }
        guard episodeIDs != activePlan || task == nil else { return }
        cancel()
        activePlan = episodeIDs
        let chunk = chunkBytes
        task = Task(priority: .background) {
            for episodeID in episodeIDs {
                if Task.isCancelled { return }
                do {
                    try await Self.cacheEpisode(seriesID: seriesID, episodeID: episodeID, service: service, chunk: chunk)
                } catch is CancellationError {
                    return
                } catch PlaybackPrefetchError.unsupported {
                    // No disk storage available: there is no point attempting the rest.
                    return
                } catch {
                    // A single episode's resolution or transfer failed; try the next one.
                    continue
                }
            }
        }
    }

    public func cancel() {
        activePlan = []
        task?.cancel()
        task = nil
    }

    /// Waits for the current plan to finish. Test support; production never awaits.
    func waitUntilIdle() async { await task?.value }

    private static func cacheEpisode(seriesID: String, episodeID: String,
                                     service: any CatalogService, chunk: Int) async throws {
        let source = try await NativePrefetchContext.$maximumBytes.withValue(NativePlaybackPrefetch.maximumPreparationBytes) {
            try await service.playback(seriesID: seriesID, episodeID: episodeID, fresh: false)
        }
        try Task.checkCancellation()
        // An already-staged offline file needs no network warming.
        if source.url.isFileURL { return }
        guard let stream = source.nativeStream, stream.totalLength > 0 else { return }
        try await PlaybackTransferContext.$isBackground.withValue(true) {
            var offset = 0
            while offset < stream.totalLength {
                try Task.checkCancellation()
                // Never compete with the foreground player's own reads.
                try await PlaybackNetworkPriority.shared.waitForForeground()
                let end = min(stream.totalLength, offset + chunk)
                try await prefetchWithBackoff(stream, range: offset..<end)
                offset = end
            }
        }
    }

    /// Mirrors the asset loader's read-ahead backoff. The warmer lives in Core and
    /// cannot import the playback loader, so the policy is kept in step here: retry
    /// a busy disk cache with short backoff and a briefly dropped connection twice,
    /// and give up immediately on a denial or absent storage.
    private static func prefetchWithBackoff(_ stream: NativeMediaStream, range: Range<Int>) async throws {
        var delay = Duration.milliseconds(50)
        var transportRetries = 0
        while true {
            try Task.checkCancellation()
            do {
                try await stream.prefetch(range: range)
                return
            } catch NativeMediaError.busy where delay <= .milliseconds(400) {
                try await Task.sleep(for: delay)
                delay *= 2
            } catch where transportRetries < 2 && PlaybackRecovery.shouldRetry(error, attempt: 0) {
                transportRetries += 1
                if transportRetries == 2 { try await Task.sleep(for: .seconds(1)) }
            }
        }
    }
}
