import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Standalone catalogue and playback. All network traffic goes directly to the source platform.
/// A listed episode is eligible for a playback request; the playback response can still deny access.
public struct NativeCatalogService: CatalogService {
    public private(set) var offlinePlayback: OfflinePlaybackAccess? = nil
    let openingScope = UUID()
    private let website: DirectWebService
    private let transport: any HTTPTransport
    private let cache = NativeCatalogCache()
    public private(set) var playbackQuality: NativePlaybackQuality
    private let prepare: @Sendable (_ episodeID: String, _ contentType: String, _ fresh: Bool, _ quality: NativePlaybackQuality) async throws -> PlaybackSource

    public init(category: DirectWebService.Category = .realDrama, transport: any HTTPTransport = URLSessionTransport(),
                quality: NativePlaybackQuality = .automatic, offlinePlayback: OfflinePlaybackAccess? = nil) {
        self.offlinePlayback = offlinePlayback
        self.website = DirectWebService(category: category, transport: transport)
        self.transport = transport
        self.playbackQuality = quality
        self.prepare = { episodeID, contentType, fresh, quality in
            let source = try await NativeSourceResolver.shared.resolve(episodeID: episodeID, contentType: contentType, fresh: fresh, quality: quality)
            let stream = try await NativeProgressiveMedia.shared.preparePlayback(source: source, episodeID: episodeID, fresh: fresh)
            return PlaybackSource(url: stream.assetURL, nativeStream: stream)
        }
    }

    /// Allows deterministic catalogue/binding tests without registering an identity or downloading media.
    init(category: DirectWebService.Category = .realDrama, transport: any HTTPTransport,
         prepare: @escaping @Sendable (String, String, Bool) async throws -> URL) {
        self.website = DirectWebService(category: category, transport: transport)
        self.transport = transport
        self.playbackQuality = .automatic
        self.prepare = { episodeID, contentType, fresh, _ in
            PlaybackSource(url: try await prepare(episodeID, contentType, fresh))
        }
    }

    init(category: DirectWebService.Category = .realDrama, transport: any HTTPTransport,
         quality: NativePlaybackQuality = .automatic,
         prepareSource: @escaping @Sendable (String, String, Bool, NativePlaybackQuality) async throws -> PlaybackSource) {
        self.website = DirectWebService(category: category, transport: transport)
        self.transport = transport
        self.playbackQuality = quality
        self.prepare = prepareSource
    }

    /// Keeps the same validated catalogue cache and transport while selecting a rendition.
    public func selectingPlaybackQuality(_ quality: NativePlaybackQuality) -> NativeCatalogService {
        var copy = self
        copy.playbackQuality = quality
        return copy
    }

    public func home(page: Int) async throws -> SeriesPage {
        try Task.checkCancellation()
        return try await website.home(page: page)
    }

    public func search(query: String, page: Int) async throws -> SeriesPage {
        try Task.checkCancellation()
        return try await website.search(query: query, page: page)
    }

    public func detail(id: String) async throws -> SeriesDetail {
        try await loadDetail(id: id).detail
    }

    /// Stages a playable MP4 from an available rendition of this exact episode.
    public func downloadOffline(seriesID: String, episodeID: String, to destination: URL, maximumBytes: Int64,
                                progress: @escaping @Sendable (Int64, Int64?) async -> Void) async throws {
        try await downloadOffline(seriesID: seriesID, episodeID: episodeID, to: destination, maximumBytes: maximumBytes,
                                  resolve: { episodeID, contentType, quality in
            try await NativeJSRuntime().resolve(episodeID: episodeID, contentType: contentType,
                                                quality: quality)
        }, resolvePlayable: { episodeID, contentType, quality in
            try await NativeJSRuntime().resolve(episodeID: episodeID, contentType: contentType, quality: quality)
        }, downloader: NativeMediaHTTPDownload(), progress: progress)
    }

    func downloadOffline(seriesID: String, episodeID: String, to destination: URL, maximumBytes: Int64,
                         resolve: @Sendable (String, String, NativePlaybackQuality) async throws -> NativeMediaSource,
                         resolvePlayable: (@Sendable (String, String, NativePlaybackQuality) async throws -> NativeMediaSource)? = nil,
                         downloader: any NativeOfflineMediaDownloading,
                         progress: @escaping @Sendable (Int64, Int64?) async -> Void) async throws {
        try validateID(seriesID)
        try validateID(episodeID)
        try Task.checkCancellation()
        let file = try NativeOfflineFile(destination: destination, maximumBytes: maximumBytes)
        // The single transient catalogue retry now lives inside loadDetail's
        // website fetch, so a flaky detail response is retried once there and the
        // retry is shared with the playback path; no second whole-detail attempt
        // is needed here.
        let entry = try await loadDetail(id: seriesID)
        guard entry.detail.series.id == seriesID,
              let episode = entry.detail.episodes.first(where: { $0.id == episodeID }) else { throw CatalogError.invalidID }
        guard episode.isAvailable else { throw CatalogError.protectedPlayback }

        func lookupSource() async throws -> NativeMediaSource {
            try Task.checkCancellation()
            do {
                return try await resolve(episodeID, entry.contentType, playbackQuality)
            } catch where (error as? NativeSourceError).map({
                ["OFFLINE_CLEAR_UNAVAILABLE", "EMPTY_RESPONSE"].contains($0.code)
            }) == true || PlaybackRecovery.shouldRetry(error, attempt: 0) {
                // Downloads use the same complete source lookup as playback.
                // A transient/empty response can receive a fresh lookup; explicit
                // denials, invalid episode models and cancellation remain terminal.
                guard let resolvePlayable else { throw error }
                try Task.checkCancellation()
                do {
                    return try await resolvePlayable(episodeID, entry.contentType, playbackQuality)
                } catch where (error as? NativeSourceError)?.code == "EMPTY_RESPONSE"
                    || PlaybackRecovery.shouldRetry(error, attempt: 0) {
                    // A batch can outlast a transient API outage. Give this same
                    // episode one delayed fresh lookup, without cycling the queue
                    // indefinitely or retrying a provider denial.
                    try await Task.sleep(for: .seconds(1))
                    return try await resolvePlayable(episodeID, entry.contentType, playbackQuality)
                }
            }
        }

        // Registration recovery belongs to the shared offline queue, so other
        // episodes cannot immediately repeat an exhausted registration attempt.
        let source = try await lookupSource()
        do {
            try await file.write(source: source, downloader: downloader, progress: progress)
        } catch where PlaybackRecovery.shouldRetryAssetRead(error) {
            // The writer removed the partial file. Resolve this episode again
            // before opening a fresh file so bytes from two versions cannot mix.
            let refreshed = try await lookupSource()
            try await file.write(source: refreshed, downloader: downloader, progress: progress)
        }
    }

    public func playback(seriesID: String, episodeID: String, fresh: Bool) async throws -> PlaybackSource {
        try validateID(seriesID)
        try validateID(episodeID)
        try Task.checkCancellation()
        if let saved = await offlinePlayback?.source(seriesID: seriesID, episodeID: episodeID) { return saved }
        var entry: NativeCatalogEntry
        let fromCache: Bool
        if let cached = await cache.entry(for: seriesID) { entry = cached; fromCache = true }
        else { entry = try await loadDetail(id: seriesID); fromCache = false }
        // Never resolve an arbitrary vid under a different series or infer it from a search card.
        guard entry.detail.series.id == seriesID else { throw CatalogError.invalidID }
        if !entry.detail.episodes.contains(where: { $0.id == episodeID }) {
            // A cached selector can be a transiently collapsed preview subset: an
            // earlier resolve whose App episode API timed out falls back to the
            // website's short public list and caches it for the full lifetime, so
            // the later episodes briefly report an invalid ID and a plain reload
            // (which only refreshes the media URL) cannot recover them. The caller
            // already holds a vid from a validated listing, so re-resolve the full
            // run once from the network before rejecting it. A freshly loaded list
            // that still lacks the vid is treated as genuinely invalid.
            guard fromCache else { throw CatalogError.invalidID }
            try Task.checkCancellation()
            let refreshed = try await loadDetail(id: seriesID)
            guard refreshed.detail.series.id == seriesID,
                  refreshed.detail.episodes.contains(where: { $0.id == episodeID }) else {
                throw CatalogError.invalidID
            }
            entry = refreshed
        }
        try Task.checkCancellation()
        let source: PlaybackSource
        do {
            source = try await prepare(episodeID, entry.contentType, fresh, playbackQuality)
        } catch let error where !fresh && NativePrefetchContext.maximumBytes == nil &&
            ((error as? NativeMediaError) == .unsafeURL || (error as? NativeProgressiveError) == .changedSource) {
            // Discard the rejected address or inconsistent ranges. A fresh
            // preparation starts over for the same episode and checks every response.
            try Task.checkCancellation()
            source = try await prepare(episodeID, entry.contentType, true, playbackQuality)
        }
        try Task.checkCancellation()
        if let stream = source.nativeStream {
            guard source.url == stream.assetURL, stream.totalLength > 0, source.headers.isEmpty else {
                throw CatalogError.unsafePlaybackURL
            }
            return source
        }
        // Local preparation remains an explicit test/tool path, never a remote URL fallback.
        let url = source.url
        guard url.isFileURL, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw CatalogError.unsafePlaybackURL
        }
        return source
    }

    private func loadDetail(id: String) async throws -> NativeCatalogEntry {
        try validateID(id)
        try Task.checkCancellation()
        // Fetch the website series card and the App episode run concurrently. The
        // website supplies the display card; the App player API (multi_video_detail)
        // supplies the authoritative run and content_type. The website detail page
        // is migrating to client-side rendering and increasingly fails to parse, so
        // the reliable App run must never wait behind a doomed website request —
        // running them together makes a cold open one round trip instead of two.
        async let websiteTask = websiteDetailResult(id: id)
        async let appTask = appEpisodes(id: id)
        let website = await websiteTask
        let app = await appTask
        try Task.checkCancellation()
        let resolved: NativeCatalogEntry
        switch website {
        case .success(let entry):
            // Preferred path: the website card with the App run overlaid.
            resolved = Self.applyingAppEpisodes(to: entry, app: app)
        case .failure(let error):
            // The website detail page could not be parsed (the client-rendering
            // migration omits the _ROUTER_DATA blob a scrape needs, or a transient
            // failure). Rebuild a minimal playable entry from the App run; its
            // series card metadata (title/cover) is filled from the navigation card
            // by the detail screen. Only when the App API cannot describe the series
            // either does the original website error stand.
            guard !(error is CancellationError) else { throw error }
            guard let entry = Self.appOnlyEntry(seriesID: id, app: app) else { throw error }
            resolved = entry
        }
        await cache.store(resolved)
        return resolved
    }

    /// The App player API's episode run for this series, or nil when it cannot be
    /// resolved. Best-effort: used to overlay or stand in for the website card.
    private func appEpisodes(id: String) async -> AppSeriesEpisodes? {
        try? await NativeJSRuntime().seriesEpisodes(seriesID: id)
    }

    /// websiteDetail wrapped in a Result so the concurrently fetched App run is
    /// always awaited to completion rather than cancelled when the website throws.
    private func websiteDetailResult(id: String) async -> Result<NativeCatalogEntry, any Error> {
        do { return .success(try await websiteDetail(id: id)) }
        catch { return .failure(error) }
    }

    /// Fetches and parses the public website detail page, retrying once on a
    /// transient transport failure. A missing _ROUTER_DATA blob (malformedResponse)
    /// is terminal here: it is not edge jitter but the client-rendering migration,
    /// so the caller drops straight to the App-only entry instead of paying for a
    /// second round trip that cannot add the blob back.
    private func websiteDetail(id: String) async throws -> NativeCatalogEntry {
        func attempt() async throws -> NativeCatalogEntry {
            try Task.checkCancellation()
            var components = URLComponents(url: DirectWebService.siteURL.appendingPathComponent("detail"), resolvingAgainstBaseURL: false)!
            components.queryItems = [.init(name: "series_id", value: id)]
            var request = URLRequest(url: components.url!)
            request.setValue(DirectWebService.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(DirectWebService.siteURL.absoluteString + "/", forHTTPHeaderField: "Referer")
            request.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
            request.setValue("text/html", forHTTPHeaderField: "Accept")
            let data = try await load(request, using: transport)
            guard let html = String(data: data, encoding: .utf8) else { throw CatalogError.malformedResponse }
            return try NativeCatalogParser.detail(html: html, seriesID: id)
        }
        do {
            return try await attempt()
        } catch let error where PlaybackRecovery.shouldRetry(error, attempt: 0) {
            return try await attempt()
        }
    }

    /// Builds a minimal, playable catalogue entry from the App player API alone,
    /// for when the website detail page cannot be parsed. It carries the complete
    /// episode run, availability and content_type — everything the playback path
    /// checks — but no series card metadata (an empty title/cover), which the
    /// website supplies when it is reachable. Returns nil when the App API cannot
    /// describe the series, so the caller surfaces the original website error
    /// instead of serving a half-built entry.
    static func appOnlyEntry(seriesID: String, app: AppSeriesEpisodes?) -> NativeCatalogEntry? {
        guard let app, !app.episodes.isEmpty else { return nil }
        let candidate = app.contentType.isEmpty ? (app.episodes.first?.contentType ?? "") : app.contentType
        guard (1...16).contains(candidate.utf8.count),
              candidate.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        let episodes = app.episodes.map { episode in
            Episode(id: episode.vid, number: episode.index,
                    title: "第 \(episode.index) 集", isAvailable: episode.available)
        }
        let detail = SeriesDetail(series: Series(id: seriesID, title: ""),
                                  episodes: episodes, reportedEpisodeCount: app.episodeCount)
        return NativeCatalogEntry(detail: detail, contentType: candidate)
    }

    /// Replaces the website's short, preview-limited episode list with the App player
    /// API's full run when it returns at least as many episodes. The website still
    /// supplies the series card, artist metadata and anonymous fallback.
    static func applyingAppEpisodes(to entry: NativeCatalogEntry, app: AppSeriesEpisodes?) -> NativeCatalogEntry {
        let websiteCount = entry.detail.episodes.count + (entry.detail.websiteEpisodes?.count ?? 0)
        guard let app, app.episodes.count >= max(websiteCount, 1) else { return entry }
        let episodes = app.episodes.map { episode in
            Episode(id: episode.vid, number: episode.index,
                    title: "第 \(episode.index) 集", isAvailable: episode.available)
        }
        var detail = entry.detail
        detail.episodes = episodes
        detail.reportedEpisodeCount = app.episodeCount
        // The full native list supersedes the website's preview links, so the detail
        // screen renders the complete selector instead of the few public episodes.
        detail.websiteEpisodes = nil
        let candidate = app.contentType.isEmpty ? (app.episodes.first?.contentType ?? "") : app.contentType
        let contentType = (1...16).contains(candidate.utf8.count)
            && candidate.utf8.allSatisfy { (48...57).contains($0) } ? candidate : entry.contentType
        return NativeCatalogEntry(detail: detail, contentType: contentType)
    }
}

struct NativeCatalogEntry: Sendable {
    let detail: SeriesDetail
    let contentType: String
}

enum NativeCatalogParser {
    static func detail(html: String, seriesID: String) throws -> NativeCatalogEntry {
        let payload = try WebsiteParser.seriesPayload(html: html, seriesID: seriesID)
        let contentType = payload["content_type"].map { string($0) } ?? "1004"
        guard (1...16).contains(contentType.utf8.count), contentType.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw CatalogError.malformedResponse
        }
        let detail = try WebsiteParser.episodeDetail(payload, html: html, seriesID: seriesID, native: true)
        return NativeCatalogEntry(detail: detail, contentType: contentType)
    }
}

private actor NativeCatalogCache {
    private var entries: [String: (value: NativeCatalogEntry, created: Date)] = [:]
    private let lifetime: TimeInterval = 300

    func entry(for seriesID: String) -> NativeCatalogEntry? {
        guard let entry = entries[seriesID], Date().timeIntervalSince(entry.created) < lifetime else {
            entries.removeValue(forKey: seriesID)
            return nil
        }
        return entry.value
    }

    func store(_ entry: NativeCatalogEntry) {
        entries[entry.detail.series.id] = (entry, Date())
        while entries.count > 32, let oldest = entries.min(by: { $0.value.created < $1.value.created })?.key {
            entries.removeValue(forKey: oldest)
        }
    }
}
