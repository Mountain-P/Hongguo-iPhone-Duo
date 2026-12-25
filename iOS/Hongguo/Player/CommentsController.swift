import Foundation
import HongguoCore

/// Loads and holds the official comment list for the episode currently playing,
/// one page at a time. One list per (series, episode); switching episodes replaces it.
@MainActor
final class CommentsController: ObservableObject {
    @Published private(set) var comments: [EpisodeComment] = []
    @Published private(set) var total = 0
    @Published private(set) var hasMore = false
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var failed = false

    private var task: Task<Void, Never>?
    private var loadedKey: String?
    private var cursor = ""
    private var seen = Set<String>()

    /// Ensure the first page for this episode is loaded. Cheap to call repeatedly: it only
    /// refetches when the episode actually changes.
    func ensureLoaded(seriesID: String, vid: String) {
        let key = seriesID + ":" + vid
        guard key != loadedKey else { return }
        task?.cancel()
        loadedKey = key
        cursor = ""
        seen = []
        comments = []
        total = 0
        hasMore = false
        failed = false
        isLoading = true
        isLoadingMore = false
        task = Task { [weak self] in
            await self?.fetch(seriesID: seriesID, vid: vid, key: key, firstPage: true)
        }
    }

    func loadMore() {
        guard let key = loadedKey, hasMore, !isLoading, !isLoadingMore else { return }
        let parts = key.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return }
        let (seriesID, vid) = (String(parts[0]), String(parts[1]))
        isLoadingMore = true
        task = Task { [weak self] in
            await self?.fetch(seriesID: seriesID, vid: vid, key: key, firstPage: false)
        }
    }

    private func fetch(seriesID: String, vid: String, key: String, firstPage: Bool) async {
        do {
            let page = try await NativeCommentService().page(seriesID: seriesID, vid: vid, cursor: cursor)
            try Task.checkCancellation()
            guard loadedKey == key else { return }
            let fresh = page.comments.filter { seen.insert($0.id).inserted }
            comments.append(contentsOf: fresh)
            cursor = page.cursor
            hasMore = page.hasMore
            if page.total > total { total = page.total }
            isLoading = false
            isLoadingMore = false
        } catch is CancellationError {
        } catch {
            guard loadedKey == key else { return }
            if firstPage { failed = true }
            hasMore = false
            isLoading = false
            isLoadingMore = false
        }
    }

    func clear() {
        task?.cancel()
        task = nil
        loadedKey = nil
        cursor = ""
        seen = []
        comments = []
        total = 0
        hasMore = false
        isLoading = false
        isLoadingMore = false
        failed = false
    }
}
