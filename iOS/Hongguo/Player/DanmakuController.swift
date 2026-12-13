import Foundation
import HongguoCore

/// Loads and holds the official danmaku track for the episode currently playing.
/// One fetch per (series, episode); switching episodes replaces the track, and
/// disabling danmaku cancels any in-flight fetch.
@MainActor
final class DanmakuController: ObservableObject {
    @Published private(set) var comments: [DanmakuComment] = []
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false

    private var task: Task<Void, Never>?
    private var loadedKey: String?

    /// Ensure the track for this episode is loaded. Cheap to call repeatedly: it only
    /// refetches when the episode actually changes.
    func ensureLoaded(seriesID: String, vid: String, durationMs: Int) {
        let key = seriesID + ":" + vid
        guard key != loadedKey else { return }
        task?.cancel()
        loadedKey = key
        comments = []
        failed = false
        isLoading = true
        task = Task { [weak self] in
            do {
                let track = try await NativeDanmakuService().fetch(seriesID: seriesID, vid: vid, durationMs: durationMs)
                try Task.checkCancellation()
                guard let self, self.loadedKey == key else { return }
                self.comments = track.comments
                self.isLoading = false
            } catch is CancellationError {
            } catch {
                guard let self, self.loadedKey == key else { return }
                self.failed = true
                self.isLoading = false
            }
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        loadedKey = nil
        comments = []
        isLoading = false
        failed = false
    }
}
