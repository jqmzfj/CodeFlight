import SwiftUI
import AppKit

struct EditorLineTarget: Equatable, Sendable {
    let id: UUID
    let file: String
    let line: Int
    let column: Int?

    init(file: String, line: Int, column: Int? = nil, id: UUID = UUID()) {
        self.id = id
        self.file = file
        self.line = max(1, line)
        self.column = column.map { max(1, $0) }
    }
}

struct ProjectSearchMatch: Identifiable, Hashable, Sendable {
    let id: String
    let absolutePath: String
    let relativePath: String
    let line: Int
    let column: Int
    let snippet: String

    init(absolutePath: String, relativePath: String, line: Int, column: Int, snippet: String) {
        self.id = "\(relativePath):\(line):\(column)"
        self.absolutePath = absolutePath
        self.relativePath = relativePath
        self.line = line
        self.column = column
        self.snippet = snippet
    }
}

enum ProjectTextSearchService {
    private static let skippedDirectories: Set<String> = [
        ".git", ".build", ".swiftpm", "node_modules", "dist", "build",
        "target", "vendor", ".idea", ".vscode", "DerivedData", "Pods", "__pycache__"
    ]
    private static let maxFileBytes = 1024 * 1024

    static let defaultExcludeGlob = "dist,build,.build,node_modules,*.lock,package-lock.json"

    static func search(
        query: String,
        in projectPath: String,
        caseSensitive: Bool = false,
        isRegex: Bool = false,
        fileGlob: String = "",
        excludeGlob: String = defaultExcludeGlob,
        limit: Int = 300
    ) async -> [ProjectSearchMatch] {
        let trimmed = query.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty, !projectPath.isEmpty else { return [] }
        let isGitRepo = FileManager.default.fileExists(atPath: URL(fileURLWithPath: projectPath).appendingPathComponent(".git").path)
        if isGitRepo {
            let gitResults = await searchWithGitGrep(
                query: trimmed,
                in: projectPath,
                caseSensitive: caseSensitive,
                isRegex: isRegex,
                fileGlob: fileGlob,
                excludeGlob: excludeGlob,
                limit: limit
            )
            if let gitResults { return gitResults }
        }
        return await searchFilesystem(
            query: trimmed,
            in: projectPath,
            caseSensitive: caseSensitive,
            isRegex: isRegex,
            fileGlob: fileGlob,
            excludeGlob: excludeGlob,
            limit: limit
        )
    }

    private static func searchWithGitGrep(
        query: String,
        in projectPath: String,
        caseSensitive: Bool,
        isRegex: Bool,
        fileGlob: String,
        excludeGlob: String,
        limit: Int
    ) async -> [ProjectSearchMatch]? {
        var args = ["git", "grep", "-n", "-I", "--column", "--no-color", "--max-count=50"]
        if !caseSensitive { args.append("-i") }
        args.append(isRegex ? "-E" : "-F")
        args.append("-e")
        args.append(Shell.quote(query))
        let globs = parseGlobs(fileGlob)
        let excludes = parseGlobs(excludeGlob)
        if !globs.isEmpty || !excludes.isEmpty {
            args.append("--")
            for glob in globs {
                args.append(Shell.quote(":(glob)\(glob)"))
            }
            for pattern in excludes {
                let spec = pattern.contains("/") || pattern.contains("*") ? pattern : "**/*\(pattern)*/**"
                let exactSpec = pattern.contains("*") ? pattern : "\(pattern)"
                args.append(Shell.quote(":(exclude,glob)\(exactSpec)"))
                if !pattern.contains("*") && !pattern.contains("/") {
                    args.append(Shell.quote(":(exclude,glob)**/\(pattern)/**"))
                } else if spec != exactSpec && !pattern.contains("/") {
                    args.append(Shell.quote(":(exclude,glob)**/\(pattern)"))
                }
            }
        }
        let command = args.joined(separator: " ")
        let result = await CommandRunner.run(command: command, cwd: projectPath, outputLimit: 2 * 1024 * 1024)
        // git grep exits 0 on matches, 1 on no matches, 2+ on error (e.g. bad regex)
        guard result.status == 0 || result.status == 1 else { return nil }
        guard result.status == 0 else { return [] }
        return parseGitGrepOutput(result.output, projectPath: projectPath, limit: limit)
    }

    static func parseGitGrepOutput(_ output: String, projectPath: String, limit: Int = 300) -> [ProjectSearchMatch] {
        var matches: [ProjectSearchMatch] = []
        matches.reserveCapacity(min(limit, 128))
        let rootURL = URL(fileURLWithPath: projectPath)
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            if matches.count >= limit { break }
            // Format: relative/path:line:column:snippet
            guard let firstColon = rawLine.firstIndex(of: ":") else { continue }
            let relPath = String(rawLine[..<firstColon])
            let afterPath = rawLine[rawLine.index(after: firstColon)...]
            guard let secondColon = afterPath.firstIndex(of: ":"),
                  let lineNum = Int(afterPath[..<secondColon]) else { continue }
            let afterLine = afterPath[afterPath.index(after: secondColon)...]
            guard let thirdColon = afterLine.firstIndex(of: ":"),
                  let colNum = Int(afterLine[..<thirdColon]) else { continue }
            let snippetRaw = String(afterLine[afterLine.index(after: thirdColon)...])
            let snippet = snippetRaw.count > 260 ? String(snippetRaw.prefix(260)) + "…" : snippetRaw
            let absPath = rootURL.appendingPathComponent(relPath).path
            matches.append(ProjectSearchMatch(
                absolutePath: absPath,
                relativePath: relPath,
                line: lineNum,
                column: colNum,
                snippet: snippet
            ))
        }
        return matches
    }

    private static func searchFilesystem(
        query: String,
        in projectPath: String,
        caseSensitive: Bool,
        isRegex: Bool,
        fileGlob: String,
        excludeGlob: String,
        limit: Int
    ) async -> [ProjectSearchMatch] {
        let globs = parseGlobs(fileGlob)
        let excludes = parseGlobs(excludeGlob)
        return await Task.detached(priority: .userInitiated) {
            let regex: NSRegularExpression?
            if isRegex {
                let options: NSRegularExpression.Options = caseSensitive ? [] : [.caseInsensitive]
                regex = try? NSRegularExpression(pattern: query, options: options)
                if regex == nil { return [] }
            } else {
                regex = nil
            }
            let rootURL = URL(fileURLWithPath: projectPath)
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
                options: [.skipsPackageDescendants]
            ) else { return [] }

            var results: [ProjectSearchMatch] = []
            while let url = enumerator.nextObject() as? URL {
                if Task.isCancelled || results.count >= limit { break }
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    if skippedDirectories.contains(url.lastPathComponent) {
                        enumerator.skipDescendants()
                    }
                    continue
                }
                guard values?.isRegularFile == true,
                      (values?.fileSize ?? Int.max) <= maxFileBytes else { continue }
                let relPath = url.path.hasPrefix(projectPath + "/")
                    ? String(url.path.dropFirst(projectPath.count + 1))
                    : url.lastPathComponent
                if !globs.isEmpty && !matchesAnyGlob(relPath, globs: globs) { continue }
                if !excludes.isEmpty && matchesAnyExclude(relPath, excludes: excludes) { continue }
                guard let data = try? Data(contentsOf: url),
                      !data.prefix(4096).contains(0),
                      let text = String(data: data, encoding: .utf8) else { continue }
                let compareOptions: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
                var lineNum = 0
                for lineSub in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
                    lineNum += 1
                    if results.count >= limit { break }
                    let lineStr = String(lineSub)
                    let col: Int?
                    if let regex {
                        let ns = lineStr as NSString
                        if let match = regex.firstMatch(in: lineStr, range: NSRange(location: 0, length: ns.length)) {
                            col = match.range.location + 1
                        } else {
                            col = nil
                        }
                    } else if let range = lineStr.range(of: query, options: compareOptions) {
                        col = lineStr.distance(from: lineStr.startIndex, to: range.lowerBound) + 1
                    } else {
                        col = nil
                    }
                    if let col {
                        let snippet = lineStr.count > 260 ? String(lineStr.prefix(260)) + "…" : lineStr
                        results.append(ProjectSearchMatch(
                            absolutePath: url.path,
                            relativePath: relPath,
                            line: lineNum,
                            column: col,
                            snippet: snippet
                        ))
                    }
                }
            }
            return results
        }.value
    }

    static func parseGlobs(_ input: String) -> [String] {
        input
            .split(whereSeparator: { $0 == "," || $0 == ";" || $0 == " " })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func matchesAnyGlob(_ path: String, globs: [String]) -> Bool {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        return globs.contains { pattern in
            fnmatch(pattern, filename, 0) == 0 || fnmatch(pattern, path, 0) == 0
        }
    }

    static func matchesAnyExclude(_ path: String, excludes: [String]) -> Bool {
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let segments = path.split(separator: "/").map(String.init)
        return excludes.contains { pattern in
            if fnmatch(pattern, filename, 0) == 0 || fnmatch(pattern, path, 0) == 0 {
                return true
            }
            if !pattern.contains("*") && !pattern.contains("/") {
                return segments.contains(pattern)
            }
            return false
        }
    }
}

/// IDEA-style "Find in Files" (`⌘⇧F`) modal: fast project-wide text search
/// with live preview snippet and one-key jump to exact line and column.
struct ProjectTextSearchSheet: View {
    @ObservedObject var model: WorkbenchModel
    @Environment(\.dismiss) private var dismiss

    @State private var query = ""
    @State private var fileGlob = ""
    @AppStorage("search.excludeGlob") private var excludeGlob = ProjectTextSearchService.defaultExcludeGlob
    @State private var caseSensitive = false
    @State private var isRegex = false
    @State private var matches: [ProjectSearchMatch] = []
    @State private var selectedID: String?
    @State private var searching = false
    @State private var previewLines: [(number: Int, text: String)] = []
    @FocusState private var queryFocused: Bool

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var selectedMatch: ProjectSearchMatch? {
        matches.first(where: { $0.id == selectedID }) ?? matches.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top IDEA-style search bar
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    TextField(text("在项目中搜索代码内容…", "Find in project files…"), text: $query)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($queryFocused)
                        .onSubmit { openSelectedMatch() }
                    if searching {
                        ProgressView().controlSize(.small)
                    } else if !query.isEmpty {
                        Text(text("\(matches.count)\(matches.count >= 300 ? "+" : "") 条匹配", "\(matches.count)\(matches.count >= 300 ? "+" : "") matches"))
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    Toggle(isOn: $caseSensitive) {
                        Text("Aa").font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help(text("区分大小写", "Match Case"))

                    Toggle(isOn: $isRegex) {
                        Text(".*").font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                    .toggleStyle(.button)
                    .controlSize(.small)
                    .help(text("正则表达式", "Regular Expression"))

                    Divider().frame(height: 14)

                    HStack(spacing: 4) {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField(text("包含 (如 *.vue)", "Include (*.vue)"), text: $fileGlob)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 110)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))

                    HStack(spacing: 4) {
                        Image(systemName: "nosign")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        TextField(text("排除 (如 dist,*.lock)", "Exclude (dist,*.lock)"), text: $excludeGlob)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(width: 130)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
                    .help(text("排除目录或文件后缀，逗号分隔", "Exclude directories or file globs, comma-separated"))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(WorkbenchChrome.raised)

            Divider()

            // Upper results list
            if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.system(size: 24))
                        .foregroundStyle(.tertiary)
                    Text(text("输入关键字即可在当前项目中毫秒级全文搜索", "Type to search across all files in the current project"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                .background(WorkbenchChrome.editor)
            } else if !searching && matches.isEmpty {
                VStack(spacing: 6) {
                    Text(text("没有找到匹配的内容", "No occurrences found"))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    if !fileGlob.isEmpty {
                        Text(text("当前文件过滤：\(fileGlob)", "File mask: \(fileGlob)"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                .background(WorkbenchChrome.editor)
            } else {
                List(selection: $selectedID) {
                    ForEach(matches) { match in
                        matchRow(match)
                            .tag(match.id)
                            .listRowInsets(EdgeInsets(top: 2, leading: 8, bottom: 2, trailing: 8))
                            .listRowSeparator(.hidden)
                            .onTapGesture(count: 2) {
                                selectedID = match.id
                                openSelectedMatch()
                            }
                            .onTapGesture(count: 1) {
                                selectedID = match.id
                            }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(WorkbenchChrome.editor)
                .frame(minHeight: 190, maxHeight: 280)
            }

            // Bottom live context preview (IDEA Find in Files style)
            if let current = selectedMatch {
                Divider()
                VStack(spacing: 0) {
                    HStack(spacing: 8) {
                        Image(systemName: "doc.text")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(current.relativePath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(":\(current.line)")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                        Spacer()
                        Button(text("跳转到此行", "Open at line")) { openSelectedMatch() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(WorkbenchChrome.raised)

                    Divider()

                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(previewLines, id: \.number) { item in
                                HStack(alignment: .top, spacing: 10) {
                                    Text("\(item.number)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(item.number == current.line ? Color.accentColor : Color.secondary.opacity(0.65))
                                        .frame(width: 40, alignment: .trailing)
                                    Text(item.text.isEmpty ? " " : item.text)
                                        .font(.system(size: 11.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 2)
                                .background(item.number == current.line ? Color.accentColor.opacity(0.14) : Color.clear)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .frame(height: 155)
                    .background(WorkbenchChrome.editor)
                }
            }

            Divider()

            HStack {
                Text(text("↑↓ 切换结果 · 回车或双击跳转 · Esc 关闭", "↑↓ Navigate · Return or double-click to open · Esc to close"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                Button(text("关闭", "Close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(WorkbenchChrome.panel)
        }
        .frame(minWidth: 700, idealWidth: 780, maxWidth: .infinity, minHeight: 460, idealHeight: 540)
        .resizableSheet(minimumWidth: 660, minimumHeight: 420, language: model.language)
        .onAppear {
            if query.isEmpty, let seed = EditorTextView.activeSelectedSearchSeed() {
                query = seed
            }
            DispatchQueue.main.async { queryFocused = true }
        }
        .task(id: "\(query)|\(caseSensitive)|\(isRegex)|\(fileGlob)|\(excludeGlob)") {
            let currentQuery = query.trimmingCharacters(in: .newlines)
            guard !currentQuery.isEmpty, let project = model.selectedProject else {
                matches = []; selectedID = nil; searching = false
                return
            }
            searching = true
            do { try await Task.sleep(nanoseconds: 140_000_000) } catch { return }
            let results = await ProjectTextSearchService.search(
                query: currentQuery,
                in: project.path,
                caseSensitive: caseSensitive,
                isRegex: isRegex,
                fileGlob: fileGlob,
                excludeGlob: excludeGlob
            )
            guard !Task.isCancelled else { return }
            matches = results
            selectedID = results.first?.id
            searching = false
        }
        .task(id: selectedMatch?.id) {
            guard let current = selectedMatch else { previewLines = []; return }
            let loaded = await Task.detached(priority: .userInitiated) { () -> [(Int, String)] in
                guard let content = try? String(contentsOfFile: current.absolutePath, encoding: .utf8) else { return [] }
                let allLines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                let start = max(1, current.line - 4)
                let end = min(allLines.count, current.line + 6)
                guard start <= end else { return [] }
                return (start...end).map { idx in (idx, String(allLines[idx - 1])) }
            }.value
            guard !Task.isCancelled else { return }
            previewLines = loaded
        }
        .onChange(of: model.selectedProjectID) { _ in dismiss() }
    }

    private func matchRow(_ match: ProjectSearchMatch) -> some View {
        let url = URL(fileURLWithPath: match.relativePath)
        let name = url.lastPathComponent
        let dir = url.deletingLastPathComponent().path
        return HStack(spacing: 8) {
            Text(name)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(":\(match.line)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Color.accentColor)
            Text(match.snippet.trimmingCharacters(in: .whitespaces))
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if dir != "." && !dir.isEmpty {
                Text(dir)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 3)
    }

    private func openSelectedMatch() {
        guard let current = selectedMatch else { return }
        dismiss()
        model.openFileAtLine(current.absolutePath, line: current.line, column: current.column)
    }
}

/// IDEA-style "Go to Line:Column" (`⌘L`) compact modal.
struct GoToLineSheet: View {
    @ObservedObject var model: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @FocusState private var fieldFocused: Bool

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var totalLines: Int {
        max(1, model.editorDraft.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count)
    }
    private var parsed: (line: Int, column: Int?)? { EditorReplaceEngine.parseLineColumn(input) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("跳转到行号", "Go to Line / Column"), systemImage: "arrow.right.to.line")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                Text(text("共 \(totalLines) 行", "\(totalLines) lines"))
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            TextField(text("输入 行号 或 行号:列号（如 42 或 42:10）", "Enter line or line:column (e.g. 42 or 42:10)"), text: $input)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 13, design: .monospaced))
                .focused($fieldFocused)
                .onSubmit { jump() }
            HStack {
                Spacer()
                Button(text("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(text("跳转", "Go")) { jump() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(parsed == nil)
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear { DispatchQueue.main.async { fieldFocused = true } }
    }

    private func jump() {
        guard let parsed, !model.selectedFile.isEmpty else { return }
        let clampedLine = min(max(1, parsed.line), totalLines)
        dismiss()
        model.openFileAtLine(model.selectedFile, line: clampedLine, column: parsed.column)
    }
}
