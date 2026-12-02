import Foundation
import libxml2

enum PublicEpisodeLinks {
    /// Uses the visible episode label and the href from the same anchor. The website's token array
    /// can be shorter than the series, out of order, or lack episode numbers entirely.
    static func listed(in html: String, seriesID: String, tokens: Set<String>, total: Int, limit: Int) -> [WebsiteEpisode] {
        guard limit > 0, let seriesURL = WebsiteEpisode.seriesURL(seriesID: seriesID) else { return [] }
        let options = HTML_PARSE_NONET.rawValue | HTML_PARSE_NOERROR.rawValue | HTML_PARSE_NOWARNING.rawValue
        // The site occasionally includes U+0000 in an unrelated image attribute. Browsers replace
        // it with U+FFFD there; libxml can otherwise stop before the episode grid.
        let input = html.utf8.contains(0) ? html.replacingOccurrences(of: "\0", with: "\u{FFFD}", options: .literal) : html
        guard let byteCount = Int32(exactly: input.utf8.count) else { return [] }
        let document = input.withCString { htmlReadMemory($0, byteCount, nil, "UTF-8", Int32(options)) }
        guard let document else { return [] }
        defer { xmlFreeDoc(document) }
        guard let context = xmlXPathNewContext(document) else { return [] }
        defer { xmlXPathFreeContext(context) }
        let selector = "//a[@href and not(ancestor-or-self::*[@hidden or @aria-disabled='true' or @aria-hidden='true' or self::template or self::noscript])]/@href"
        guard let selection = xmlXPathEvalExpression(selector, context) else { return [] }
        defer { xmlXPathFreeObject(selection) }
        guard let nodes = selection.pointee.nodesetval?.pointee, let table = nodes.nodeTab else { return [] }

        guard let buffer = xmlBufferCreate() else { return [] }
        defer { xmlBufferFree(buffer) }
        func content(of node: xmlNodePtr) -> String? {
            xmlBufferEmpty(buffer)
            guard xmlNodeBufGetContent(buffer, node) == 0, let bytes = xmlBufferContent(buffer) else { return nil }
            return String(cString: bytes)
        }

        var matches: Set<WebsiteEpisode> = []
        let path = seriesURL.path
        let origin = DirectWebService.siteURL.absoluteString
        for index in 0..<Int(nodes.nodeNr) {
            guard let attribute = table[index], let anchor = attribute.pointee.parent,
                  let href = content(of: attribute) else { continue }
            let target = href.hasPrefix(origin + "/") ? String(href.dropFirst(origin.count)) : href
            let token: String?
            if target == path {
                token = nil
            } else {
                guard target.hasPrefix(path + "/") else { continue }
                let value = String(target.dropFirst(path.count + 1))
                guard tokens.contains(value) else { continue }
                token = value
            }
            guard let text = content(of: anchor), let number = episodeNumber(text), number <= total,
                  let entry = WebsiteEpisode(token: token, number: number, pageSeriesID: seriesID) else { continue }
            matches.insert(entry)
        }
        // Duplicate anchors from different layouts are common; conflicting numbers or destinations are ambiguous.
        let byNumber = Dictionary(grouping: matches, by: \.number)
        let byDestination = Dictionary(grouping: matches, by: \.id)
        let unambiguous = matches.filter { byNumber[$0.number]?.count == 1 && byDestination[$0.id]?.count == 1 }
        return Array(unambiguous.sorted { $0.number < $1.number }.prefix(limit))
    }

    private static func episodeNumber(_ text: String) -> Int? {
        var label = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.hasPrefix("第"), label.hasSuffix("集") {
            label = label.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard (1...4).contains(label.utf8.count), label.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return Int(label)
    }
}
