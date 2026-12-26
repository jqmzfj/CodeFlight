import SwiftUI
import AppKit

/// Pure-native, zero-WebKit Markdown renderer for instant preview and live split editing.
/// Parses headings, fenced code blocks, blockquotes, lists, horizontal rules, tables,
/// and inline rich formatting (bold, italic, inline code, links) in < 2ms.
enum MarkdownBlockParser {
    enum Block: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case codeBlock(language: String, code: String)
        case blockquote(String)
        case listItem(marker: String, text: String, indent: Int)
        case table(headers: [String], rows: [[String]])
        case divider
    }

    static func parse(_ markdown: String) -> [Block] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var blocks: [Block] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // Fenced code block ```lang
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = String(trimmed.prefix(3))
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count && !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                blocks.append(.codeBlock(language: lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // Horizontal rule
            if trimmed.count >= 3,
               (trimmed.allSatisfy({ $0 == "-" || $0 == " " }) && trimmed.filter({ $0 == "-" }).count >= 3) ||
               (trimmed.allSatisfy({ $0 == "*" || $0 == " " }) && trimmed.filter({ $0 == "*" }).count >= 3) ||
               (trimmed.allSatisfy({ $0 == "_" || $0 == " " }) && trimmed.filter({ $0 == "_" }).count >= 3) {
                blocks.append(.divider)
                i += 1
                continue
            }

            // ATX Heading (# ... ######)
            if trimmed.hasPrefix("#") {
                var level = 0
                for ch in trimmed {
                    if ch == "#" && level < 6 { level += 1 } else { break }
                }
                let rest = trimmed.dropFirst(level)
                if rest.first == " " || rest.isEmpty {
                    blocks.append(.heading(level: level, text: rest.trimmingCharacters(in: .whitespaces)))
                    i += 1
                    continue
                }
            }

            // GFM Table: header row + separator row (`| --- | --- |`)
            if trimmed.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                let headers = splitTableRow(trimmed)
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") { break }
                    rows.append(splitTableRow(rowTrimmed))
                    i += 1
                }
                blocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // Blockquote
            if trimmed.hasPrefix(">") {
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    if qt.hasPrefix(">") {
                        var content = String(qt.dropFirst())
                        if content.hasPrefix(" ") { content.removeFirst() }
                        quoteLines.append(content)
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.blockquote(quoteLines.joined(separator: "\n")))
                continue
            }

            // List item (-, *, +, or 1.)
            if let listMatch = parseListItem(line) {
                blocks.append(.listItem(marker: listMatch.marker, text: listMatch.text, indent: listMatch.indent))
                i += 1
                continue
            }

            // Paragraph (merge contiguous plain lines)
            var paraLines: [String] = [trimmed]
            i += 1
            while i < lines.count {
                let next = lines[i].trimmingCharacters(in: .whitespaces)
                if next.isEmpty || next.hasPrefix("#") || next.hasPrefix("```") || next.hasPrefix("~~~") || next.hasPrefix(">") || parseListItem(lines[i]) != nil {
                    break
                }
                if next.contains("|"), i + 1 < lines.count, isTableSeparator(lines[i + 1]) {
                    break
                }
                paraLines.append(next)
                i += 1
            }
            blocks.append(.paragraph(paraLines.joined(separator: "\n")))
        }
        return blocks
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.contains("-") && t.contains("|") else { return false }
        let allowed = CharacterSet(charactersIn: "|-: ")
        return t.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func parseListItem(_ line: String) -> (marker: String, text: String, indent: Int)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" })
        let indent = leadingSpaces.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2
        let rest = String(line.dropFirst(leadingSpaces.count))
        for bullet in ["- ", "* ", "+ "] {
            if rest.hasPrefix(bullet) {
                let body = String(rest.dropFirst(2))
                if body.hasPrefix("[ ] ") {
                    return ("☐", String(body.dropFirst(4)), indent)
                }
                if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
                    return ("☑", String(body.dropFirst(4)), indent)
                }
                return ("•", body, indent)
            }
        }
        if let dotIdx = rest.firstIndex(of: "."), dotIdx > rest.startIndex {
            let prefix = rest[..<dotIdx]
            let afterDot = rest.index(after: dotIdx)
            if prefix.allSatisfy(\.isNumber), afterDot < rest.endIndex, rest[afterDot] == " " {
                return ("\(prefix).", String(rest[rest.index(after: afterDot)...]), indent)
            }
        }
        return nil
    }
}

struct MarkdownPreviewView: View {
    let markdown: String
    let fontSize: CGFloat
    let language: AppLanguage

    @State private var blocks: [MarkdownBlockParser.Block] = []
    @State private var initialized = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if blocks.isEmpty {
                    Text(Copy.t("空白 Markdown 文档", "Empty Markdown document", language: language))
                        .font(.system(size: fontSize))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        blockView(block)
                    }
                }
            }
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.horizontal, 28)
            .padding(.vertical, 22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(WorkbenchChrome.editor)
        .textSelection(.enabled)
        .task(id: markdown) {
            if !initialized {
                blocks = MarkdownBlockParser.parse(markdown)
                initialized = true
                return
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let source = markdown
            let parsed = await Task.detached(priority: .userInitiated) {
                MarkdownBlockParser.parse(source)
            }.value
            guard !Task.isCancelled else { return }
            blocks = parsed
        }
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlockParser.Block) -> some View {
        switch block {
        case .heading(let level, let text):
            let size: CGFloat = {
                switch level {
                case 1: return fontSize + 11
                case 2: return fontSize + 7
                case 3: return fontSize + 4
                case 4: return fontSize + 2
                default: return fontSize
                }
            }()
            VStack(alignment: .leading, spacing: 6) {
                inlineText(text)
                    .font(.system(size: size, weight: level <= 2 ? .bold : .semibold))
                    .foregroundStyle(.primary)
                if level <= 2 {
                    Rectangle()
                        .fill(WorkbenchChrome.quietSeparator)
                        .frame(height: 1)
                }
            }
            .padding(.top, level == 1 ? 6 : 4)

        case .paragraph(let text):
            inlineText(text)
                .font(.system(size: fontSize))
                .lineSpacing(4)
                .foregroundStyle(.primary)

        case .codeBlock(let lang, let code):
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(lang.isEmpty ? "text" : lang)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                    }
                    .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 5))
                    .help(Copy.t("复制代码块", "Copy code block", language: language))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.035))

                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)

                ScrollView(.horizontal, showsIndicators: false) {
                    Text(code)
                        .font(.system(size: max(11, fontSize - 1), design: .monospaced))
                        .foregroundStyle(.primary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(WorkbenchChrome.panel, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
            )

        case .blockquote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.accentColor.opacity(0.55))
                    .frame(width: 3)
                inlineText(text)
                    .font(.system(size: fontSize))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
            .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

        case .listItem(let marker, let text, let indent):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(marker == "☑" ? Color.accentColor : Color.secondary)
                    .frame(minWidth: 14, alignment: .trailing)
                inlineText(text)
                    .font(.system(size: fontSize))
                    .lineSpacing(3)
                    .foregroundStyle(.primary)
            }
            .padding(.leading, CGFloat(min(indent, 6)) * 16)

        case .table(let headers, let rows):
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 0) {
                        ForEach(Array(headers.enumerated()), id: \.offset) { idx, header in
                            inlineText(header)
                                .font(.system(size: max(11, fontSize - 1), weight: .semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .frame(minWidth: 100, alignment: .leading)
                            if idx + 1 < headers.count {
                                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 0.5)
                            }
                        }
                    }
                    .background(WorkbenchChrome.raised)

                    ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                        Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 0.5)
                        HStack(spacing: 0) {
                            ForEach(0..<headers.count, id: \.self) { cIdx in
                                let value = cIdx < row.count ? row[cIdx] : ""
                                inlineText(value)
                                    .font(.system(size: max(11, fontSize - 1)))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .frame(minWidth: 100, alignment: .leading)
                                if cIdx + 1 < headers.count {
                                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 0.5)
                                }
                            }
                        }
                        .background(rIdx % 2 == 1 ? Color.primary.opacity(0.02) : Color.clear)
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

        case .divider:
            Rectangle()
                .fill(WorkbenchChrome.quietSeparator)
                .frame(height: 1)
                .padding(.vertical, 4)
        }
    }

    private func inlineText(_ source: String) -> Text {
        if let attr = try? AttributedString(
            markdown: source,
            options: AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
        ) {
            return Text(attr)
        }
        return Text(source)
    }
}
