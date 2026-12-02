import Foundation

/// Keeps catalogue/account identity independent from the media transport.
/// The relay owns source acquisition and returns ordinary authenticated MP4 ranges.
public struct HomeRelayService: CatalogService {
    public private(set) var offlinePlayback: OfflinePlaybackAccess? = nil
    let openingScope = UUID()
    private let relay: BridgeService
    private let direct: any CatalogService
    public let usesServerLibrary: Bool
    public let allowsDirectFallback: Bool

    public init(configuration: ServerConfiguration, usesServerLibrary: Bool = false,
                allowsDirectFallback: Bool = true,
                direct: any CatalogService = NativeCatalogService(),
                transport: any HTTPTransport = URLSessionTransport(), offlinePlayback: OfflinePlaybackAccess? = nil) {
        self.offlinePlayback = offlinePlayback
        relay = BridgeService(configuration: configuration, transport: transport, includesSeriesContext: true)
        self.direct = direct
        self.usesServerLibrary = usesServerLibrary
        self.allowsDirectFallback = allowsDirectFallback
    }

    public func servesMedia(at url: URL) -> Bool {
        sameOrigin(relay.configuration.baseURL, url)
    }

    public func verifyConnection() async throws -> Int { try await relay.verifyRelayConnection() }
    public func home(page: Int) async throws -> SeriesPage {
        try await (usesServerLibrary ? relay as any CatalogService : direct).home(page: page)
    }
    public func search(query: String, page: Int) async throws -> SeriesPage {
        try await (usesServerLibrary ? relay as any CatalogService : direct).search(query: query, page: page)
    }
    public func detail(id: String) async throws -> SeriesDetail {
        try await (usesServerLibrary ? relay as any CatalogService : direct).detail(id: id)
    }
    /// Explicitly ask the configured relay for this series without changing the user's catalogue.
    public func relayEpisodes(seriesID: String, keeping website: SeriesDetail?) async throws -> SeriesDetail {
        if let website, website.series.id != seriesID { throw CatalogError.episodeMismatch }
        var returned = try await relay.detail(id: seriesID, requireExplicitNumbers: true)
        try Task.checkCancellation()
        guard let selection = try? EpisodeSelection(seriesID: seriesID, episodes: returned.episodes) else {
            throw CatalogError.malformedResponse
        }
        if let website { returned = website }
        returned.episodes = selection.episodes
        return returned
    }

    public func playback(seriesID: String, episodeID: String, fresh: Bool) async throws -> PlaybackSource {
        try Task.checkCancellation()
        if let offlinePlayback {
            let started = ProcessInfo.processInfo.systemUptime
            if let saved = await offlinePlayback.source(seriesID: seriesID, episodeID: episodeID) {
                try Task.checkCancellation()
                await PlaybackMeasurement.lookupReporter?(.init(route: .offline, result: .received, httpStatus: nil,
                    seconds: ProcessInfo.processInfo.systemUptime - started))
                return saved
            }
        }
        do {
            return try await PlaybackMeasurement.measureLookup(via: .relay) {
                try await relay.playback(seriesID: seriesID, episodeID: episodeID, fresh: fresh)
            }
        } catch {
            try Task.checkCancellation()
            guard allowsDirectFallback, Self.canFallback(error) else { throw error }
            // Relay credentials never enter the direct provider or its request headers.
            return try await PlaybackMeasurement.measureLookup(via: .direct) {
                try await direct.playback(seriesID: seriesID, episodeID: episodeID, fresh: fresh)
            }
        }
    }

    public func downloadOffline(seriesID: String, episodeID: String, to destination: URL, maximumBytes: Int64,
                                progress: @escaping @Sendable (Int64, Int64?) -> Void) async throws {
        do {
            let source = try await relay.playback(seriesID: seriesID, episodeID: episodeID, fresh: false)
            try await RelayOfflineTransfer.download(source, to: destination, maximumBytes: maximumBytes, progress: progress)
        } catch {
            try Task.checkCancellation()
            guard allowsDirectFallback, Self.canFallback(error), let native = direct as? NativeCatalogService else { throw error }
            try await native.downloadOffline(seriesID: seriesID, episodeID: episodeID, to: destination,
                                             maximumBytes: maximumBytes, progress: progress)
        }
    }

    static func canFallback(_ error: any Error) -> Bool {
        switch error as? CatalogError {
        case .network: return true
        case .httpStatus(let status): return [404, 408, 429, 500, 502, 503, 504, 507].contains(status)
        default: return false
        }
    }
}
