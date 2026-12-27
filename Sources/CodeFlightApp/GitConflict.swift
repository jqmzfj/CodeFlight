import SwiftUI
import AppKit

enum GitOperationState: String {
    case merging, rebasing, cherryPicking, reverting
    var continueOperation: GitAdvancedOperation {
        switch self {
        case .merging: return .mergeContinue
        case .rebasing: return .rebaseContinue
        case .cherryPicking: return .cherryPickContinue
        case .reverting: return .revertContinue
        }
    }
    var abortOperation: GitAdvancedOperation {
        switch self {
        case .merging: return .mergeAbort
        case .rebasing: return .rebaseAbort
        case .cherryPicking: return .cherryPickAbort
        case .reverting: return .revertAbort
        }
    }
    var skipOperation: GitAdvancedOperation? {
        switch self {
        case .merging: return nil
        case .rebasing: return .rebaseSkip
        case .cherryPicking: return .cherryPickSkip
        case .reverting: return .revertSkip
        }
    }
    func title(_ language: AppLanguage) -> String {
        switch self {
        case .merging: return Copy.t("合并进行中", "Merge in progress", language: language)
        case .rebasing: return Copy.t("变基进行中", "Rebase in progress", language: language)
        case .cherryPicking: return Copy.t("拣选进行中", "Cherry-pick in progress", language: language)
        case .reverting: return Copy.t("撤销提交进行中", "Revert in progress", language: language)
        }
    }
}

struct GitConflictSnapshot {
    static let byteLimit = 2 * 1024 * 1024
    let indexState: String
    let originalData: Data?
    let permissions: Int
    let ours: String?
    let theirs: String?
    let base: String?
    let working: String
    let editable: Bool
    let reason: String
}

extension GitService {
    static func operationState(at path: String) async -> GitOperationState? {
        let gitDirectory = await CommandRunner.run(command: "git rev-parse --absolute-git-dir", cwd: path)
        guard gitDirectory.status == 0 else { return nil }
        let directory = URL(fileURLWithPath: gitDirectory.output.trimmingCharacters(in: .whitespacesAndNewlines))
        let fm = FileManager.default
        if fm.fileExists(atPath: directory.appendingPathComponent("rebase-merge").path) || fm.fileExists(atPath: directory.appendingPathComponent("rebase-apply").path) { return .rebasing }
        if fm.fileExists(atPath: directory.appendingPathComponent("MERGE_HEAD").path) { return .merging }
        if fm.fileExists(atPath: directory.appendingPathComponent("CHERRY_PICK_HEAD").path) { return .cherryPicking }
        if fm.fileExists(atPath: directory.appendingPathComponent("REVERT_HEAD").path) { return .reverting }
        return nil
    }

    static func conflictSnapshot(_ file: String, at path: String) async -> GitConflictSnapshot {
        let index = await CommandRunner.run(command: "git --literal-pathspecs ls-files -u -z -- \(Shell.quote(file))", cwd: path)
        var stages: [Int: (mode: String, hash: String)] = [:]
        for entry in index.output.split(separator: "\0") {
            let metadata = entry.split(separator: "\t", maxSplits: 1).first?.split(separator: " ") ?? []
            if metadata.count == 3, let stage = Int(metadata[2]) { stages[stage] = (String(metadata[0]), String(metadata[1])) }
        }
        let url = URL(fileURLWithPath: path).appendingPathComponent(file)
        let disk = await Task.detached(priority: .userInitiated) { () -> (Data?, Bool) in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return (nil, true) }
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= GitConflictSnapshot.byteLimit,
                  let data = try? Data(contentsOf: url) else { return (nil, false) }
            return (data, true)
        }.value
        var textByStage: [Int: String] = [:]
        var editable = disk.1 && !stages.isEmpty
        for stage in [1, 2, 3] {
            guard let entry = stages[stage] else { continue }
            guard entry.mode == "100644" || entry.mode == "100755" else { editable = false; continue }
            let size = await CommandRunner.run(command: "git cat-file -s \(Shell.quote(entry.hash))", cwd: path)
            guard let count = Int(size.output.trimmingCharacters(in: .whitespacesAndNewlines)), count <= GitConflictSnapshot.byteLimit else { editable = false; continue }
            let blob = await CommandRunner.run(command: "git cat-file blob \(Shell.quote(entry.hash)) | /usr/bin/base64", cwd: path, outputLimit: GitConflictSnapshot.byteLimit * 2)
            guard blob.status == 0, !blob.truncated, let bytes = Data(base64Encoded: blob.output, options: .ignoreUnknownCharacters), bytes.count == count, let text = String(data: bytes, encoding: .utf8), !text.contains("\0") else { editable = false; continue }
            textByStage[stage] = text
        }
        let working: String
        if let data = disk.0 {
            if let value = String(data: data, encoding: .utf8), !value.contains("\0") { working = value }
            else { editable = false; working = "" }
        } else { working = "" }
        return GitConflictSnapshot(indexState: index.output, originalData: disk.0, permissions: stages[2]?.mode == "100755" || (stages[2] == nil && stages[3]?.mode == "100755") ? 0o755 : 0o644, ours: textByStage[2], theirs: textByStage[3], base: textByStage[1], working: working, editable: editable,
                                   reason: "此文件包含二进制、符号链接、非 UTF-8 内容或超过 2 MB。可选择完整版本，或在外部处理后标记解决。 / This file is binary, a symlink, non-UTF-8 or larger than 2 MB. Choose a full version or resolve externally.")
    }

    static func containsConflictMarkers(_ text: String) -> Bool {
        GitConflictBlocks.containsMarkers(text)
    }

    static func saveConflict(_ file: String, result: String?, snapshot: GitConflictSnapshot, at path: String) async -> CommandResult {
        guard snapshot.editable, !snapshot.indexState.isEmpty else { return CommandResult(output: "此文件不支持直接编辑，请重新读取冲突。 / Reload this conflict before editing.", status: 1) }
        if let result, containsConflictMarkers(result) { return CommandResult(output: "结果中仍有冲突标记，请先完成处理。 / Resolve the remaining conflict markers first.", status: 1) }
        let index = await CommandRunner.run(command: "git --literal-pathspecs ls-files -u -z -- \(Shell.quote(file))", cwd: path)
        guard index.status == 0, index.output == snapshot.indexState else { return CommandResult(output: "冲突状态已被其他操作改变，请重新读取后处理。 / The index changed. Reload the conflict.", status: 1) }
        let url = URL(fileURLWithPath: path).appendingPathComponent(file)
        let saved = await Task.detached(priority: .userInitiated) { () -> CommandResult in
            do {
                let fm = FileManager.default
                let attributes = try? fm.attributesOfItem(atPath: url.path)
                if let attributes {
                    guard attributes[.type] as? FileAttributeType == .typeRegular,
                          (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= GitConflictSnapshot.byteLimit else {
                        return CommandResult(output: "磁盘文件的类型或大小已改变，请重新读取。 / The disk file changed. Reload it.", status: 1)
                    }
                }
                let current = attributes == nil ? nil : try Data(contentsOf: url)
                guard current == snapshot.originalData else { return CommandResult(output: "磁盘文件已被其他程序修改，未覆盖文件。请重新读取后处理。 / Another program modified the file. Reload before saving.", status: 1) }
                if let result {
                    try Data(result.utf8).write(to: url, options: .atomic)
                    try fm.setAttributes([.posixPermissions: attributes?[.posixPermissions] ?? snapshot.permissions], ofItemAtPath: url.path)
                }
                return CommandResult(output: "", status: 0)
            } catch { return CommandResult(output: error.localizedDescription, status: 1) }
        }.value
        guard saved.status == 0 else { return saved }
        return await CommandRunner.run(command: result == nil ? "git --literal-pathspecs rm -- \(Shell.quote(file))" : "git --literal-pathspecs add -- \(Shell.quote(file))", cwd: path)
    }

    static func markConflictResolved(_ file: String, at path: String) async -> CommandResult {
        let index = await CommandRunner.run(command: "git --literal-pathspecs ls-files -u -z -- \(Shell.quote(file))", cwd: path)
        guard index.status == 0, !index.output.isEmpty else { return CommandResult(output: "此文件已不处于冲突状态，请刷新。 / This file is no longer conflicted. Refresh the changes.", status: 1) }
        let check = await CommandRunner.run(command: "LC_ALL=C git --literal-pathspecs diff --check -- \(Shell.quote(file))", cwd: path)
        guard !check.output.contains("leftover conflict marker") else { return CommandResult(output: "文件中仍有冲突标记，请处理后再标记解决。 / The file still contains conflict markers.", status: 1) }
        let exists = FileManager.default.fileExists(atPath: URL(fileURLWithPath: path).appendingPathComponent(file).path)
        return await CommandRunner.run(command: exists ? "git --literal-pathspecs add -- \(Shell.quote(file))" : "git --literal-pathspecs rm -- \(Shell.quote(file))", cwd: path)
    }

    static func skipOperation(_ state: GitOperationState, at path: String) async -> CommandResult {
        guard state.skipOperation != nil, await operationState(at: path) == state else {
            return CommandResult(output: "Git 操作状态已改变，请刷新后重试。合并不支持跳过。 / Git operation changed. Refresh and retry. Merge cannot be skipped.", status: 1)
        }
        let command: String
        switch state {
        case .rebasing: command = "git rebase --skip"
        case .cherryPicking: command = "git cherry-pick --skip"
        case .reverting: command = "git revert --skip"
        case .merging: return CommandResult(output: "Merge cannot be skipped.", status: 1)
        }
        return await CommandRunner.run(command: command, cwd: path, environment: ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"])
    }

    static func continueOperation(_ state: GitOperationState, at path: String) async -> CommandResult {
        let command: String
        switch state {
        case .merging: command = "git commit --no-edit"
        case .rebasing: command = "git rebase --continue"
        case .cherryPicking: command = "git cherry-pick --continue"
        case .reverting: command = "git revert --continue"
        }
        return await CommandRunner.run(command: command, cwd: path, environment: ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"])
    }
}

@MainActor
final class GitConflictDocument: ObservableObject {
    let id = UUID()
    let file: String
    let projectPath: String
    @Published var snapshot: GitConflictSnapshot?
    @Published var result = ""
    @Published var deleteResult = false
    @Published var loading = true
    init(file: String, projectPath: String) { self.file = file; self.projectPath = projectPath }
    var isDirty: Bool { guard let snapshot else { return false }; return deleteResult || result != snapshot.working }
    func load() async {
        let value = await GitService.conflictSnapshot(file, at: projectPath)
        guard !Task.isCancelled else { return }
        snapshot = value; result = value.working; deleteResult = false; loading = false
    }
}

struct GitConflictEditor: View {
    @ObservedObject var model: WorkbenchModel
    @ObservedObject var document: GitConflictDocument
    @State private var showBase = false
    @State private var showBlocks = true
    @State private var blocks: [GitConflictBlock] = []
    @State private var parsedResult = ""
    @State private var parsedHasMarkers = false
    @State private var blockIndex = 0
    @State private var lastChoice: (before: String, after: String)?
    @State private var aiSuggesting = false
    @State private var aiSuggestion: AIConflictSuggestion?
    @State private var aiSuggestError: String?
    @State private var showAISuggestionPopover = false
    @State private var aiSuggestionBlockIndex: Int?
    @State private var aiSuggestionSourceSnapshot: String?
    @State private var aiSuggestionTask: Task<Void, Never>?
    @State private var aiAutoAppliedNotice = false
    @State private var aiCopiedConflict = false
    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var change: GitChange { GitChange(path: document.file, state: "UU") }
    private var displayedBlock: GitConflictBlock? {
        guard showBlocks, blocks.indices.contains(blockIndex), !document.deleteResult else { return nil }
        return blocks[blockIndex]
    }
    private var currentBlock: GitConflictBlock? { parsedResult == document.result ? displayedBlock : nil }
    private var resultHasMarkers: Bool { parsedResult != document.result || parsedHasMarkers }
    private var remainingConflictCount: Int { model.gitChanges.filter(\.isConflicted).count }

    var body: some View {
        VStack(spacing: 0) {
            // IDEA-style 3-way merge top toolbar
            HStack(spacing: 8) {
                Label(text("三栏合并", "3-Way Merge"), systemImage: "arrow.triangle.merge")
                    .font(.system(size: 12, weight: .semibold))
                Text(URL(fileURLWithPath: document.file).lastPathComponent)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if document.isDirty {
                    Text(text("未保存", "Unsaved"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }
                if remainingConflictCount > 0 {
                    Button {
                        model.showConflictListSheet = true
                    } label: {
                        Label(text("冲突列表 (\(remainingConflictCount))", "Conflicts (\(remainingConflictCount))"), systemImage: "list.bullet")
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.accentColor)
                }
                Spacer(minLength: 8)
                Menu {
                    if let snapshot = document.snapshot, snapshot.editable {
                        if snapshot.base != nil {
                            Button(showBase ? text("左侧显示本地版本", "Show Local (Yours) on left") : text("左侧查看共同祖先（Base）", "Show Base on left")) {
                                showBase.toggle()
                            }
                        }
                        Button(text("全部采用本地版本（Yours）", "Accept all Local (Yours)")) {
                            applyFullVersion(snapshot.ours)
                        }
                        Button(text("全部采用远程版本（Theirs）", "Accept all Remote (Theirs)")) {
                            applyFullVersion(snapshot.theirs)
                        }
                        Divider()
                    }
                    Button(text("重新读取冲突", "Reload conflict")) { model.reloadConflictDocument() }
                    Button(text("文件已在外部处理，标记解决", "Mark externally resolved")) { model.markConflictResolved(change) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(model.isGitBusy)
                .help(text("更多冲突操作", "More conflict actions"))

                if let snapshot = document.snapshot, snapshot.editable {
                    Button(text("应用并标记解决", "Apply & Resolve")) { model.saveConflictDocument() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(model.isGitBusy || (!document.deleteResult && resultHasMarkers))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(WorkbenchChrome.raised)

            if model.gitOperationState == .rebasing {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(text("变基提示：左侧（Ours）是目标分支，右侧（Theirs）是正在重放的本地提交。", "Rebase note: Left (Ours) is the target branch; Right (Theirs) is the commit being replayed."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.orange.opacity(0.06))
            }

            Divider()

            if document.loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let snapshot = document.snapshot {
                if snapshot.editable {
                    // Conflict block navigation & quick accept bar
                    HStack(spacing: 8) {
                        if !blocks.isEmpty {
                            HStack(spacing: 2) {
                                Button { blockIndex = max(0, blockIndex - 1) } label: { Image(systemName: "chevron.up") }
                                    .disabled(blockIndex == 0)
                                    .help(text("上一个冲突块", "Previous conflict"))
                                Text(text("冲突 \(blockIndex + 1) / \(blocks.count)", "Conflict \(blockIndex + 1) / \(blocks.count)"))
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .padding(.horizontal, 4)
                                Button { blockIndex = min(blocks.count - 1, blockIndex + 1) } label: { Image(systemName: "chevron.down") }
                                    .disabled(blockIndex + 1 >= blocks.count)
                                    .help(text("下一个冲突块", "Next conflict"))
                            }

                            Divider().frame(height: 12)

                            Button {
                                choose(.ours)
                            } label: {
                                Label(text("采纳本地", "Accept Local"), systemImage: "chevron.right.2")
                            }
                            .help(text("将当前冲突块的本地版本写入中间结果（>>）", "Apply Local (Yours) for current block"))

                            Button {
                                choose(.theirs)
                            } label: {
                                Label(text("采纳远程", "Accept Remote"), systemImage: "chevron.left.2")
                            }
                            .help(text("将当前冲突块的远程版本写入中间结果（<<）", "Apply Remote (Theirs) for current block"))

                            Menu(text("采纳两侧", "Accept Both")) {
                                Button(text("先本地，再远程", "Local then Remote")) { choose(.oursThenTheirs) }
                                Button(text("先远程，再本地", "Remote then Local")) { choose(.theirsThenOurs) }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()

                            Button {
                                requestAIConflictSuggestion()
                            } label: {
                                if aiSuggesting {
                                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                                } else {
                                    Label(text("AI 建议合并", "AI Merge"), systemImage: "sparkles")
                                }
                            }
                            .disabled(aiSuggesting || currentBlock == nil)
                            .popover(isPresented: $showAISuggestionPopover, arrowEdge: .bottom) {
                                aiConflictSuggestionPopover
                            }
                        } else if !resultHasMarkers, !document.deleteResult {
                            Label(text("所有冲突标记已清除，请检查中间结果后点击「应用并标记解决」", "All conflict markers cleared; review Result and click Apply & Resolve"), systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.green)
                        }

                        Spacer()

                        if let lastChoice, document.result == lastChoice.after {
                            Button {
                                document.result = lastChoice.before
                                self.lastChoice = nil
                            } label: {
                                Label(text("撤销上次采纳", "Undo last"), systemImage: "arrow.uturn.backward")
                            }
                        }

                        Picker("", selection: $showBlocks) {
                            Text(text("按冲突块", "By block")).tag(true)
                            Text(text("整份文件", "Full file")).tag(false)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 136)
                        .onChange(of: showBlocks) { _ in showBase = false }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(WorkbenchChrome.panel)
                    .disabled(model.isGitBusy || parsedResult != document.result)

                    Divider()

                    // IDEA 3-Column Side-by-Side Merge View: Local (Left) | Result (Center) | Remote (Right)
                    WorkbenchSplit("conflict.threeway.left", axis: .vertical, initial: 280, minimum: 170, otherMinimum: 420) {
                        sidePane(
                            title: showBase && snapshot.base != nil ? text("共同祖先（Base）", "Base") : text("本地版本（Yours）", "Local (Yours)"),
                            accent: .accentColor,
                            content: displayedBlock != nil ? (showBase && displayedBlock?.base != nil ? displayedBlock?.base : displayedBlock?.ours) : (showBase && snapshot.base != nil ? snapshot.base : snapshot.ours),
                            hasBase: (displayedBlock?.base ?? snapshot.base) != nil,
                            isLeft: true
                        )
                    } second: {
                        WorkbenchSplit("conflict.threeway.right", axis: .vertical, initial: 280, minimum: 170, otherMinimum: 220, resizesSecond: true) {
                            centerResultPane(snapshot: snapshot)
                        } second: {
                            sidePane(
                                title: text("远程版本（Theirs）", "Remote (Theirs)"),
                                accent: .purple,
                                content: displayedBlock != nil ? displayedBlock?.theirs : snapshot.theirs,
                                hasBase: false,
                                isLeft: false
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(alignment: .leading, spacing: 16) {
                        Text(snapshot.reason).font(.system(size: 12)).foregroundStyle(.secondary)
                        HStack {
                            Button(text("采用本地版本并解决", "Accept Local (Yours) and resolve")) { model.resolveConflict(change, using: .ours) }
                            Button(text("采用远程版本并解决", "Accept Remote (Theirs) and resolve")) { model.resolveConflict(change, using: .theirs) }
                        }.disabled(model.isGitBusy)
                    }.padding(20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .background(WorkbenchChrome.editor)
        .task { await document.load() }
        .task(id: document.result) {
            let source = document.result
            do { try await Task.sleep(nanoseconds: 120_000_000) } catch { return }
            let parsed = await Task.detached(priority: .userInitiated) { (GitConflictBlocks.parse(source), GitConflictBlocks.containsMarkers(source)) }.value
            guard !Task.isCancelled, source == document.result else { return }
            parsedResult = source; blocks = parsed.0; parsedHasMarkers = parsed.1
            blockIndex = min(blockIndex, max(0, parsed.0.count - 1))
            if lastChoice?.after != source { lastChoice = nil }
        }
    }

    private func choose(_ choice: GitConflictChoice) {
        guard !model.isGitBusy, let block = currentBlock,
              let updated = GitConflictBlocks.replacing(block, choice: choice, in: document.result, expected: parsedResult) else { return }
        lastChoice = (document.result, updated)
        document.result = updated
        showBase = false
    }

    private func requestAIConflictSuggestion() {
        guard !model.isGitBusy, let block = currentBlock else { return }
        guard model.aiConfig.isConfigured else {
            model.showSettings = true
            model.errorMessage = text("请先在设置中配置 AI 模型。", "Configure an AI model in Settings first.")
            return
        }
        aiSuggestionTask?.cancel()
        aiSuggesting = true
        aiSuggestError = nil
        aiSuggestion = nil
        aiAutoAppliedNotice = false
        aiCopiedConflict = false
        aiSuggestionBlockIndex = blockIndex
        aiSuggestionSourceSnapshot = document.result
        showAISuggestionPopover = true
        let cfg = model.aiConfig
        let file = document.file
        let capturedBlockIndex = blockIndex
        let capturedSnapshot = document.result
        aiSuggestionTask = Task {
            do {
                let suggestion = try await AIClientService.suggestConflictMerge(
                    file: file,
                    base: block.base,
                    ours: block.ours,
                    theirs: block.theirs,
                    config: cfg,
                    language: model.language
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard aiSuggestionBlockIndex == capturedBlockIndex, aiSuggestionSourceSnapshot == capturedSnapshot else { return }
                    aiSuggesting = false
                    aiSuggestion = suggestion
                    // In Smart Assist mode, auto-apply ONLY high-confidence mechanical merges
                    // into the in-memory center result buffer (undoable, never auto-saved/staged).
                    if cfg.conflictMergePolicy == .smartAssist,
                       suggestion.canAutoApply,
                       !model.isGitBusy,
                       let activeBlock = currentBlock,
                       parsedResult == document.result {
                        var updated = document.result
                        let replacement = suggestion.mergedCode.hasSuffix("\n") ? suggestion.mergedCode : (suggestion.mergedCode + "\n")
                        updated.replaceSubrange(activeBlock.range, with: replacement)
                        lastChoice = (document.result, updated)
                        document.result = updated
                        aiAutoAppliedNotice = true
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    aiSuggesting = false
                    aiSuggestError = error.localizedDescription
                }
            }
        }
    }

    private var aiConflictSuggestionPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(text("AI 冲突分析（强推理）", "AI Conflict Analysis"), systemImage: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(text("关闭", "Close")) { showAISuggestionPopover = false }
                    .buttonStyle(.borderless).font(.system(size: 11))
            }
            if aiSuggesting {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(text("正在分析本地与远程改动意图及是否存在业务分歧…", "Analyzing both sides & checking for business conflicts…")).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, minHeight: 80)
            } else if let aiSuggestError {
                Text(aiSuggestError).font(.caption).foregroundStyle(.orange)
            } else if let s = aiSuggestion {
                HStack(spacing: 6) {
                    if aiAutoAppliedNotice {
                        Label(text("已自动合并机械冲突（未保存，可随时撤销）", "Auto-merged mechanical conflict (unsaved & undoable)"), systemImage: "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                    } else if s.needsHumanDecision {
                        Label(text("涉及业务分歧或把握不足 · 请人工拍板", "Business conflict / uncertain · Human decision required"), systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.orange)
                    } else {
                        Label(text("高把握非业务冲突 · 可安全采纳", "High-confidence mechanical conflict"), systemImage: "checkmark.shield.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                    }
                }
                .padding(.horizontal, 8).padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((s.needsHumanDecision ? Color.orange : Color.green).opacity(0.10), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                if !s.oursIntent.isEmpty {
                    Text(text("本地意图：", "Local: ") + s.oursIntent).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if !s.theirsIntent.isEmpty {
                    Text(text("远程意图：", "Remote: ") + s.theirsIntent).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if !s.reason.isEmpty {
                    Text(text("判断依据：", "Reason: ") + s.reason).font(.system(size: 11)).foregroundStyle(.primary)
                }
                if !s.mergedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView {
                        Text(s.mergedCode)
                            .font(.system(size: 11.5, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .frame(maxHeight: 160)
                    .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
                }

                Divider()

                if aiAutoAppliedNotice {
                    HStack {
                        if let lastChoice, lastChoice.after == document.result {
                            Button(text("撤销本次自动合并", "Undo Auto-Merge")) {
                                document.result = lastChoice.before
                                self.lastChoice = nil
                                aiAutoAppliedNotice = false
                            }
                            .controlSize(.small)
                        }
                        Spacer()
                        Button(text("好的", "Done")) { showAISuggestionPopover = false }
                            .buttonStyle(.borderedProminent).controlSize(.small)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Button(text("采用本地", "Use Local")) {
                                choose(.ours)
                                showAISuggestionPopover = false
                            }.controlSize(.small).disabled(model.isGitBusy || currentBlock == nil)

                            Button(text("采用远程", "Use Remote")) {
                                choose(.theirs)
                                showAISuggestionPopover = false
                            }.controlSize(.small).disabled(model.isGitBusy || currentBlock == nil)

                            Menu(text("保留两侧", "Keep Both")) {
                                Button(text("先本地，再远程", "Local then Remote")) { choose(.oursThenTheirs); showAISuggestionPopover = false }
                                Button(text("先远程，再本地", "Remote then Local")) { choose(.theirsThenOurs); showAISuggestionPopover = false }
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .disabled(model.isGitBusy || currentBlock == nil)

                            Spacer()

                            if let block = currentBlock {
                                Button(aiCopiedConflict ? text("已复制", "Copied") : text("复制给外部 AI", "Copy for External AI")) {
                                    let prompt = AIClientService.formatConflictForExternalAI(
                                        projectPath: document.projectPath,
                                        file: document.file,
                                        base: block.base,
                                        ours: block.ours,
                                        theirs: block.theirs,
                                        suggestion: s,
                                        language: model.language
                                    )
                                    let pb = NSPasteboard.general
                                    pb.clearContents()
                                    pb.setString(prompt, forType: .string)
                                    aiCopiedConflict = true
                                }
                                .controlSize(.small)
                            }
                        }

                        if !s.needsHumanDecision && s.canAutoApply {
                            HStack {
                                Spacer()
                                Button(text("采纳 AI 合并建议到中间结果", "Apply AI Merge to Center")) {
                                    guard !model.isGitBusy,
                                          let block = currentBlock,
                                          parsedResult == document.result,
                                          aiSuggestionBlockIndex == blockIndex,
                                          aiSuggestionSourceSnapshot == document.result else { return }
                                    var updated = document.result
                                    let replacement = s.mergedCode.hasSuffix("\n") ? s.mergedCode : (s.mergedCode + "\n")
                                    updated.replaceSubrange(block.range, with: replacement)
                                    lastChoice = (document.result, updated)
                                    document.result = updated
                                    showAISuggestionPopover = false
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(model.isGitBusy || currentBlock == nil || aiSuggestionBlockIndex != blockIndex || aiSuggestionSourceSnapshot != document.result)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 500)
    }

    private func applyFullVersion(_ content: String?) {
        guard !model.isGitBusy else { return }
        document.deleteResult = content == nil
        if let content {
            lastChoice = (document.result, content)
            document.result = content
        }
    }

    private func centerResultPane(snapshot: GitConflictSnapshot) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Text(text("合并结果（可编辑）", "Merge Result (Editable)"))
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if document.deleteResult {
                    Text(text("将删除此文件", "Will delete file"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                } else if resultHasMarkers {
                    Text(parsedResult != document.result
                         ? text("检查中…", "Checking…")
                         : text("仍有 \(max(1, blocks.count)) 处冲突", "\(max(1, blocks.count)) conflicts left"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.orange)
                } else {
                    Text(text("已就绪", "Ready"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(WorkbenchChrome.raised)

            Divider()

            if document.deleteResult {
                VStack(spacing: 10) {
                    Image(systemName: "trash").font(.title3).foregroundStyle(.secondary)
                    Text(text("已选择删除此文件", "File marked for deletion")).font(.caption).foregroundStyle(.secondary)
                    Button(text("恢复原始内容", "Restore original")) {
                        document.deleteResult = false
                        document.result = snapshot.working
                    }
                    .controlSize(.small)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                CodeEditorSurface(
                    file: document.file,
                    text: $document.result,
                    fontSize: max(11, model.editorFontSize - 1),
                    language: FileLanguageResolver.resolve(path: document.file),
                    search: "",
                    isEditable: !model.isGitBusy,
                    onTextChange: { _ in },
                    onSave: {
                        if !model.isGitBusy && (!document.deleteResult && !resultHasMarkers) {
                            model.saveConflictDocument()
                        }
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sidePane(title: String, accent: Color, content: String?, hasBase: Bool, isLeft: Bool) -> some View {
        let showingBase = isLeft && showBase && hasBase
        let acceptDisabled = model.isGitBusy || parsedResult != document.result || (displayedBlock != nil && showingBase) || (showBlocks && displayedBlock == nil)
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                if !isLeft {
                    Button {
                        if currentBlock != nil { choose(.theirs) }
                        else { applyFullVersion(content) }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left.2").font(.system(size: 9.5, weight: .semibold))
                            Text(displayedBlock != nil ? text("采纳", "Accept") : content == nil ? text("删除", "Delete") : text("全采纳", "All"))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accent.opacity(acceptDisabled ? 0.04 : 0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .foregroundStyle(acceptDisabled ? Color.secondary : accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(acceptDisabled)
                    .help(text("采纳远程版本到中间合并结果（<<）", "Accept Remote into Result (<<)"))
                }

                Circle()
                    .fill(showingBase ? Color.secondary : accent)
                    .frame(width: 6, height: 6)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)

                Spacer(minLength: 4)

                if isLeft, hasBase {
                    Button(showBase ? text("本地", "Local") : "Base") { showBase.toggle() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }

                if isLeft {
                    Button {
                        if currentBlock != nil { choose(.ours) }
                        else { applyFullVersion(content) }
                    } label: {
                        HStack(spacing: 3) {
                            Text(displayedBlock != nil ? text("采纳", "Accept") : content == nil ? text("删除", "Delete") : text("全采纳", "All"))
                            Image(systemName: "chevron.right.2").font(.system(size: 9.5, weight: .semibold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(accent.opacity(acceptDisabled ? 0.04 : 0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .foregroundStyle(acceptDisabled ? Color.secondary : accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(acceptDisabled)
                    .help(text("采纳本地版本到中间合并结果（>>）", "Accept Local into Result (>>)"))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(accent.opacity(0.05))

            Divider()

            if let content, !content.isEmpty {
                CodePreview(file: document.file, content: content, search: "", appLanguage: model.language)
            } else {
                Text(content == nil ? text("此版本中不存在该文件", "File absent in this version") : text("此冲突块为空", "This block is empty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(10)
            }
        }
        .frame(minWidth: 170, maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// IDEA-style "Conflicts" dialog: automatically opens when Pull / Merge / Rebase /
/// Cherry-pick / Revert / Stash encounters conflicts, allowing per-file
/// Accept Yours / Accept Theirs / Merge… or Continue / Abort once resolved.
struct GitConflictListSheet: View {
    @ObservedObject var model: WorkbenchModel
    @Environment(\.dismiss) private var dismiss
    @State private var continuing = false
    @State private var continueStatus: String?
    @State private var continueError: String?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var conflicts: [GitChange] { model.gitChanges.filter(\.isConflicted) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: conflicts.isEmpty ? "checkmark.circle.fill" : "arrow.triangle.merge")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(conflicts.isEmpty ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(text("文件冲突", "Conflicts"))
                        .font(.system(size: 15, weight: .semibold))
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let state = model.gitOperationState {
                    Text(state.title(model.language))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                }
            }

            if model.gitOperationState == .rebasing, !conflicts.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.orange)
                    Text(text("当前处于变基过程：本地（Ours）指目标分支，远程（Theirs）指正在重放的提交。", "Rebasing: Ours is the target branch; Theirs is the commit being replayed."))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }

            if conflicts.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.green)
                    Text(text("所有冲突文件均已解决", "All conflicted files have been resolved"))
                        .font(.system(size: 13, weight: .medium))
                    if let state = model.gitOperationState {
                        Text(text("点击下方「继续」即可完成\(state.title(model.language))。", "Click Continue below to finish the operation."))
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 160)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(conflicts) { change in
                            conflictRow(change)
                        }
                    }
                    .padding(6)
                }
                .frame(minHeight: 180, maxHeight: 320)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
                )
            }

            if let continueError {
                Text(continueError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(4)
                    .textSelection(.enabled)
            }

            Divider()

            HStack(spacing: 10) {
                if let state = model.gitOperationState {
                    Button(text("中止操作…", "Abort…")) {
                        model.pendingPushAfterConflict = nil
                        dismiss()
                        model.gitAdvanced(state.abortOperation)
                    }
                    .foregroundStyle(.red)
                    .disabled(model.isGitBusy || continuing)
                }
                if continuing {
                    ProgressView().controlSize(.small)
                    if let continueStatus {
                        Text(continueStatus).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if conflicts.isEmpty, let state = model.gitOperationState {
                    let hasPendingPush = model.pendingPushAfterConflict != nil
                    Button(hasPendingPush ? text("完成并继续推送", "Continue & Push") : text("完成并继续", "Continue")) {
                        continueAfterResolve(state: state)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isGitBusy || continuing)
                } else if conflicts.isEmpty, let pending = model.pendingPushAfterConflict {
                    Button(text("继续推送", "Continue Push")) {
                        retryPendingPush(pending)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.isGitBusy || continuing)
                } else {
                    Button(conflicts.isEmpty ? text("完成", "Done") : text("关闭", "Close")) {
                        if conflicts.isEmpty { model.pendingPushAfterConflict = nil }
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(continuing)
                }
            }
        }
        .padding(20)
        .frame(minWidth: 620, idealWidth: 680, maxWidth: .infinity, minHeight: 320, idealHeight: 420)
        .resizableSheet(minimumWidth: 600, minimumHeight: 300, language: model.language)
        .onChange(of: model.selectedProjectID) { _ in dismiss() }
    }

    private var subtitle: String {
        if conflicts.isEmpty {
            return text("已无待处理的冲突文件。", "No remaining conflicted files.")
        }
        return text("共 \(conflicts.count) 个文件存在冲突。可直接采用本地/远程版本，或点击「合并…」进入三栏合并器。", "\(conflicts.count) conflicted files. Accept Yours/Theirs directly, or click Merge… for 3-way merge.")
    }

    private func conflictRow(_ change: GitChange) -> some View {
        let url = URL(fileURLWithPath: change.path)
        let name = url.lastPathComponent
        let dir = url.deletingLastPathComponent().path
        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Text(conflictTypeLabel(change.state))
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.1), in: Capsule())
                }
                if dir != "." && !dir.isEmpty {
                    Text(dir)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                Button(text("采用本地", "Accept Yours")) {
                    model.resolveConflict(change, using: .ours)
                }
                .controlSize(.small)
                .disabled(model.isGitBusy)

                Button(text("采用远程", "Accept Theirs")) {
                    model.resolveConflict(change, using: .theirs)
                }
                .controlSize(.small)
                .disabled(model.isGitBusy)

                Button(text("合并…", "Merge…")) {
                    dismiss()
                    model.openDiff(change)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(model.isGitBusy)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .workbenchRowHover(selected: false)
    }

    private func continueAfterResolve(state: GitOperationState) {
        continuing = true
        continueError = nil
        continueStatus = text("正在继续\(state.title(model.language))…", "Continuing operation…")
        model.gitAdvanced(state.continueOperation) { result in
            if result.status != 0 {
                continuing = false
                continueStatus = nil
                // Multi-commit rebase may hit a conflict on the next commit; keep sheet open so user sees new conflicts!
                if !model.gitChanges.contains(where: \.isConflicted) {
                    continueError = result.output
                }
                return
            }
            if let pending = model.pendingPushAfterConflict, model.gitOperationState == nil {
                retryPendingPush(pending)
            } else {
                continuing = false
                continueStatus = nil
                if model.gitOperationState == nil {
                    dismiss()
                }
            }
        }
    }

    private func retryPendingPush(_ pending: GitPushRejectedContext) {
        continuing = true
        continueError = nil
        continueStatus = text("正在推送到 \(pending.remote)/\(pending.branch)…", "Pushing to \(pending.remote)/\(pending.branch)…")
        model.syncGit(
            .push,
            remote: pending.remote,
            branch: pending.branch,
            setUpstream: pending.setUpstream,
            strategy: .merge,
            autoStash: false,
            credentials: pending.credentials
        ) { pushResult in
            continuing = false
            continueStatus = nil
            if pushResult.status == 0 {
                model.pendingPushAfterConflict = nil
                dismiss()
            } else {
                continueError = pushResult.output
            }
        }
    }

    private func conflictTypeLabel(_ state: String) -> String {
        switch state {
        case "UU": return text("双方修改", "Both modified")
        case "AA": return text("双方新增", "Both added")
        case "DD": return text("双方删除", "Both deleted")
        case "DU": return text("本地删除", "Deleted by us")
        case "UD": return text("远程删除", "Deleted by them")
        case "AU": return text("本地新增", "Added by us")
        case "UA": return text("远程新增", "Added by them")
        default: return state
        }
    }
}
