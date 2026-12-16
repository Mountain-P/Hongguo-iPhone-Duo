// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// The full episode list for a series, resolved through the App player API
/// (`multi_video_detail/v1/`). The public website exposes only a few playable
/// links per series; this list carries every episode's authoritative vid so the
/// selector can show and play the whole run.
public struct AppSeriesEpisodes: Sendable {
    public struct Episode: Sendable {
        public let vid: String
        public let index: Int
        public let available: Bool
        /// The App content_type for this episode's playback request (e.g. "1" for
        /// a live-action short drama). Empty when the API did not report one.
        public let contentType: String
    }

    public let seriesID: String
    /// The series-level App content_type, used when an episode omits its own.
    public let contentType: String
    public let episodeCount: Int
    public let episodes: [Episode]

    static func parse(_ raw: String, seriesID: String) throws -> AppSeriesEpisodes {
        guard let data = raw.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeSourceError(code: "INVALID_RESPONSE")
        }
        if let error = object["error"] as? String {
            throw NativeSourceError(code: error.isEmpty ? "ERR_NETWORK" : error)
        }
        func numericString(_ value: Any?) -> String {
            switch value {
            case let text as String: return text
            case let number as Int: return String(number)
            case let number as NSNumber: return number.stringValue
            default: return ""
            }
        }
        let seriesContentType = numericString(object["contentType"])
        guard let rawEpisodes = object["episodes"] as? [[String: Any]], !rawEpisodes.isEmpty, rawEpisodes.count <= 5000 else {
            throw NativeSourceError(code: "INVALID_RESPONSE")
        }
        var episodes: [Episode] = []
        episodes.reserveCapacity(rawEpisodes.count)
        var seen = Set<String>()
        for row in rawEpisodes {
            let vid = numericString(row["vid"])
            guard vid.utf8.allSatisfy({ (48...57).contains($0) }), (1...30).contains(vid.utf8.count),
                  vid.utf8.contains(where: { (49...57).contains($0) }), seen.insert(vid).inserted else { continue }
            let index: Int
            switch row["index"] {
            case let value as Int: index = value
            case let value as NSNumber: index = value.intValue
            default: continue
            }
            guard (1...5000).contains(index) else { continue }
            let available = (row["available"] as? Bool) ?? true
            var contentType = numericString(row["contentType"])
            if !(contentType.utf8.allSatisfy { (48...57).contains($0) }) || contentType.isEmpty { contentType = seriesContentType }
            episodes.append(Episode(vid: vid, index: index, available: available, contentType: contentType))
        }
        guard !episodes.isEmpty else { throw NativeSourceError(code: "INVALID_RESPONSE") }
        episodes.sort { $0.index < $1.index }
        let reported = (object["episodeCount"] as? NSNumber)?.intValue ?? episodes.count
        return AppSeriesEpisodes(seriesID: seriesID, contentType: seriesContentType,
                                 episodeCount: (1...5000).contains(reported) ? reported : episodes.count,
                                 episodes: episodes)
    }
}
