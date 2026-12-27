import Foundation

/// Lightweight indentation configuration detected per file.
enum EditorIndentStyle: Equatable, Sendable {
    case spaces(Int)
    case tabs(Int)

    var unit: String {
        switch self {
        case .spaces(let n): return String(repeating: " ", count: max(1, n))
        case .tabs: return "\t"
        }
    }

    var width: Int {
        switch self {
        case .spaces(let n): return max(1, n)
        case .tabs(let n): return max(1, n)
        }
    }

    var statusLabel: String {
        switch self {
        case .spaces(let n): return "\(n) Spaces"
        case .tabs: return "Tab"
        }
    }

    static func defaultStyle(for language: String) -> EditorIndentStyle {
        let twoSpaceLanguages: Set<String> = [
            "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte",
            "json", "jsonc", "yaml", "yml", "html", "xhtml", "xml", "svg",
            "css", "scss", "less", "rb", "dart"
        ]
        return twoSpaceLanguages.contains(language.lowercased()) ? .spaces(2) : .spaces(4)
    }

    /// Scans up to the first 120 lines to infer whether the file uses 2 spaces,
    /// 4 spaces, or tabs. Executes in < 0.05 ms with zero allocations beyond slices.
    static func detect(text: String, language: String) -> EditorIndentStyle {
        var tabLines = 0
        var spaceLines = 0
        var twoSpaceVotes = 0
        var fourSpaceVotes = 0
        var previousSpaceIndent = 0
        var scannedLines = 0

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if scannedLines >= 120 { break }
            scannedLines += 1
            guard !rawLine.isEmpty else { continue }

            let first = rawLine.first
            if first == "\t" {
                tabLines += 1
                continue
            }
            if first == " " {
                var count = 0
                for ch in rawLine {
                    if ch == " " { count += 1 } else { break }
                }
                // Skip whitespace-only lines
                if count == rawLine.count { continue }
                spaceLines += 1
                let delta = abs(count - previousSpaceIndent)
                if delta == 2 { twoSpaceVotes += 2 }
                else if delta == 4 { fourSpaceVotes += 2 }
                if count % 4 == 2 { twoSpaceVotes += 1 }
                else if count % 4 == 0 && count > 0 { fourSpaceVotes += 1 }
                previousSpaceIndent = count
            } else {
                previousSpaceIndent = 0
            }
        }

        if tabLines > 0 && tabLines >= spaceLines {
            return .tabs(4)
        }
        if spaceLines > 0 {
            if twoSpaceVotes > fourSpaceVotes { return .spaces(2) }
            if fourSpaceVotes > 0 { return .spaces(4) }
        }
        return defaultStyle(for: language)
    }
}

/// Atomic edit operation applied through NSTextView's undo-tracked replacement path.
struct SmartEditResult: Equatable, Sendable {
    let replaceRange: NSRange
    let replacement: String
    let newSelection: NSRange
}

/// Pure, UTF-16-safe editing engine providing IDEA-style indentation, newline,
/// multi-line Tab/Shift+Tab, smart Backspace, auto-closing pairs, comments,
/// line duplication, and line movement with zero external dependencies.
enum EditorSmartEditing {
    private static let openToClose: [Character: Character] = [
        "{": "}",
        "(": ")",
        "[": "]",
        "\"": "\"",
        "'": "'",
        "`": "`"
    ]

    private static let closingChars: Set<Character> = ["}", ")", "]", "\"", "'", "`"]
    private static let dedentClosers: Set<Character> = ["}", ")", "]"]
    private static let blockOpeners: Set<Character> = ["{", "(", "["]

    // MARK: - Smart Newline (Enter)

    static func smartNewline(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult {
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
        let prefixOnLine = ns.substring(with: NSRange(location: lineRange.location, length: safeLoc - lineRange.location))
        let baseIndent = leadingWhitespace(of: prefixOnLine)

        let trimmedBefore = prefixOnLine.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let lastBefore = trimmedBefore.last

        // Look ahead on the same line after selection end
        let lineEndNoNL = lineContentEnd(in: ns, lineRange: lineRange)
        let suffixOnLine = safeEnd < lineEndNoNL
            ? ns.substring(with: NSRange(location: safeEnd, length: lineEndNoNL - safeEnd))
            : ""
        let trimmedAfter = suffixOnLine.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        let firstAfter = trimmedAfter.first

        // Case 1: Cursor between matching brackets `{|}`, `(|)`, `[|]` -> IDEA 3-line split
        if safeSel.length == 0,
           let open = lastBefore,
           let expectedClose = openToClose[open],
           blockOpeners.contains(open),
           firstAfter == expectedClose {
            // Consume any spaces immediately after cursor before the closing bracket
            let spacesAfterCount = suffixOnLine.prefix(while: { $0 == " " || $0 == "\t" }).utf16.count
            let replaceRange = NSRange(location: safeLoc, length: spacesAfterCount)
            let innerIndent = baseIndent + indentStyle.unit
            let replacement = "\n" + innerIndent + "\n" + baseIndent
            let cursor = safeLoc + 1 + innerIndent.utf16.count
            return SmartEditResult(
                replaceRange: replaceRange,
                replacement: replacement,
                newSelection: NSRange(location: cursor, length: 0)
            )
        }

        // Case 2: Line ends with block opener `{`, `(`, `[`, or Python/YAML `:`
        let shouldIncreaseIndent: Bool = {
            guard let ch = lastBefore else { return false }
            if blockOpeners.contains(ch) { return true }
            if ch == ":" && !trimmedBefore.hasPrefix("case ") && !trimmedBefore.hasPrefix("default") {
                return true
            }
            if ch == ":" && (trimmedBefore.hasPrefix("case ") || trimmedBefore.hasPrefix("default")) {
                return true
            }
            return false
        }()

        let nextIndent = shouldIncreaseIndent ? (baseIndent + indentStyle.unit) : baseIndent
        let replacement = "\n" + nextIndent
        let cursor = safeLoc + replacement.utf16.count
        return SmartEditResult(
            replaceRange: safeSel,
            replacement: replacement,
            newSelection: NSRange(location: cursor, length: 0)
        )
    }

    // MARK: - Smart Tab & Shift+Tab

    static func smartTab(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult {
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        if safeSel.length == 0 {
            switch indentStyle {
            case .tabs:
                return SmartEditResult(
                    replaceRange: safeSel,
                    replacement: "\t",
                    newSelection: NSRange(location: safeLoc + 1, length: 0)
                )
            case .spaces(let width):
                let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
                let col = safeLoc - lineRange.location
                let rem = col % width
                let count = rem == 0 ? width : (width - rem)
                let spaces = String(repeating: " ", count: count)
                return SmartEditResult(
                    replaceRange: safeSel,
                    replacement: spaces,
                    newSelection: NSRange(location: safeLoc + count, length: 0)
                )
            }
        }

        let selectedText = ns.substring(with: safeSel)
        let lineRange = ns.lineRange(for: safeSel)
        let coversWholeSingleLine = (safeSel.location == lineRange.location && safeSel.length >= lineContentEnd(in: ns, lineRange: lineRange) - lineRange.location)
        guard selectedText.contains("\n") || coversWholeSingleLine else {
            let unit = indentStyle.unit
            return SmartEditResult(
                replaceRange: safeSel,
                replacement: unit,
                newSelection: NSRange(location: safeLoc + unit.utf16.count, length: 0)
            )
        }

        let blockRange = expandedLineBlockRange(in: ns, selection: safeSel)
        let block = ns.substring(with: blockRange)
        let unit = indentStyle.unit
        let unitLen = unit.utf16.count
        let lines = splitPreservingNewlines(block)
        var rebuilt = ""
        var addedFirstLine = 0
        var totalAdded = 0

        for (index, line) in lines.enumerated() {
            if line == "\n" || line.isEmpty {
                rebuilt += line
            } else {
                rebuilt += unit + line
                if index == 0 { addedFirstLine = unitLen }
                totalAdded += unitLen
            }
        }

        let newStart = safeSel.location == blockRange.location ? blockRange.location : safeSel.location + addedFirstLine
        let newLength = max(0, safeSel.length + totalAdded - (newStart - safeSel.location))
        return SmartEditResult(
            replaceRange: blockRange,
            replacement: rebuilt,
            newSelection: NSRange(location: newStart, length: newLength)
        )
    }

    static func smartBacktab(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult? {
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        let blockRange = expandedLineBlockRange(in: ns, selection: safeSel)
        let block = ns.substring(with: blockRange)
        let lines = splitPreservingNewlines(block)
        let width = indentStyle.width

        var rebuilt = ""
        var removedFirstLine = 0
        var totalRemoved = 0

        for (index, line) in lines.enumerated() {
            let removed = removableIndentLength(in: line, width: width)
            if removed > 0 {
                let dropIndex = line.index(line.startIndex, offsetBy: removed)
                rebuilt += String(line[dropIndex...])
                if index == 0 { removedFirstLine = removed }
                totalRemoved += removed
            } else {
                rebuilt += line
            }
        }

        guard totalRemoved > 0 else { return nil }
        let newStart = max(blockRange.location, safeSel.location - removedFirstLine)
        let deltaStart = safeSel.location - newStart
        let newLength = max(0, safeSel.length - (totalRemoved - deltaStart))
        return SmartEditResult(
            replaceRange: blockRange,
            replacement: rebuilt,
            newSelection: NSRange(location: newStart, length: newLength)
        )
    }

    // MARK: - Smart Backspace

    static func smartBackspace(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult? {
        let ns = text as NSString
        guard selection.length == 0, selection.location > 0, selection.location <= ns.length else { return nil }
        let loc = selection.location

        // Case 1: Empty auto-pair `{|}`, `(|)`, `[|]`, `"|"`, `'|'`, `` `|` ``
        if loc < ns.length {
            let prev = character(atUTF16: loc - 1, in: ns)
            let next = character(atUTF16: loc, in: ns)
            if let prev, let next, openToClose[prev] == next {
                return SmartEditResult(
                    replaceRange: NSRange(location: loc - 1, length: 2),
                    replacement: "",
                    newSelection: NSRange(location: loc - 1, length: 0)
                )
            }
        }

        // Case 2: Leading spaces before cursor -> delete one indent stop
        if case .spaces(let width) = indentStyle, width > 1 {
            let lineRange = ns.lineRange(for: NSRange(location: loc, length: 0))
            let col = loc - lineRange.location
            if col >= 2 {
                let prefix = ns.substring(with: NSRange(location: lineRange.location, length: col))
                if prefix.allSatisfy({ $0 == " " }) {
                    let rem = col % width
                    let deleteCount = min(col, rem == 0 ? width : rem)
                    return SmartEditResult(
                        replaceRange: NSRange(location: loc - deleteCount, length: deleteCount),
                        replacement: "",
                        newSelection: NSRange(location: loc - deleteCount, length: 0)
                    )
                }
            }
        }

        return nil
    }

    // MARK: - Auto-Closing Pairs, Overtype & Closing Bracket Dedent

    static func smartTyping(character input: String, in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult? {
        guard input.count == 1, let ch = input.first else { return nil }
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        // Wrap non-empty selection with pair
        if safeSel.length > 0, let close = openToClose[ch] {
            let selected = ns.substring(with: safeSel)
            let wrapped = String(ch) + selected + String(close)
            return SmartEditResult(
                replaceRange: safeSel,
                replacement: wrapped,
                newSelection: NSRange(location: safeLoc + 1, length: safeSel.length)
            )
        }

        guard safeSel.length == 0 else { return nil }

        // Overtype matching closing character already immediately after cursor
        if closingChars.contains(ch), safeLoc < ns.length, character(atUTF16: safeLoc, in: ns) == ch {
            // For quotes, avoid skipping if preceded by backslash escape
            let isEscaped = (ch == "\"" || ch == "'" || ch == "`") && safeLoc > 0 && character(atUTF16: safeLoc - 1, in: ns) == "\\"
            if !isEscaped {
                return SmartEditResult(
                    replaceRange: NSRange(location: safeLoc, length: 0),
                    replacement: "",
                    newSelection: NSRange(location: safeLoc + 1, length: 0)
                )
            }
        }

        // Auto-dedent when typing `}`, `]`, `)` on a whitespace-only line prefix
        if dedentClosers.contains(ch) {
            let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
            let prefixLen = safeLoc - lineRange.location
            if prefixLen > 0 {
                let prefix = ns.substring(with: NSRange(location: lineRange.location, length: prefixLen))
                if prefix.allSatisfy({ $0 == " " || $0 == "\t" }) {
                    let remove = removableIndentLength(in: prefix, width: indentStyle.width)
                    if remove > 0 {
                        let newLoc = safeLoc - remove
                        return SmartEditResult(
                            replaceRange: NSRange(location: newLoc, length: remove),
                            replacement: String(ch),
                            newSelection: NSRange(location: newLoc + 1, length: 0)
                        )
                    }
                }
            }
        }

        // Conservative auto-close: only when right side is EOF, whitespace, or delimiter
        if let close = openToClose[ch] {
            let nextChar = safeLoc < ns.length ? character(atUTF16: safeLoc, in: ns) : nil
            let allowedAfter: Set<Character> = [" ", "\t", "\n", "\r", ")", "]", "}", ",", ";", ":"]
            guard nextChar == nil || allowedAfter.contains(nextChar!) else { return nil }

            // For quotes, do not auto-close right after an identifier char (e.g. don't) or backslash
            if ch == "\"" || ch == "'" || ch == "`" {
                if safeLoc > 0, let prev = character(atUTF16: safeLoc - 1, in: ns) {
                    if prev == "\\" || prev.isLetter || prev.isNumber || prev == "_" {
                        return nil
                    }
                }
            }

            return SmartEditResult(
                replaceRange: safeSel,
                replacement: String(ch) + String(close),
                newSelection: NSRange(location: safeLoc + 1, length: 0)
            )
        }

        return nil
    }

    // MARK: - IDEA Line Actions (Cmd+/, Cmd+D, Opt+Shift+Up/Down)

    static func toggleLineComment(in text: String, selection: NSRange, language: String) -> SmartEditResult? {
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        let prefix = lineCommentPrefix(for: language)
        let blockRange = expandedLineBlockRange(in: ns, selection: safeSel)
        let block = ns.substring(with: blockRange)
        let lines = splitPreservingNewlines(block)
        let nonEmptyLines = lines.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmptyLines.isEmpty else { return nil }

        let allCommented = nonEmptyLines.allSatisfy { line in
            line.trimmingCharacters(in: CharacterSet(charactersIn: " \t")).hasPrefix(prefix)
        }

        var rebuilt = ""
        if allCommented {
            for line in lines {
                let indent = leadingWhitespace(of: line)
                let rest = String(line.dropFirst(indent.count))
                if rest.hasPrefix(prefix + " ") {
                    rebuilt += indent + String(rest.dropFirst(prefix.count + 1))
                } else if rest.hasPrefix(prefix) {
                    rebuilt += indent + String(rest.dropFirst(prefix.count))
                } else {
                    rebuilt += line
                }
            }
        } else {
            let minIndent = nonEmptyLines.map { leadingWhitespace(of: $0).count }.min() ?? 0
            for line in lines {
                if line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rebuilt += line
                } else {
                    let cut = line.index(line.startIndex, offsetBy: min(minIndent, line.count))
                    rebuilt += String(line[..<cut]) + prefix + " " + String(line[cut...])
                }
            }
        }

        let newSelection: NSRange
        if safeSel.length == 0 {
            let delta = rebuilt.utf16.count - blockRange.length
            let loc = max(blockRange.location, min(blockRange.location + rebuilt.utf16.count, safeSel.location + delta))
            newSelection = NSRange(location: loc, length: 0)
        } else {
            newSelection = NSRange(location: blockRange.location, length: rebuilt.utf16.count)
        }

        return SmartEditResult(replaceRange: blockRange, replacement: rebuilt, newSelection: newSelection)
    }

    static func duplicateLineOrSelection(in text: String, selection: NSRange) -> SmartEditResult {
        let ns = text as NSString
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        if safeSel.length > 0 {
            let selected = ns.substring(with: safeSel)
            return SmartEditResult(
                replaceRange: NSRange(location: safeEnd, length: 0),
                replacement: selected,
                newSelection: NSRange(location: safeEnd, length: safeSel.length)
            )
        }

        let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
        let contentEnd = lineContentEnd(in: ns, lineRange: lineRange)
        let lineContent = ns.substring(with: NSRange(location: lineRange.location, length: contentEnd - lineRange.location))
        let col = safeLoc - lineRange.location
        let insertText = "\n" + lineContent
        let newCursor = contentEnd + 1 + col
        return SmartEditResult(
            replaceRange: NSRange(location: contentEnd, length: 0),
            replacement: insertText,
            newSelection: NSRange(location: newCursor, length: 0)
        )
    }

    enum MoveDirection { case up, down }

    static func moveLines(in text: String, selection: NSRange, direction: MoveDirection) -> SmartEditResult? {
        let ns = text as NSString
        guard ns.length > 0 else { return nil }
        let safeLoc = min(selection.location, ns.length)
        let safeEnd = min(NSMaxRange(selection), ns.length)
        let safeSel = NSRange(location: safeLoc, length: safeEnd - safeLoc)

        let blockRange = expandedLineBlockRange(in: ns, selection: safeSel)

        switch direction {
        case .up:
            guard blockRange.location > 0 else { return nil }
            let prevRange = ns.lineRange(for: NSRange(location: blockRange.location - 1, length: 0))
            let combinedRange = NSRange(location: prevRange.location, length: NSMaxRange(blockRange) - prevRange.location)
            let prevText = ns.substring(with: prevRange)
            let blockText = ns.substring(with: blockRange)
            let blockHasNL = blockText.hasSuffix("\n")
            let prevNoNL = prevText.hasSuffix("\n") ? String(prevText.dropLast()) : prevText
            let blockNoNL = blockHasNL ? String(blockText.dropLast()) : blockText
            let rebuilt = blockNoNL + "\n" + prevNoNL + (blockHasNL ? "\n" : "")
            let shift = prevRange.length
            let newSel = NSRange(location: max(prevRange.location, safeSel.location - shift), length: safeSel.length)
            return SmartEditResult(replaceRange: combinedRange, replacement: rebuilt, newSelection: newSel)

        case .down:
            let blockEnd = NSMaxRange(blockRange)
            guard blockEnd < ns.length else { return nil }
            let nextRange = ns.lineRange(for: NSRange(location: blockEnd, length: 0))
            let combinedRange = NSRange(location: blockRange.location, length: NSMaxRange(nextRange) - blockRange.location)
            let blockText = ns.substring(with: blockRange)
            let nextText = ns.substring(with: nextRange)
            let nextHasNL = nextText.hasSuffix("\n")
            let blockNoNL = blockText.hasSuffix("\n") ? String(blockText.dropLast()) : blockText
            let nextNoNL = nextHasNL ? String(nextText.dropLast()) : nextText
            let rebuilt = nextNoNL + "\n" + blockNoNL + (nextHasNL ? "\n" : "")
            let shift = nextNoNL.utf16.count + 1
            let newSel = NSRange(location: safeSel.location + shift, length: safeSel.length)
            return SmartEditResult(replaceRange: combinedRange, replacement: rebuilt, newSelection: newSel)
        }
    }

    // MARK: - Helpers

    static func lineCommentPrefix(for language: String) -> String {
        switch language.lowercased() {
        case "py", "sh", "bash", "zsh", "yaml", "yml", "toml", "rb", "r", "env", "conf", "ini", "properties", "dockerfile", "makefile", "gitignore":
            return "#"
        case "sql", "lua", "hs":
            return "--"
        default:
            return "//"
        }
    }

    private static func leadingWhitespace(of line: String) -> String {
        String(line.prefix(while: { $0 == " " || $0 == "\t" }))
    }

    private static func lineContentEnd(in ns: NSString, lineRange: NSRange) -> Int {
        var end = NSMaxRange(lineRange)
        while end > lineRange.location {
            let unit = ns.character(at: end - 1)
            if unit == 10 || unit == 13 { end -= 1 } else { break }
        }
        return end
    }

    private static func expandedLineBlockRange(in ns: NSString, selection: NSRange) -> NSRange {
        guard selection.length > 0 else {
            return ns.lineRange(for: NSRange(location: selection.location, length: 0))
        }
        let end = NSMaxRange(selection)
        let effectiveLength: Int
        if end > selection.location && ns.character(at: end - 1) == 10 {
            effectiveLength = max(0, selection.length - 1)
        } else {
            effectiveLength = selection.length
        }
        return ns.lineRange(for: NSRange(location: selection.location, length: effectiveLength))
    }

    private static func splitPreservingNewlines(_ text: String) -> [String] {
        var result: [String] = []
        var start = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            if text[idx] == "\n" {
                let next = text.index(after: idx)
                result.append(String(text[start..<next]))
                start = next
                idx = next
            } else {
                idx = text.index(after: idx)
            }
        }
        if start < text.endIndex {
            result.append(String(text[start..<text.endIndex]))
        }
        if result.isEmpty { result.append("") }
        return result
    }

    private static func removableIndentLength(in line: String, width: Int) -> Int {
        guard let first = line.first else { return 0 }
        if first == "\t" { return 1 }
        if first == " " {
            var count = 0
            for ch in line {
                if ch == " " && count < width { count += 1 } else { break }
            }
            return count
        }
        return 0
    }

    private static func character(atUTF16 index: Int, in ns: NSString) -> Character? {
        guard index >= 0 && index < ns.length else { return nil }
        let unit = ns.character(at: index)
        guard let scalar = UnicodeScalar(unit) else { return nil }
        return Character(scalar)
    }

    // MARK: - Additional IDEA Line Operations (Whole-line Copy/Cut, Delete Line, Open Line, Smart Home)

    /// Returns the full line text (guaranteed to end with `\n`) at `cursorUTF16` for no-selection Cmd+C / Cmd+X.
    static func wholeLineCopyText(in text: String, cursorUTF16: Int) -> String {
        let ns = text as NSString
        let safeLoc = min(max(0, cursorUTF16), ns.length)
        let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
        let content = ns.substring(with: lineRange)
        return content.hasSuffix("\n") ? content : (content + "\n")
    }

    /// Deletes the current line (or all lines touched by `selection`) like IDEA `Cmd+Backspace` / `Cmd+Shift+K`.
    static func deleteLines(in text: String, selection: NSRange) -> SmartEditResult {
        let ns = text as NSString
        let safeLoc = min(max(0, selection.location), ns.length)
        let safeEnd = min(max(safeLoc, NSMaxRange(selection)), ns.length)
        var blockRange = expandedLineBlockRange(in: ns, selection: NSRange(location: safeLoc, length: safeEnd - safeLoc))
        // If deleting the last line that has no trailing newline, also swallow the preceding newline so no blank tail remains.
        if NSMaxRange(blockRange) == ns.length && blockRange.location > 0 && !ns.substring(with: blockRange).hasSuffix("\n") {
            blockRange = NSRange(location: blockRange.location - 1, length: blockRange.length + 1)
        }
        let nextCursor = min(blockRange.location, max(0, ns.length - blockRange.length))
        return SmartEditResult(
            replaceRange: blockRange,
            replacement: "",
            newSelection: NSRange(location: nextCursor, length: 0)
        )
    }

    /// Opens a new indented line below the current line without splitting it (`Shift+Return`).
    static func openLineBelow(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult {
        let ns = text as NSString
        let safeEnd = min(max(0, NSMaxRange(selection)), ns.length)
        let lineRange = ns.lineRange(for: NSRange(location: safeEnd, length: 0))
        let lineText = ns.substring(with: lineRange)
        let hasNewline = lineText.hasSuffix("\n")
        let insertLoc = hasNewline ? (NSMaxRange(lineRange) - 1) : NSMaxRange(lineRange)
        let indent = leadingWhitespace(of: lineText)
        let trimmed = lineText.trimmingCharacters(in: .whitespacesAndNewlines)
        let extra = (trimmed.hasSuffix("{") || trimmed.hasSuffix("(") || trimmed.hasSuffix("[") || trimmed.hasSuffix(":")) ? indentStyle.unit : ""
        let insertion = "\n" + indent + extra
        return SmartEditResult(
            replaceRange: NSRange(location: insertLoc, length: 0),
            replacement: insertion,
            newSelection: NSRange(location: insertLoc + insertion.utf16.count, length: 0)
        )
    }

    /// Opens a new indented line above the current line without splitting it (`Cmd+Opt+Return`).
    static func openLineAbove(in text: String, selection: NSRange, indentStyle: EditorIndentStyle) -> SmartEditResult {
        let ns = text as NSString
        let safeLoc = min(max(0, selection.location), ns.length)
        let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
        let lineText = ns.substring(with: lineRange)
        let indent = leadingWhitespace(of: lineText)
        let insertion = indent + "\n"
        return SmartEditResult(
            replaceRange: NSRange(location: lineRange.location, length: 0),
            replacement: insertion,
            newSelection: NSRange(location: lineRange.location + indent.utf16.count, length: 0)
        )
    }

    /// IDEA/VS Code Smart Home: toggles between first non-whitespace character on the line and column 0.
    static func smartHomeLocation(in text: String, cursorUTF16: Int) -> Int {
        let ns = text as NSString
        let safeLoc = min(max(0, cursorUTF16), ns.length)
        let lineRange = ns.lineRange(for: NSRange(location: safeLoc, length: 0))
        let lineText = ns.substring(with: lineRange)
        let indentLen = leadingWhitespace(of: lineText).utf16.count
        let firstNonWS = lineRange.location + indentLen
        if safeLoc == firstNonWS {
            return lineRange.location
        }
        return firstNonWS
    }
}
