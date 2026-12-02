import Foundation
import Testing
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HongguoCore

private actor RelayHTTP: HTTPTransport {
    let status: Int
    let body: String
    var requests: [URLRequest] = []
    init(status: Int = 200, body: String = #"{"path":"/api/media/abcd.mp4","contentType":"video/mp4"}"#) {
        self.status = status; self.body = body
    }
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}
private actor DirectRelayFixture: CatalogService {
    let fails: Bool
    init(fails: Bool = false) { self.fails = fails }
    var calls: [String] = []
    func home(page: Int) async throws -> SeriesPage { .init(items: [], page: page, hasMore: false) }
    func search(query: String, page: Int) async throws -> SeriesPage { .init(items: [], page: page, hasMore: false) }
    func detail(id: String) async throws -> SeriesDetail { throw CatalogError.unavailablePlayback }
    func playback(seriesID: String, episodeID: String, fresh: Bool) async throws -> PlaybackSource {
        calls.append("\(seriesID)/\(episodeID)/\(fresh)")
        if fails { throw NativeSourceError(code: "EMPTY_RESPONSE") }
        return .init(url: URL(string: "https://media.example.com/direct.mp4")!)
    }
}
private actor LookupLog {
    var attempts: [PlaybackMeasurement.Lookup] = []
    func append(_ event: PlaybackMeasurement.Lookup) { attempts.append(event) }
}

struct HomeRelayTests {
    @Test func relayEpisodeLookupKeepsWebsiteLinksAndOriginalEpisodeNumbers() async throws {
        let transport = RelayHTTP(body: #"{"id":"100","title":"家中片庫","episodes":[{"id":"295","number":95},{"id":"220","number":20}]}"#)
        let home = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com"), transport: transport)
        let publicDetail = SeriesDetail(series: .init(id: "100", title: "官網劇名"), episodes: [],
                                        websiteEpisodes: [], reportedEpisodeCount: 99)
        let combined = try await home.relayEpisodes(seriesID: "100", keeping: publicDetail)
        #expect(combined.series == publicDetail.series)
        #expect(combined.websiteEpisodes == [] && combined.reportedEpisodeCount == 99)
        #expect(combined.episodes.map(\.number) == [20, 95])
        #expect(await transport.requests.map { $0.url?.path } == ["/api/series/100"])
    }

    @Test(arguments: [
        #"{"id":"999","title":"同名劇","episodes":[{"id":"220","number":20}]}"#,
        #"{"id":"100","title":"家中片庫","episodes":[{"id":"220"}]}"#,
        #"{"id":"100","title":"家中片庫","episodes":[{"id":"220","number":20},{"id":"221","number":20}]}"#
    ])
    func relayEpisodeLookupRejectsAmbiguousBindings(_ body: String) async throws {
        let home = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com"), transport: RelayHTTP(body: body))
        await #expect(throws: CatalogError.malformedResponse) { try await home.relayEpisodes(seriesID: "100", keeping: nil) }
    }

    @Test(arguments: [true, false])
    func diagnosticsRecordEachRouteForTheSameLookup(fails: Bool) async throws {
        let log = LookupLog()
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com", token: "secret"),
                                       direct: DirectRelayFixture(fails: fails), transport: RelayHTTP(status: 503))
        do {
            _ = try await PlaybackMeasurement.$lookupReporter.withValue({ await log.append($0) }) {
                try await service.playback(seriesID: "100", episodeID: "200", fresh: true)
            }
            #expect(!fails)
        } catch { #expect(fails && (error as? NativeSourceError)?.code == "EMPTY_RESPONSE") }
        let events = await log.attempts
        #expect(events.map(\.route) == [.relay, .direct])
        #expect(events.map(\.result) == [.http, fails ? .empty : .received])
        #expect(events.map(\.httpStatus) == [503, nil])
        var measure = PlaybackMeasurement(context: .episode, startedAt: 0, route: .relay)
        for event in events { measure.recordLookup(event) }
        if fails { measure.recordFailure(recovered: false, at: 1) }
        let summary = measure.finish(outcome: fails ? .failed : .completed, at: 2)
        let record = try #require(summary)
        #expect(record.lookups == events && record.route == .direct)
        let json = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        #expect(!json.contains("example.com") && !json.contains("secret"))
    }

    @Test func relaySendsEpisodeContextAndOnlyItsOwnToken() async throws {
        let http = RelayHTTP(), direct = DirectRelayFixture()
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com", token: "relay-secret"),
                                       direct: direct, transport: http)
        let source = try await service.playback(seriesID: "100", episodeID: "200", fresh: true)
        let request = try #require(await http.requests.first)
        let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
        #expect(query?.first(where: { $0.name == "series_id" })?.value == "100")
        #expect(query?.first(where: { $0.name == "fresh" })?.value == "1")
        #expect(source.headers["Authorization"] == "Bearer relay-secret")
        #expect(source.url.host == "relay.example.com")
        #expect(await direct.calls.isEmpty)
    }
    @Test(arguments: [404, 408, 429, 500, 502, 503, 504])
    func transientFailureUsesDirectWithoutRelayCredentials(_ status: Int) async throws {
        let direct = DirectRelayFixture()
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com", token: "private"),
                                       direct: direct, transport: RelayHTTP(status: status))
        let source = try await service.playback(seriesID: "100", episodeID: "200", fresh: true)
        #expect(source.headers.isEmpty)
        #expect(source.url.host == "media.example.com")
        #expect(await direct.calls == ["100/200/true"])
    }
    @Test(arguments: [401, 403, 409])
    func denialsNeverSwitchProviders(_ status: Int) async throws {
        let direct = DirectRelayFixture()
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com"), direct: direct,
                                       transport: RelayHTTP(status: status))
        do {
            _ = try await service.playback(seriesID: "100", episodeID: "200", fresh: false)
            Issue.record("Expected refusal")
        } catch { #expect(error is CatalogError) }
        #expect(await direct.calls.isEmpty)
    }
    @Test func episodeMismatchIsLocalizedOnlyForRelayPlaybackAndStaysTerminal() async throws {
        let configuration = try ServerConfiguration(baseURL: "https://relay.example.com")
        let body = #"{"code":"EPISODE_MISMATCH","error":"upstream text"}"#
        let http = RelayHTTP(status: 409, body: body)
        let direct = DirectRelayFixture()
        let relay = HomeRelayService(configuration: configuration, usesServerLibrary: true, direct: direct, transport: http)
        await #expect(throws: CatalogError.episodeMismatch) { try await relay.playback(seriesID: "100", episodeID: "234", fresh: true) }
        #expect(CatalogError.episodeMismatch.errorDescription?.contains("重新選集") == true)
        #expect(!PlaybackRecovery.shouldRetry(CatalogError.episodeMismatch, attempt: 0))
        #expect(!OfflineSourceRecovery.shouldWait(CatalogError.episodeMismatch))
        #expect(await direct.calls.isEmpty)

        await #expect(throws: CatalogError.httpStatus(409)) { try await relay.detail(id: "100") }
        let custom = BridgeService(configuration: configuration, transport: http)
        await #expect(throws: CatalogError.httpStatus(409)) { try await custom.playback(seriesID: "100", episodeID: "234", fresh: false) }
        for other in [RelayHTTP(status: 409, body: #"{"code":"MEDIA_CHANGED"}"#), RelayHTTP(status: 409, body: "<html>"),
                      RelayHTTP(status: 409, body: body + String(repeating: " ", count: 4096))] {
            let service = HomeRelayService(configuration: configuration, direct: direct, transport: other)
            await #expect(throws: CatalogError.httpStatus(409)) { try await service.playback(seriesID: "100", episodeID: "234", fresh: false) }
        }
        let forbidden = HomeRelayService(configuration: configuration, direct: direct, transport: RelayHTTP(status: 403, body: body))
        await #expect(throws: CatalogError.httpStatus(403)) { try await forbidden.playback(seriesID: "100", episodeID: "234", fresh: false) }
        #expect(await direct.calls.isEmpty)
    }
    @Test func rejectsDifferentOriginAndDisablingFallbackIsRespected() async throws {
        for body in [#"{"path":"https://evil.example.com/video.mp4"}"#, #"{"path":"//evil.example.com/video.mp4"}"#] {
            let direct = DirectRelayFixture()
            let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com", token: "private"),
                                           direct: direct, transport: RelayHTTP(body: body))
            await #expect(throws: CatalogError.unsafePlaybackURL) { try await service.playback(seriesID: "100", episodeID: "200", fresh: false) }
            #expect(await direct.calls.isEmpty)
        }
        let direct = DirectRelayFixture()
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com"), allowsDirectFallback: false,
                                       direct: direct, transport: RelayHTTP(status: 503))
        await #expect(throws: CatalogError.httpStatus(503)) { try await service.playback(seriesID: "100", episodeID: "200", fresh: false) }
        #expect(await direct.calls.isEmpty)
    }
    @Test func legacyHealthDoesNotQualifyAsHomeRelay() async throws {
        let service = HomeRelayService(configuration: try .init(baseURL: "https://relay.example.com"),
                                       transport: RelayHTTP(body: #"{"service":"hongguotv","apiVersion":1}"#))
        await #expect(throws: CatalogError.incompatibleBridge) { try await service.verifyConnection() }
    }
}
