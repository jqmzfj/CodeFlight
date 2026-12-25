import AppKit
import Foundation

struct CompletionCandidate: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case identifier
        case keyword
    }

    let text: String
    let kind: Kind
}

/// Ultra-lightweight, zero-LSP, zero-indexing lexical completion engine.
/// Extracts identifiers from the current file (bounded window for large files)
/// combined with language keywords and ranks by prefix/camelCase match + proximity.
enum EditorCompletionEngine {
    static let largeFileThresholdUTF16 = 200_000
    static let largeFileWindowRadiusUTF16 = 40_000

    static func prefixRange(in text: String, cursorUTF16: Int, language: String) -> (range: NSRange, prefix: String)? {
        let ns = text as NSString
        let safeCursor = min(max(0, cursorUTF16), ns.length)
        guard safeCursor > 0 else { return nil }

        let allowHyphen = ["css", "scss", "less", "html", "xml", "vue", "svelte"].contains(language.lowercased())
        var start = safeCursor
        while start > 0 {
            let unit = ns.character(at: start - 1)
            if isIdentifierUnit(unit, allowHyphen: allowHyphen) {
                start -= 1
            } else {
                break
            }
        }
        let length = safeCursor - start
        guard length > 0 else { return nil }
        let firstUnit = ns.character(at: start)
        // Do not trigger on pure numbers or leading hyphen
        if (firstUnit >= 48 && firstUnit <= 57) || firstUnit == 45 {
            return nil
        }
        let range = NSRange(location: start, length: length)
        return (range, ns.substring(with: range))
    }

    static func suggest(
        in text: String,
        cursorUTF16: Int,
        language: String,
        minPrefixLength: Int = 2,
        maxResults: Int = 8
    ) -> (range: NSRange, items: [CompletionCandidate])? {
        guard let (range, prefix) = prefixRange(in: text, cursorUTF16: cursorUTF16, language: language),
              prefix.count >= minPrefixLength else {
            return nil
        }

        let ns = text as NSString
        let totalLen = ns.length
        let scanStart: Int
        let scanEnd: Int
        if totalLen > largeFileThresholdUTF16 {
            scanStart = max(0, range.location - largeFileWindowRadiusUTF16)
            scanEnd = min(totalLen, NSMaxRange(range) + largeFileWindowRadiusUTF16)
        } else {
            scanStart = 0
            scanEnd = totalLen
        }

        let allowHyphen = ["css", "scss", "less", "html", "xml", "vue", "svelte"].contains(language.lowercased())
        var bestDistanceByWord: [String: Int] = [:]
        bestDistanceByWord.reserveCapacity(128)

        var idx = scanStart
        while idx < scanEnd {
            let unit = ns.character(at: idx)
            if isIdentifierStartUnit(unit) {
                let wordStart = idx
                idx += 1
                while idx < scanEnd && isIdentifierUnit(ns.character(at: idx), allowHyphen: allowHyphen) {
                    idx += 1
                }
                let wordLen = idx - wordStart
                if wordLen >= 2 && wordLen <= 80 {
                    // Skip the exact token currently being typed
                    if !(wordStart == range.location && wordLen == range.length) {
                        let word = ns.substring(with: NSRange(location: wordStart, length: wordLen))
                        if word != prefix {
                            let dist = abs(wordStart - range.location)
                            if let existing = bestDistanceByWord[word] {
                                if dist < existing { bestDistanceByWord[word] = dist }
                            } else {
                                bestDistanceByWord[word] = dist
                            }
                        }
                    }
                }
            } else {
                idx += 1
            }
        }

        let lowerPrefix = prefix.lowercased()
        struct Scored {
            let candidate: CompletionCandidate
            let tier: Int
            let distance: Int
        }

        var scored: [Scored] = []
        scored.reserveCapacity(32)

        for (word, dist) in bestDistanceByWord {
            if let tier = matchTier(candidate: word, prefix: prefix, lowerPrefix: lowerPrefix) {
                scored.append(Scored(candidate: CompletionCandidate(text: word, kind: .identifier), tier: tier, distance: dist))
            }
        }

        for kw in keywords(for: language) where kw != prefix && bestDistanceByWord[kw] == nil {
            if let tier = matchTier(candidate: kw, prefix: prefix, lowerPrefix: lowerPrefix) {
                // Keywords rank just below exact nearby identifiers
                scored.append(Scored(candidate: CompletionCandidate(text: kw, kind: .keyword), tier: tier, distance: Int.max / 2))
            }
        }

        guard !scored.isEmpty else { return nil }
        scored.sort { a, b in
            if a.tier != b.tier { return a.tier < b.tier }
            if a.distance != b.distance { return a.distance < b.distance }
            if a.candidate.text.count != b.candidate.text.count { return a.candidate.text.count < b.candidate.text.count }
            return a.candidate.text < b.candidate.text
        }

        let top = scored.prefix(maxResults).map(\.candidate)
        return (range, top)
    }

    private static func matchTier(candidate: String, prefix: String, lowerPrefix: String) -> Int? {
        if candidate.hasPrefix(prefix) { return 0 }
        let lowerCand = candidate.lowercased()
        if lowerCand.hasPrefix(lowerPrefix) { return 1 }
        // Subsequence match (supports camelCase like `uID` -> `userID`)
        var pIdx = lowerPrefix.startIndex
        for ch in lowerCand {
            if ch == lowerPrefix[pIdx] {
                pIdx = lowerPrefix.index(after: pIdx)
                if pIdx == lowerPrefix.endIndex {
                    return 2
                }
            }
        }
        return nil
    }

    private static func isIdentifierStartUnit(_ u: unichar) -> Bool {
        (u >= 65 && u <= 90) || (u >= 97 && u <= 122) || u == 95 || u == 36
    }

    private static func isIdentifierUnit(_ u: unichar, allowHyphen: Bool) -> Bool {
        isIdentifierStartUnit(u) || (u >= 48 && u <= 57) || (allowHyphen && u == 45)
    }

    static func keywords(for language: String) -> [String] {
        switch language.lowercased() {
        case "swift":
            return ["actor", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "do", "else", "enum", "extension", "false", "final", "for", "func", "guard", "if", "import", "in", "init", "internal", "let", "nil", "override", "private", "protocol", "public", "repeat", "return", "self", "Self", "static", "struct", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak", "where", "while"]
        case "java", "kt", "kts":
            return ["abstract", "boolean", "break", "byte", "case", "catch", "char", "class", "continue", "default", "do", "double", "else", "enum", "extends", "false", "final", "finally", "float", "for", "if", "implements", "import", "instanceof", "int", "interface", "long", "new", "null", "override", "package", "private", "protected", "public", "record", "return", "short", "static", "String", "super", "switch", "synchronized", "this", "throw", "throws", "true", "try", "val", "var", "void", "while"]
        case "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte":
            return ["as", "async", "await", "boolean", "break", "case", "catch", "class", "computed", "const", "continue", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "if", "implements", "import", "in", "instanceof", "interface", "let", "new", "null", "number", "onMounted", "private", "protected", "public", "reactive", "readonly", "ref", "return", "static", "string", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "void", "watch", "while"]
        case "py":
            return ["and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else", "except", "False", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "None", "nonlocal", "not", "or", "pass", "raise", "return", "self", "True", "try", "while", "with", "yield"]
        case "go":
            return ["break", "case", "chan", "const", "continue", "default", "defer", "else", "error", "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface", "make", "map", "nil", "package", "range", "return", "select", "string", "struct", "switch", "true", "type", "var"]
        case "sql":
            return ["AND", "AS", "ASC", "BETWEEN", "BY", "CASE", "COUNT", "CREATE", "DELETE", "DESC", "DISTINCT", "DROP", "ELSE", "END", "EXISTS", "FROM", "GROUP", "HAVING", "IN", "INDEX", "INNER", "INSERT", "INTO", "IS", "JOIN", "LEFT", "LIMIT", "NOT", "NULL", "ON", "OR", "ORDER", "OUTER", "RIGHT", "SELECT", "SET", "SUM", "TABLE", "THEN", "UNION", "UPDATE", "VALUES", "WHEN", "WHERE"]
        case "php":
            return ["abstract", "array", "as", "break", "case", "catch", "class", "const", "continue", "default", "echo", "else", "elseif", "extends", "false", "final", "finally", "fn", "for", "foreach", "function", "if", "implements", "interface", "match", "namespace", "new", "null", "private", "protected", "public", "readonly", "return", "static", "switch", "this", "throw", "trait", "true", "try", "use", "while"]
        case "sh", "bash", "zsh":
            return ["case", "do", "done", "echo", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in", "local", "read", "return", "then", "until", "while"]
        case "css", "scss", "less":
            return ["align-items", "background", "background-color", "border", "border-radius", "box-sizing", "color", "cursor", "display", "flex", "flex-direction", "font-size", "font-weight", "gap", "grid", "height", "justify-content", "margin", "max-width", "opacity", "overflow", "padding", "position", "relative", "absolute", "transition", "width", "z-index"]
        default:
            return []
        }
    }
}

/// Non-activating native AppKit floating panel displaying code completion items
/// right below the text cursor, styled to match Xcode's translucent selection language.
@MainActor
final class EditorCompletionPopup: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onAccept: ((CompletionCandidate) -> Void)?

    private var panel: NSPanel?
    private weak var attachedParentWindow: NSWindow?
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private var candidates: [CompletionCandidate] = []
    private let rowHeight: CGFloat = 24
    private let maxVisibleRows = 8

    var isVisible: Bool {
        panel?.isVisible == true && !candidates.isEmpty
    }

    var selectedCandidate: CompletionCandidate? {
        let row = tableView.selectedRow
        guard row >= 0 && row < candidates.count else { return nil }
        return candidates[row]
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("completion"))
        col.resizingMask = .autoresizingMask
        tableView.addTableColumn(col)
        tableView.headerView = nil
        tableView.backgroundColor = .clear
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.rowHeight = rowHeight
        tableView.selectionHighlightStyle = .regular
        tableView.focusRingType = .none
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(handleDoubleClick)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 8
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.5
        effect.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
        effect.addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: effect.leadingAnchor, constant: 4),
            scrollView.trailingAnchor.constraint(equalTo: effect.trailingAnchor, constant: -4),
            scrollView.topAnchor.constraint(equalTo: effect.topAnchor, constant: 4),
            scrollView.bottomAnchor.constraint(equalTo: effect.bottomAnchor, constant: -4)
        ])

        let p = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.collectionBehavior = [.transient, .ignoresCycle]
        p.contentView = effect
        self.panel = p
        return p
    }

    func show(candidates: [CompletionCandidate], anchorRectInScreen: NSRect, parentWindow: NSWindow) {
        guard !candidates.isEmpty else {
            dismiss()
            return
        }
        self.candidates = candidates
        let p = ensurePanel()
        p.appearance = parentWindow.effectiveAppearance
        tableView.reloadData()
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        tableView.scrollRowToVisible(0)

        let visibleRows = min(candidates.count, maxVisibleRows)
        let height = CGFloat(visibleRows) * (rowHeight + 1) + 8
        let longest = candidates.map(\.text.count).max() ?? 12
        let width = min(340, max(200, CGFloat(longest) * 8.2 + 56))

        var x = anchorRectInScreen.minX
        var y = anchorRectInScreen.minY - height - 4
        if let screenFrame = parentWindow.screen?.visibleFrame {
            if y < screenFrame.minY {
                y = anchorRectInScreen.maxY + 4
            }
            if x + width > screenFrame.maxX - 8 {
                x = max(screenFrame.minX + 8, screenFrame.maxX - width - 8)
            }
        }
        p.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)

        if attachedParentWindow !== parentWindow {
            attachedParentWindow?.removeChildWindow(p)
            parentWindow.addChildWindow(p, ordered: .above)
            attachedParentWindow = parentWindow
        }
        p.orderFront(nil)
    }

    func dismiss() {
        candidates = []
        guard let p = panel else { return }
        attachedParentWindow?.removeChildWindow(p)
        attachedParentWindow = nil
        p.orderOut(nil)
    }

    func moveSelection(delta: Int) {
        guard !candidates.isEmpty else { return }
        let count = candidates.count
        let current = tableView.selectedRow
        let next = ((current < 0 ? 0 : current) + delta + count) % count
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    @objc private func handleDoubleClick() {
        if let chosen = selectedCandidate {
            onAccept?(chosen)
        }
    }

    // MARK: - NSTableViewDataSource & Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        candidates.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < candidates.count else { return nil }
        let item = candidates[row]
        let cellID = NSUserInterfaceItemIdentifier("CompletionRow")
        let cell: CompletionRowView
        if let reused = tableView.makeView(withIdentifier: cellID, owner: self) as? CompletionRowView {
            cell = reused
        } else {
            cell = CompletionRowView()
            cell.identifier = cellID
        }
        cell.configure(with: item)
        return cell
    }
}

private final class CompletionRowView: NSView {
    private let badge = NSTextField(labelWithString: "")
    private let title = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        badge.alignment = .center
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 4
        badge.layer?.masksToBounds = true
        badge.translatesAutoresizingMaskIntoConstraints = false

        title.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        title.lineBreakMode = .byTruncatingTail
        title.translatesAutoresizingMaskIntoConstraints = false

        addSubview(badge)
        addSubview(title)
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 17),
            badge.heightAnchor.constraint(equalToConstant: 16),

            title.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 7),
            title.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            title.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(with candidate: CompletionCandidate) {
        title.stringValue = candidate.text
        switch candidate.kind {
        case .identifier:
            badge.stringValue = "V"
            badge.textColor = .controlAccentColor
            badge.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.16).cgColor
        case .keyword:
            badge.stringValue = "K"
            badge.textColor = .systemPurple
            badge.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.16).cgColor
        }
    }
}
