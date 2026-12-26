import Foundation

struct FileSearchNavigation: Equatable, Sendable {
    enum Direction: Sendable { case next, previous }
    let id = UUID()
    let file: String
    let direction: Direction
}

enum FileSearchNavigator {
    /// Use the same non-overlapping matches as the counter, keeping only the
    /// predecessor/last range rather than allocating an index for every match.
    static func find(_ request: FileSearchRequest, selection: NSRange, direction: FileSearchNavigation.Direction) -> NSRange? {
        guard !request.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let source = request.content as NSString
        let position = min(source.length, max(0, selection.location == NSNotFound ? 0 : selection.location))
        let end = position + min(max(0, selection.length), source.length - position)
        var remaining = NSRange(location: 0, length: source.length)
        var first: NSRange?
        var previous: NSRange?
        var last: NSRange?
        while remaining.length > 0 {
            if Task.isCancelled { return nil }
            let found = source.range(of: request.query, options: [.caseInsensitive], range: remaining)
            guard found.location != NSNotFound, found.length > 0 else { break }
            if first == nil { first = found }
            switch direction {
            case .next:
                if found.location >= end { return found }
            case .previous:
                if found.location < position { previous = found }
                else if let previous { return previous }
            }
            last = found
            let next = NSMaxRange(found)
            remaining = NSRange(location: next, length: source.length - next)
        }
        guard !Task.isCancelled else { return nil }
        return direction == .next ? first : (previous ?? last)
    }
}

enum EditorReplaceEngine {
    /// Parses "42", "42:10", or "42,10" into 1-based line and optional column.
    static func parseLineColumn(_ input: String) -> (line: Int, column: Int?)? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(whereSeparator: { $0 == ":" || $0 == "," || $0 == " " })
        guard let first = parts.first, let line = Int(first), line >= 1 else { return nil }
        if parts.count >= 2, let col = Int(parts[1]), col >= 1 {
            return (line, col)
        }
        return (line, nil)
    }

    /// Replaces the first occurrence of `query` in `text` (case-insensitive by default).
    static func replaceNext(in text: String, query: String, replacement: String, caseSensitive: Bool = false) -> (updated: String, replaced: Bool) {
        guard !query.isEmpty else { return (text, false) }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        guard let range = text.range(of: query, options: options) else { return (text, false) }
        var updated = text
        updated.replaceSubrange(range, with: replacement)
        return (updated, true)
    }

    /// Replaces every non-overlapping occurrence of `query` in `text` and returns the count.
    static func replaceAll(in text: String, query: String, replacement: String, caseSensitive: Bool = false) -> (updated: String, count: Int) {
        guard !query.isEmpty else { return (text, 0) }
        let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var result = ""
        result.reserveCapacity(text.count)
        var count = 0
        var cursor = text.startIndex
        while cursor < text.endIndex, let range = text.range(of: query, options: options, range: cursor..<text.endIndex) {
            result.append(contentsOf: text[cursor..<range.lowerBound])
            result.append(replacement)
            count += 1
            cursor = range.upperBound
        }
        guard count > 0 else { return (text, 0) }
        result.append(contentsOf: text[cursor..<text.endIndex])
        return (result, count)
    }
}
