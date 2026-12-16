import Foundation

/// One official user comment (评论) on a specific episode.
public struct EpisodeComment: Sendable, Equatable, Identifiable {
    public let id: String
    public let author: String
    /// Absolute avatar URL, or empty when the payload carries none.
    public let avatar: String
    public let text: String
    /// Server create time in seconds since the epoch; 0 when absent.
    public let createdAt: Int
    public let likes: Int

    public init(id: String, author: String, avatar: String, text: String, createdAt: Int, likes: Int) {
        self.id = id
        self.author = author
        self.avatar = avatar
        self.text = text
        self.createdAt = createdAt
        self.likes = likes
    }
}

/// One page of an episode's comments plus the server's continuation cursor.
public struct EpisodeCommentPage: Sendable, Equatable {
    public let seriesID: String
    public let vid: String
    public let comments: [EpisodeComment]
    /// Opaque cursor to pass back for the next page; empty when there are no more.
    public let cursor: String
    public let hasMore: Bool
    /// Total comment count the server reports, when available.
    public let total: Int

    public init(seriesID: String, vid: String, comments: [EpisodeComment], cursor: String, hasMore: Bool, total: Int) {
        self.seriesID = seriesID
        self.vid = vid
        self.comments = comments
        self.cursor = cursor
        self.hasMore = hasMore
        self.total = total
    }

    static func parse(_ raw: String, seriesID: String, vid: String) throws -> EpisodeCommentPage {
        guard let data = raw.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NativeSourceError(code: "INVALID_RESPONSE")
        }
        if let error = object["error"] as? String { throw NativeSourceError(code: error) }
        let rows = object["items"] as? [[String: Any]] ?? []
        var comments: [EpisodeComment] = []
        comments.reserveCapacity(rows.count)
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty,
                  let text = row["text"] as? String, !text.isEmpty else { continue }
            let avatar = (row["avatar"] as? String) ?? ""
            comments.append(EpisodeComment(
                id: id,
                author: (row["author"] as? String) ?? "",
                avatar: avatar.hasPrefix("https://") ? avatar : "",
                text: text,
                createdAt: integer(row["t"]) ?? 0,
                likes: max(0, integer(row["digg"]) ?? 0)))
        }
        let cursor = (object["cursor"] as? String) ?? ""
        let hasMore = (object["hasMore"] as? Bool ?? false) && !cursor.isEmpty
        return EpisodeCommentPage(seriesID: seriesID, vid: vid, comments: comments,
                                  cursor: hasMore ? cursor : "", hasMore: hasMore,
                                  total: max(0, integer(object["total"]) ?? 0))
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? Double { return Int(number) }
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }
}

/// Public entry point for fetching an episode's official comments, one page at a time.
public struct NativeCommentService: Sendable {
    public init() {}

    /// Fetches a page of comments for `vid`. Pass an empty `cursor` for the first page and the
    /// returned `cursor` for each next page. `book_id` (the series) is required by the endpoint.
    public func page(seriesID: String, vid: String, cursor: String = "") async throws -> EpisodeCommentPage {
        try await NativeJSRuntime().episodeComments(seriesID: seriesID, vid: vid, cursor: cursor)
    }
}
