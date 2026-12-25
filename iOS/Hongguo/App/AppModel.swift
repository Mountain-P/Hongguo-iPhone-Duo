import SwiftUI
import CryptoKit
import Security
import Combine
import HongguoCore

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var nativePlaybackQuality: NativePlaybackQuality
    @Published private(set) var revision = UUID()
    @Published var searchHistory: [String]
    @Published private(set) var recommendationPreferences: RecommendationPreferences
    @Published private(set) var recommendationFilterRevision = UUID()
    @Published private(set) var topicPreferences = RecommendationTopicPreferences()
    @Published private(set) var topicPreferencesLoading = false
    @Published private(set) var topicPreferencesError: String?
    @Published private(set) var topicPreferenceContextID = UUID()
    @Published var isImmersivePlayback = false
    @Published var isImmersivePreview = false
    let downloads = OfflineDownloadModel()
    private let defaults = UserDefaults.standard
    private let library = AccountLibraryController()
    private var libraryObservation: AnyCancellable?
    private var topicOwnerObservation: AnyCancellable?
    private let topicStore = RecommendationTopicPreferencesStore.shared
    private var topicLoadTask: Task<Void, Never>?
    private var topicSaveTail: Task<Void, Never>?
    private var topicContext: TopicContext?
    private var topicMutationID = UUID()
    private struct TopicContext: Equatable, Sendable {
        let scope: LibraryScope
        let category: DirectWebService.Category
    }
    private var currentTopicContext: TopicContext {
        .init(scope: recommendationScope, category: recommendationPreferences.category)
    }

    var favorites: [Series] { library.favorites }
    var history: [WatchRecord] { library.history }
    /// Ranking and preview sessions also distinguish the selected catalogue.
    /// The formal library keeps its existing playback-source key.
    var recommendationScope: LibraryScope {
        .init(owner: selectedLibraryOwner, sourceID: libraryKey + ".catalog.website")
    }
    /// Capture at a new batch/refresh boundary. No progress tick changes a catalogue revision.
    var recommendationProfile: PersonalizedRecommendationProfile {
        recommendationProfile(for: recommendationPreferences.category)
    }
    func recommendationProfile(for category: DirectWebService.Category) -> PersonalizedRecommendationProfile {
        let target = TopicContext(scope: recommendationScope, category: category)
        let topics = topicContext == target && !topicPreferencesLoading ? topicPreferences : .init()
        return .init(scope: recommendationScope, favorites: favorites, history: history, topicPreferences: topics)
    }
    func rankRecommendations(_ candidates: [Series], category: DirectWebService.Category? = nil) -> [PersonalizedRecommendationItem] {
        PersonalizedRecommendation.rank(candidates, using: recommendationProfile(for: category ?? recommendationPreferences.category), scope: recommendationScope)
    }
    var persistenceError: String? {
        get { library.persistenceError }
        set { library.persistenceError = newValue }
    }
    var accountProfile: AccountProfile? { library.accountProfile }
    var selectedLibraryOwner: LibraryOwner { library.selectedOwner }
    var hasAccount: Bool { library.accountProfile != nil }
    var showingAccountLibrary: Bool { library.showingAccountLibrary }
    var librarySyncing: Bool { library.syncing }
    var librarySyncPhase: String { library.syncPhase }
    var libraryMetadataLoading: Bool { library.loadingMetadata }
    var librarySyncError: String? { library.syncError }
    var lastLibrarySync: Date? { library.lastSync }
    var pendingSyncCount: Int { library.pendingCount }
    var retryRequiredSyncCount: Int { library.retryRequiredCount }
    var accountNeedsLogin: Bool { library.needsLogin }
    var libraryCoverageText: String? { library.coverageText }
    /// Playback is always the on-device native path, which supports a signed-in account.
    var supportsAccountPlayback: Bool { true }
    var canUseAccountLibrary: Bool { hasAccount }

    init() {
        nativePlaybackQuality = NativePlaybackQualityStore.shared.load()
        searchHistory = UserDefaults.standard.stringArray(forKey: "searchHistory") ?? []
        let preferenceData = UserDefaults.standard.data(forKey: "recommendationPreferences.v1")
        recommendationPreferences = preferenceData.flatMap { data in
            guard data.count <= 256 * 1024 else { return nil as RecommendationPreferences? }
            return try? JSONDecoder().decode(RecommendationPreferences.self, from: data)
        } ?? .init()
        if !UserDefaults.standard.bool(forKey: "recommendationPreferences.skipsMigrated") {
            UserDefaults.standard.set(true, forKey: "recommendationPreferences.skipsMigrated")
            if !recommendationPreferences.skipsPreviewed {
                recommendationPreferences.skipsPreviewed = true
                if let data = try? JSONEncoder().encode(recommendationPreferences) {
                    UserDefaults.standard.set(data, forKey: "recommendationPreferences.v1")
                }
            }
        }
        libraryObservation = library.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        // This publisher supplies the incoming owner before the controller updates its property.
        // Clear the previous owner's choices synchronously, then load the captured new scope.
        topicOwnerObservation = library.$selectedOwner.removeDuplicates().sink { [weak self] owner in
            self?.downloads.scope = OfflinePlaybackAccess.scope(for: owner)
            self?.reloadTopicPreferences(owner: owner)
        }
        restoreLibrary()
    }

    private var libraryKey: String {
        // Native playback keeps the historical "direct"/"public" namespace so an
        // existing library and watch history remain addressable after this update.
        let digest = SHA256.hash(data: Data("public".utf8)).map { String(format: "%02x", $0) }.joined()
        return "library.v1.direct.\(digest)"
    }

    var isPlaybackConfigured: Bool { true }

    func catalogService() throws -> any CatalogService {
        NativeCatalogService(quality: nativePlaybackQuality)
    }

    func previewCatalogService() throws -> any CatalogService {
        let category = recommendationPreferences.category
        return RecommendationDiscoveryService(base: NativeCatalogService(category: category, quality: nativePlaybackQuality), category: category)
    }

    func playbackService() throws -> any CatalogService {
        let offline = OfflinePlaybackAccess(scope: OfflinePlaybackAccess.scope(for: selectedLibraryOwner)) { [downloads] in
            await downloads.storageForPlayback()
        }
        return NativeCatalogService(quality: nativePlaybackQuality, offlinePlayback: offline)
    }

    static func downloadForCurrentRoute(item: OfflineDownloadItem, destination: URL, maximumBytes: Int64,
                                        progress: @escaping OfflineDownloads.Progress) async throws {
        let report: @Sendable (Int64, Int64?) -> Void = { bytes, total in Task { await progress(bytes, total) } }
        try await NativeCatalogService().downloadOffline(seriesID: item.key.seriesID, episodeID: item.key.episodeID,
            to: destination, maximumBytes: maximumBytes, progress: report)
    }

    func setNativePlaybackQuality(_ quality: NativePlaybackQuality) {
        guard nativePlaybackQuality != quality else { return }
        nativePlaybackQuality = quality
        NativePlaybackQualityStore.shared.save(quality)
        // Existing players keep their captured service; the next load uses a new context.
        revision = UUID()
    }

    func isFavorite(_ series: Series) -> Bool { library.isFavorite(series) }

    func toggleFavorite(_ series: Series) {
        library.toggleFavorite(series)
    }

    func record(for series: Series) -> WatchRecord? { library.record(for: series) }

    func playbackProgressHandler(for series: Series, episodes: [Episode] = []) -> (Episode, Double, Double) -> Void {
        library.progressHandler(for: series, episodes: episodes)
    }

    func clearHistory() { library.clearHistory() }
    func removeHistory(_ series: Series) { library.removeHistory(series) }
    func removeHistory(seriesIDs: Set<String>) { library.removeHistory(seriesIDs: seriesIDs) }
    func removeFavorites(seriesIDs: Set<String>) { library.removeFavorites(seriesIDs: seriesIDs) }
    func selectLibraryOwner(_ owner: LibraryOwner) { library.selectOwner(owner) }
    func acceptAccountSession(_ session: AccountSession) { library.accept(session) }
    func synchronizeLibrary() async { await library.synchronize(userInitiated: true) }
    func resumeAccount() { library.scheduleSync(immediate: true) }
    func flushLibrary() async { await library.flush() }
    func signOut() { library.signOut() }
    func importGuestLibrary() { library.importGuest() }

    func setRecommendationCategory(_ category: DirectWebService.Category) {
        var next = recommendationPreferences; next.category = category
        saveRecommendationPreferences(next, changesFilter: true)
    }

    func setSkipsPreviewed(_ enabled: Bool) {
        var next = recommendationPreferences; next.skipsPreviewed = enabled
        saveRecommendationPreferences(next, changesFilter: true)
    }

    func setNotInterested(_ series: Series, value: Bool) {
        var next = recommendationPreferences
        do {
            try next.setNotInterested(seriesID: series.id, value: value)
            // A single exclusion is applied to the live queue in place. Restoring a
            // work restarts discovery so already-seen IDs can become eligible again.
            saveRecommendationPreferences(next, changesFilter: !value)
        } catch { persistenceError = "無法更新這部劇的推薦偏好。" }
    }

    func markPreviewed(_ series: Series) {
        guard !recommendationPreferences.previewedIDs.contains(series.id) else { return }
        var next = recommendationPreferences
        do {
            try next.markPreviewed(seriesID: series.id)
            // Watching the current card never removes it from the live feed.
            saveRecommendationPreferences(next, changesFilter: false)
        } catch { /* A malformed external ID must not interrupt playback. */ }
    }

    func resetNotInterested() {
        var next = recommendationPreferences; next.clearNotInterested()
        saveRecommendationPreferences(next, changesFilter: true)
    }

    func resetPreviewed() {
        var next = recommendationPreferences; next.clearPreviewed()
        saveRecommendationPreferences(next, changesFilter: true)
    }

    private func saveRecommendationPreferences(_ preferences: RecommendationPreferences, changesFilter: Bool) {
        guard preferences != recommendationPreferences else { return }
        do {
            let data = try JSONEncoder().encode(preferences)
            defaults.set(data, forKey: "recommendationPreferences.v1")
            let categoryChanged = recommendationPreferences.category != preferences.category
            recommendationPreferences = preferences
            if categoryChanged { reloadTopicPreferences() }
            if changesFilter { recommendationFilterRevision = UUID() }
        } catch { persistenceError = "無法保存推薦偏好，原有設定已保留。" }
    }

    func setTopicPreference(tag: String, preference: RecommendationTopicPreferences.Preference, contextID: UUID? = nil) {
        guard contextID == nil || contextID == topicPreferenceContextID else { return }
        guard !topicPreferencesLoading, topicContext == currentTopicContext else {
            persistenceError = "題材偏好正在載入，請稍後再試。"; return
        }
        var next = topicPreferences
        do {
            try next.set(tag: tag, preference: preference)
            commitTopicPreferences(next)
        } catch { topicPreferencesError = error.localizedDescription; persistenceError = error.localizedDescription }
    }

    func clearTopicPreferences(contextID: UUID? = nil) {
        guard contextID == nil || contextID == topicPreferenceContextID else { return }
        guard !topicPreferencesLoading, topicContext == currentTopicContext else {
            persistenceError = "題材偏好正在載入，請稍後再試。"; return
        }
        commitTopicPreferences(.init())
    }

    func reloadTopicPreferences() { reloadTopicPreferences(owner: selectedLibraryOwner) }

    private func reloadTopicPreferences(owner: LibraryOwner) {
        let target = TopicContext(scope: .init(owner: owner, sourceID: recommendationScope.sourceID),
                                  category: recommendationPreferences.category)
        guard topicContext != target || (topicPreferencesError != nil && topicLoadTask == nil) else { return }
        topicLoadTask?.cancel()
        topicPreferenceContextID = UUID(); topicMutationID = UUID()
        let contextID = topicPreferenceContextID
        topicContext = target; topicPreferences = .init(); topicPreferencesLoading = true; topicPreferencesError = nil
        let pendingSave = topicSaveTail, store = topicStore
        topicLoadTask = Task { @MainActor [weak self] in
            // Accepted old-scope writes retain their captured destination. A quick return
            // waits for them, so an earlier disk snapshot cannot replace the user's choice.
            await pendingSave?.value
            do {
                try Task.checkCancellation()
                let value = try await store.load(scope: target.scope, category: target.category)
                try Task.checkCancellation()
                guard let self, self.topicPreferenceContextID == contextID,
                      self.currentTopicContext == target else { return }
                self.topicPreferences = value; self.topicPreferencesLoading = false; self.topicLoadTask = nil
            } catch is CancellationError { return }
            catch {
                guard let self, self.topicPreferenceContextID == contextID, self.currentTopicContext == target else { return }
                self.topicPreferencesLoading = false; self.topicLoadTask = nil
                self.topicPreferencesError = "題材偏好暫時無法讀取，可稍後重新開啟此片庫。"
            }
        }
    }

    private func commitTopicPreferences(_ preferences: RecommendationTopicPreferences) {
        guard let target = topicContext, target == currentTopicContext, preferences != topicPreferences else { return }
        topicPreferences = preferences; topicPreferencesError = nil
        let mutation = UUID(); topicMutationID = mutation
        let previous = topicSaveTail, store = topicStore
        topicSaveTail = Task { @MainActor [weak self] in
            await previous?.value
            do { try await store.save(preferences, scope: target.scope, category: target.category) }
            catch {
                guard let self, self.currentTopicContext == target, self.topicMutationID == mutation else { return }
                self.topicPreferencesError = "題材偏好尚未保存，請重新設定。"
                self.persistenceError = "無法保存題材偏好，請重新設定。"
            }
        }
    }

    func rememberSearch(_ query: String) {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        searchHistory.removeAll { $0 == value }
        searchHistory.insert(value, at: 0)
        searchHistory = Array(searchHistory.prefix(12))
        defaults.set(searchHistory, forKey: "searchHistory")
    }

    func removeSearch(_ query: String) {
        searchHistory.removeAll { $0 == query }
        defaults.set(searchHistory, forKey: "searchHistory")
    }

    func clearSearchHistory() {
        searchHistory = []
        defaults.removeObject(forKey: "searchHistory")
    }

    private func restoreLibrary() {
        library.selectSource(libraryKey, legacy: defaults.data(forKey: libraryKey), allowsAccount: supportsAccountPlayback)
        reloadTopicPreferences()
    }
}
