import Foundation

/// One official time-anchored bullet comment (弹幕) for an episode.
public struct DanmakuComment: Sendable, Equatable, Identifiable {
    public let id: Int
    /// Playback offset the comment is anchored to, in milliseconds.
    public let offsetMs: Int
    public let text: String
    public let digg: Int

    public init(id: Int, offsetMs: Int, text: String, digg: Int) {
        self.id = id
        self.offsetMs = offsetMs
        self.text = text
        self.digg = digg
    }
}

/// The full danmaku track for one episode, as fetched from the comment endpoint.
public struct EpisodeDanmaku: Sendable {
    public let seriesID: String
    public let vid: String
    public let comments: [DanmakuComment]

    public init(seriesID: String, vid: String, comments: [DanmakuComment]) {
        self.seriesID = seriesID
        self.vid = vid
        self.comments = comments
    }

    public var isEmpty: Bool { comments.isEmpty }

    static func parse(_ raw: String, seriesID: String, vid: String) throws -> EpisodeDanmaku {
        guard let data = raw.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeSourceError(code: "INVALID_RESPONSE")
        }
        if let error = object["error"] as? String { throw NativeSourceError(code: error) }
        let rows = object["items"] as? [[String: Any]] ?? []
        var comments: [DanmakuComment] = []
        comments.reserveCapacity(rows.count)
        for row in rows {
            guard let offset = integer(row["t"]), offset >= 0,
                  let text = row["text"] as? String, !text.isEmpty else { continue }
            comments.append(DanmakuComment(id: comments.count, offsetMs: offset, text: text,
                                           digg: integer(row["digg"]) ?? 0))
        }
        return EpisodeDanmaku(seriesID: seriesID, vid: vid, comments: comments)
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? Double { return Int(number) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

/// Public entry point for fetching an episode's official danmaku track.
public struct NativeDanmakuService: Sendable {
    public init() {}

    /// Fetches the whole episode's danmaku in one runtime call. `durationMs` bounds the
    /// window walk; pass 0 when the duration is not yet known.
    public func fetch(seriesID: String, vid: String, durationMs: Int) async throws -> EpisodeDanmaku {
        try await NativeJSRuntime().episodeDanmaku(seriesID: seriesID, vid: vid, durationMs: max(0, durationMs))
    }
}
