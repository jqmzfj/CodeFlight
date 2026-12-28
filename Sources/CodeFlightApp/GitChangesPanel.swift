import SwiftUI
import AppKit

struct GitChangeSelection: Hashable {
    let path: String
    let staged: Bool
}

struct GitChangesPanel: View {
    @ObservedObject var model: WorkbenchModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var showStashSheet = false
    @State private var showAmendSheet = false
    @State private var isAmending = false
    @State private var selection: Set<GitChangeSelection> = []
    @State private var uncheckedTrackedPaths: Set<String> = []
    @State private var checkedUntrackedPaths: Set<String> = []
    @State private var search = ""
    @State private var showSearch = false
    @FocusState private var searchFocused: Bool
    @AppStorage("layout.gitChanges.stagedExpanded") private var stagedExpanded = true
    @AppStorage("layout.gitChanges.modifiedExpanded") private var modifiedExpanded = true
    @AppStorage("layout.gitChanges.untrackedExpanded") private var untrackedExpanded = true
    @AppStorage("layout.gitChanges.conflictsExpanded") private var conflictsExpanded = true
    @AppStorage("layout.gitChanges.groupByDirectory") private var groupByDirectory = false
    @AppStorage("layout.gitChanges.showUntracked") private var showUntracked = true
    @FocusState private var messageFocused: Bool

    enum CommitTab: String {
        case commit, shelf, stash
    }
    struct GitShelfItem: Identifiable, Equatable {
        let id: String
        let name: String
        let date: Date
        let path: String
    }

    @State private var activeTab: CommitTab = .commit
    @State private var selectedStashHash: String? = nil
    @State private var stashDiffText: String = ""
    @State private var loadingStashDiff = false
    @State private var showCreateStashPopover = false
    @State private var newStashMessage = ""

    @State private var shelfItems: [GitShelfItem] = []
    @State private var selectedShelfID: String? = nil
    @State private var shelfDiffText: String = ""
    @State private var loadingShelfDiff = false
    @State private var showCreateShelfPopover = false
    @State private var newShelfName = ""
    @State private var revertOnShelf = true

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var staged: [GitChange] { model.gitChanges.filter { $0.isStaged && matches($0) } }
    private var modified: [GitChange] { model.gitChanges.filter { $0.isUnstaged && !$0.isConflicted && $0.state != "??" && matches($0) } }
    private var untracked: [GitChange] { showUntracked ? model.gitChanges.filter { $0.state == "??" && matches($0) } : [] }
    private var unstaged: [GitChange] { model.gitChanges.filter { $0.isUnstaged && !$0.isConflicted && matches($0) } }
    private var conflicted: [GitChange] { model.gitChanges.filter { $0.isConflicted && matches($0) } }
    private var checkedChanges: [GitChange] { model.gitChanges.filter { isChecked($0) } }
    private var canCommit: Bool { !model.isGitBusy && !checkedChanges.isEmpty && !model.gitChanges.contains(where: \.isConflicted) && !model.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func matches(_ change: GitChange) -> Bool { search.isEmpty || change.displayPath.localizedCaseInsensitiveContains(search) }

    /// IDEA Changelist semantics: tracked changes are checked by default unless
    /// explicitly unchecked; unversioned files are unchecked by default unless checked.
    private func isChecked(_ change: GitChange) -> Bool {
        guard !change.isConflicted else { return false }
        if change.state == "??" {
            return change.isStaged || checkedUntrackedPaths.contains(change.path)
        }
        return !uncheckedTrackedPaths.contains(change.path)
    }

    private func setChecked(_ checked: Bool, for change: GitChange) {
        guard !change.isConflicted else { return }
        if change.state == "??" {
            if checked { checkedUntrackedPaths.insert(change.path) }
            else { checkedUntrackedPaths.remove(change.path) }
        } else {
            if checked { uncheckedTrackedPaths.remove(change.path) }
            else { uncheckedTrackedPaths.insert(change.path) }
        }
    }

    private func setChecked(_ checked: Bool, for items: [GitChange]) {
        for item in items { setChecked(checked, for: item) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topBar
            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
            if activeTab == .commit {
                actionToolbar
                Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 0.5)
                panelContent.padding(.horizontal, 10).padding(.vertical, 6)
            } else if activeTab == .shelf {
                shelfContent
            } else {
                stashContent
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .sheet(isPresented: $showStashSheet) { StashSheet(model: model) }
        .sheet(isPresented: $showAmendSheet) { GitAmendSheet(model: model) }
        .onReceive(NotificationCenter.default.publisher(for: WorkbenchLayout.didReset)) { _ in
            stagedExpanded = true
            modifiedExpanded = true
            untrackedExpanded = true
            conflictsExpanded = true
        }
        .onChange(of: selection) { values in
            model.selectedCommitChangePaths = Set(values.map(\.path))
            guard values.count == 1, let value = values.first else { return }
            if let change = model.gitChanges.first(where: { $0.path == value.path }) {
                model.openDiff(change, staged: value.staged)
            }
        }
        .onChange(of: model.selectedProjectID) { _ in
            selection = []
            model.selectedCommitChangePaths = []
            uncheckedTrackedPaths = []
            checkedUntrackedPaths = []
            search = ""
            loadShelves()
        }
        .onDisappear { model.selectedCommitChangePaths = [] }
        .onChange(of: activeTab) { tab in if tab == .shelf { loadShelves() } }
        .onChange(of: search) { _ in pruneSelection() }
        .onChange(of: stagedExpanded) { _ in pruneSelection() }
        .onChange(of: modifiedExpanded) { _ in pruneSelection() }
        .onChange(of: untrackedExpanded) { _ in pruneSelection() }
        .onChange(of: conflictsExpanded) { _ in pruneSelection() }
        .onChange(of: model.gitChanges.map { $0.path + "\0" + $0.state }) { _ in
            pruneSelection()
            let existing = Set(model.gitChanges.map(\.path))
            uncheckedTrackedPaths.formIntersection(existing)
            checkedUntrackedPaths.formIntersection(existing)
        }
        .onChange(of: model.selectedFile) { _ in syncSelection() }
        .onChange(of: model.diffIsStaged) { _ in syncSelection() }
        .onChange(of: model.historyCommit) { _ in syncSelection() }
        .onAppear { syncSelection(); loadShelves() }
    }

    private var topBar: some View {
        HStack(spacing: 4) {
            let commitCount = model.gitChanges.count
            WorkbenchToolTab(
                title: commitCount > 0 ? "\(text("提交", "Commit")) \(commitCount)" : text("提交", "Commit"),
                selected: activeTab == .commit
            ) { activeTab = .commit }

            let shelfCount = shelfItems.count
            WorkbenchToolTab(
                title: shelfCount > 0 ? "\(text("搁置", "Shelf")) \(shelfCount)" : text("搁置", "Shelf"),
                selected: activeTab == .shelf
            ) { activeTab = .shelf }
            .help(text("管理搁置更改 (Shelf)", "Manage shelved changes"))

            let stashCount = model.gitStashes.count
            WorkbenchToolTab(
                title: stashCount > 0 ? "\(text("储藏", "Stash")) \(stashCount)" : text("储藏", "Stash"),
                selected: activeTab == .stash
            ) { activeTab = .stash }
            .help(text("管理储藏 (Stash)", "Manage stashes"))

            Spacer()

            Menu {
                Button(text("修改最近一次提交…", "Amend last commit…")) { showAmendSheet = true }
                    .disabled(model.gitCommits.isEmpty || model.gitOperationState != nil || model.gitChanges.contains(where: \.isConflicted))
                Divider()
                Button(text("暂存全部", "Stage all")) { model.gitAction(.stageAll) }
                Button(text("取消全部暂存", "Unstage all")) { model.gitAction(.unstageAll) }
                Divider()
                Button(text("保存到 Stash…", "Stash changes…")) { showCreateStashPopover = true }
                Button(text("恢复最近 Stash (Pop)", "Pop latest stash")) { model.gitAction(.stashPop) }
            } label: {
                Image(systemName: "ellipsis")
                    .frame(width: 20, height: 20)
            }
            .menuStyle(.borderlessButton)
            .foregroundStyle(.secondary)
            .fixedSize()
            .disabled(model.isGitBusy || !model.isGitRepository)
        }
        .padding(.horizontal, 8)
        .frame(height: WorkbenchChrome.rowHeight)
        .background(WorkbenchChrome.raised)
    }

    private var actionToolbar: some View {
        HStack(spacing: 2) {
            Button {
                if let project = model.selectedProject { Task { await model.refreshProject(project) } }
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5))
            .help(text("刷新", "Refresh"))

            let selectedDiscardables = targets(.discard, selected: selection)
            let checkedDiscardables = checkedChanges.filter { $0.isUnstaged && !$0.isConflicted }
            let discardables = selectedDiscardables.isEmpty ? checkedDiscardables : selectedDiscardables
            Button {
                if !discardables.isEmpty { model.gitBatchFileAction(.discard, changes: discardables) }
            } label: {
                Image(systemName: "arrow.uturn.backward").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5))
            .disabled(discardables.isEmpty || model.isGitBusy)
            .help(text("回滚所选或已勾选的工作区修改 ⌘⌥Z", "Rollback selected or checked working changes ⌘⌥Z"))

            Button {
                if let first = selection.first, let change = model.gitChanges.first(where: { $0.path == first.path }) {
                    model.openDiff(change, staged: first.staged)
                }
            } label: {
                Image(systemName: "arrow.left.arrow.right").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5))
            .disabled(selection.isEmpty)
            .help(text("显示差异", "Show diff"))

            Button {
                syncSelection()
            } label: {
                Image(systemName: "scope").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5))
            .help(text("定位当前文件", "Select current file"))

            Button {
                groupByDirectory.toggle()
            } label: {
                Image(systemName: "folder").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5, tint: groupByDirectory ? Color.accentColor : nil))
            .help(text("按目录分组", "Group by directory"))

            Button {
                showSearch.toggle()
                if showSearch {
                    DispatchQueue.main.async { searchFocused = true }
                } else {
                    search = ""
                }
            } label: {
                Image(systemName: "magnifyingglass").font(.system(size: 11))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5, tint: (showSearch || !search.isEmpty) ? Color.accentColor : nil))
            .help(text("筛选更改文件", "Filter changed files"))

            Menu {
                Toggle(text("按目录分组", "Group by directory"), isOn: $groupByDirectory)
                Toggle(text("显示未跟踪文件", "Show unversioned files"), isOn: $showUntracked)
                Divider()
                Button(text("全部展开", "Expand all")) {
                    stagedExpanded = true
                    modifiedExpanded = true
                    untrackedExpanded = true
                    conflictsExpanded = true
                }
                Button(text("全部折叠", "Collapse all")) {
                    stagedExpanded = false
                    modifiedExpanded = false
                    untrackedExpanded = false
                    conflictsExpanded = false
                }
            } label: {
                Image(systemName: "eye")
                    .font(.system(size: 11))
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .foregroundStyle(.secondary)
            .fixedSize()
            .help(text("查看选项", "View options"))

            Spacer(minLength: 2)

            Button {
                stagedExpanded = true
                modifiedExpanded = true
                untrackedExpanded = true
                conflictsExpanded = true
            } label: {
                Image(systemName: "arrow.up.and.down").font(.system(size: 10.5))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 5))
            .help(text("全部展开", "Expand all"))

            Button {
                stagedExpanded = false
                modifiedExpanded = false
                untrackedExpanded = false
                conflictsExpanded = false
            } label: {
                Image(systemName: "arrow.down.and.line.horizontal.and.arrow.up").font(.system(size: 10.5))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 5))
            .help(text("全部折叠", "Collapse all"))
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(WorkbenchChrome.panel)
    }

    private var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = model.gitStatusError {
                Label(text("无法读取 Git 状态", "Cannot read Git status"), systemImage: "exclamationmark.triangle").font(.system(size: 12, weight: .medium)).foregroundStyle(.orange)
                Text(error).font(.system(size: 11)).foregroundStyle(.secondary).textSelection(.enabled).padding(.top, 6)
                Spacer()
            } else if model.isGitRepository {
                if model.gitOperationState != nil || model.gitChanges.contains(where: \.isConflicted) {
                    operationBanner.padding(.bottom, 6)
                }

                WorkbenchSplit("changes.commit", axis: .horizontal, initial: 175,
                               minimum: 140, otherMinimum: 80, resizesSecond: true) {
                    VStack(spacing: 0) {
                        if showSearch && !model.gitChanges.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(.secondary)
                                TextField(text("筛选更改文件…", "Filter changed files…"), text: $search)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11))
                                    .focused($searchFocused)
                                    .onExitCommand { search = ""; showSearch = false }
                                if !search.isEmpty {
                                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 10.5)) }
                                        .buttonStyle(.plain).foregroundStyle(.secondary)
                                }
                            }
                            .padding(.horizontal, 7)
                            .frame(height: 22)
                            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(searchFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.75)
                            )
                            .padding(.bottom, 5)
                        }
                        if model.gitChanges.isEmpty {
                            VStack(spacing: 6) {
                                Image(systemName: "checkmark.circle").font(.system(size: 22)).foregroundStyle(.green)
                                Text(text("没有未提交的更改", "No uncommitted changes")).font(.system(size: 11)).foregroundStyle(.secondary)
                            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            changesList
                        }
                        if selection.count > 1 { batchToolbar }
                    }
                } second: {
                    commitArea.padding(.top, 6)
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(text("当前目录尚未使用 Git", "This directory is not a Git repository")).font(.caption).foregroundStyle(.secondary)
                    Button(text("初始化 Git 仓库", "Initialize Git repository")) { model.initializeGit() }.buttonStyle(.borderedProminent).controlSize(.small)
                }.padding(.vertical, 12)
                Spacer()
            }
        }.frame(maxHeight: .infinity, alignment: .top)
    }

    private var operationBanner: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label(model.gitOperationState?.title(model.language) ?? text("存在待解决的冲突", "Unresolved conflicts"), systemImage: "arrow.triangle.merge")
                .font(.system(size: 11, weight: .medium))
            let conflicts = model.gitChanges.filter(\.isConflicted)
            HStack(spacing: 10) {
                if !conflicts.isEmpty {
                    Button(text("解决 \(conflicts.count) 个冲突…", "Resolve \(conflicts.count) conflicts…")) {
                        model.showConflictListSheet = true
                    }
                } else if let state = model.gitOperationState {
                    Button(text("继续", "Continue")) { model.gitAdvanced(state.continueOperation) }
                }
                Spacer(minLength: 0)
                if let state = model.gitOperationState {
                    if let operation = state.skipOperation {
                        Button(text("跳过…", "Skip…")) { model.gitAdvanced(operation) }
                            .help(text("放弃当前提交并继续后续提交", "Discard the current commit and continue the sequence"))
                    }
                    Button(text("中止…", "Abort…")) { model.gitAdvanced(state.abortOperation) }
                }
            }.font(.system(size: 11)).buttonStyle(.borderless).disabled(model.isGitBusy)
        }.padding(9).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
    }

    private var changesList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !conflicted.isEmpty {
                    groupHeaderView(
                        title: "\(text("冲突", "Conflicts"))  \(conflicted.count) \(text("个文件", "files"))",
                        count: conflicted.count,
                        expanded: $conflictsExpanded,
                        items: conflicted,
                        staged: false
                    )
                    if conflictsExpanded {
                        ForEach(conflicted) { change in
                            let key = GitChangeSelection(path: change.path, staged: false)
                            selectableChangeRow(change: change, key: key, staged: false, checked: false, showDirectory: true, leading: 14) { }
                        }
                    }
                }

                let modifiedFiles = model.gitChanges.filter { !$0.isConflicted && $0.state != "??" && matches($0) }
                if !modifiedFiles.isEmpty {
                    groupHeaderView(
                        title: "\(text("更改", "Changes"))  \(modifiedFiles.count) \(text("个文件", "files"))",
                        count: modifiedFiles.count,
                        expanded: $modifiedExpanded,
                        items: modifiedFiles,
                        staged: false
                    )
                    if modifiedExpanded {
                        changeRows(modifiedFiles, forceUnstaged: false)
                    }
                }

                if !untracked.isEmpty {
                    groupHeaderView(
                        title: "\(text("未进行版本管理的文件", "Unversioned Files"))  \(untracked.count) \(text("个文件", "files"))",
                        count: untracked.count,
                        expanded: $untrackedExpanded,
                        items: untracked,
                        staged: false
                    )
                    if untrackedExpanded {
                        changeRows(untracked, forceUnstaged: false)
                    }
                }

                if modifiedFiles.isEmpty && untracked.isEmpty && conflicted.isEmpty {
                    Text(text("没有匹配的文件", "No matching files"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .background {
            Button(action: toggleSelected) { EmptyView() }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
        }
    }

    private func selectableChangeRow(
        change: GitChange,
        key: GitChangeSelection,
        staged: Bool,
        checked: Bool,
        showDirectory: Bool,
        leading: CGFloat,
        onToggleChecked: @escaping () -> Void
    ) -> some View {
        let isSelected = selection.contains(key)
        let selectionFill = colorScheme == .dark
            ? Color(red: 0.165, green: 0.231, blue: 0.322)
            : Color(red: 0.851, green: 0.906, blue: 0.980)
        return GitChangeRowView(
            change: change,
            staged: staged,
            checked: checked,
            showDirectory: showDirectory,
            model: model,
            onToggleChecked: onToggleChecked,
            onOpenWorkingFile: { openWorkingFile(change) },
            onPerformAction: { perform($0, clicked: change, staged: staged) },
            actionTitle: { actionTitle($0, clicked: change, staged: staged) }
        )
        .padding(.leading, leading)
        .padding(.trailing, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? selectionFill : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture {
            if NSEvent.modifierFlags.contains(.command) {
                if selection.contains(key) { selection.remove(key) } else { selection.insert(key) }
            } else {
                selection = [key]
            }
        }
    }

    @ViewBuilder
    private func changeRows(_ items: [GitChange], forceUnstaged: Bool) -> some View {
        if groupByDirectory {
            let grouped = Dictionary(grouping: items) { change -> String in
                change.path.contains("/") ? (change.path as NSString).deletingLastPathComponent : "."
            }
            let sortedDirs = grouped.keys.sorted()
            ForEach(sortedDirs, id: \.self) { dir in
                let dirItems = grouped[dir] ?? []
                if dir != "." {
                    HStack(spacing: 5) {
                        Image(systemName: "folder")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                        Text(dir)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(dirItems.count)")
                            .font(.system(size: 9.5))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 14)
                    .frame(height: 18)
                }
                ForEach(dirItems) { change in
                    let isStaged = forceUnstaged ? false : change.isStaged
                    let key = GitChangeSelection(path: change.path, staged: isStaged)
                    selectableChangeRow(
                        change: change,
                        key: key,
                        staged: isStaged,
                        checked: isChecked(change),
                        showDirectory: false,
                        leading: dir == "." ? 14 : 24,
                        onToggleChecked: { setChecked(!isChecked(change), for: change) }
                    )
                }
            }
        } else {
            ForEach(items) { change in
                let isStaged = forceUnstaged ? false : change.isStaged
                let key = GitChangeSelection(path: change.path, staged: isStaged)
                selectableChangeRow(
                    change: change,
                    key: key,
                    staged: isStaged,
                    checked: isChecked(change),
                    showDirectory: true,
                    leading: 14,
                    onToggleChecked: { setChecked(!isChecked(change), for: change) }
                )
            }
        }
    }

    private func toggleSelected() {
        guard !selection.isEmpty else { return }
        let selectedPaths = Set(selection.map(\.path))
        let targets = model.gitChanges.filter { selectedPaths.contains($0.path) && !$0.isConflicted }
        guard !targets.isEmpty else { return }
        let allChecked = targets.allSatisfy { isChecked($0) }
        setChecked(!allChecked, for: targets)
    }

    private func groupHeaderView(title: String, count: Int, expanded: Binding<Bool>, items: [GitChange], staged: Bool) -> some View {
        let checkable = items.filter { !$0.isConflicted }
        let allChecked = !checkable.isEmpty && checkable.allSatisfy { isChecked($0) }
        let anyChecked = checkable.contains { isChecked($0) }

        return HStack(spacing: 5) {
            Button {
                expanded.wrappedValue.toggle()
            } label: {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 14, height: 18)
            }
            .buttonStyle(.plain)

            Button {
                setChecked(!allChecked, for: checkable)
            } label: {
                Image(systemName: allChecked ? "checkmark.square.fill" : (anyChecked ? "minus.square.fill" : "square"))
                    .font(.system(size: 11))
                    .foregroundStyle(allChecked || anyChecked
                                     ? (colorScheme == .dark ? Color(red: 0.231, green: 0.510, blue: 0.965) : Color(red: 0.118, green: 0.431, blue: 0.922))
                                     : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(model.isGitBusy || checkable.isEmpty)

            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.88))

            Spacer(minLength: 2)

            GitChangesIconButton(
                symbol: allChecked ? "minus" : "plus",
                label: allChecked ? text("取消勾选此组", "Uncheck this group") : text("勾选此组", "Check this group"),
                enabled: !model.isGitBusy && !checkable.isEmpty
            ) {
                setChecked(!allChecked, for: checkable)
            }
            .frame(width: 18, height: 18)
        }
        .frame(height: 22)
        .padding(.horizontal, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.14)) {
                expanded.wrappedValue.toggle()
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var commitArea: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    isAmending.toggle()
                    if isAmending && model.commitMessage.isEmpty, let last = model.gitCommits.first {
                        model.commitMessage = last.subject
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: isAmending ? "checkmark.square.fill" : "square")
                            .font(.system(size: 11))
                            .foregroundStyle(isAmending ? Color.accentColor : Color.secondary)
                        Text(text("修正(M)", "Amend(M)"))
                            .font(.system(size: 11))
                            .foregroundStyle(isAmending ? Color.primary : Color.secondary)
                    }
                }
                .buttonStyle(.plain)
                .disabled(model.gitCommits.isEmpty || model.gitOperationState != nil || model.gitChanges.contains(where: \.isConflicted))

                Menu {
                    Text(text("历史提交说明", "Recent commit messages"))
                    Divider()
                    let recentCommits = Array(model.gitCommits.prefix(15))
                    if recentCommits.isEmpty {
                        Text(text("无历史记录", "No recent commit messages")).foregroundStyle(.secondary)
                    } else {
                        ForEach(recentCommits) { commit in
                            Button {
                                model.commitMessage = commit.subject
                            } label: {
                                Text(commit.subject)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "clock")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(text("选择历史提交说明…", "Recent commit messages…"))

                Spacer(minLength: 4)

                Button {
                    model.generateAICommitMessage(for: checkedChanges.map(\.path))
                } label: {
                    if model.isGeneratingCommitMessage {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "sparkles").font(.system(size: 11))
                    }
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 4))
                .disabled(model.isGeneratingCommitMessage || checkedChanges.isEmpty)
                .help(text("AI 根据勾选改动生成提交说明", "Generate Commit Message with AI"))

                Button {
                    model.startAICodeReview(for: checkedChanges.map(\.path))
                } label: {
                    Image(systemName: "checkmark.shield").font(.system(size: 11))
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 4))
                .disabled(checkedChanges.isEmpty)
                .help(text("提交前 AI 代码快审", "Pre-Commit AI Code Review"))

                let selectedCount = checkedChanges.count
                Text("\(selectedCount)/\(model.gitChanges.count)")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(selectedCount > 0 ? Color.accentColor : Color.secondary)
                    .lineLimit(1)
                    .help(text("已勾选 \(selectedCount) / 共 \(model.gitChanges.count) 个文件", "\(selectedCount) of \(model.gitChanges.count) files selected"))
            }

            ZStack(alignment: .topLeading) {
                TextEditor(text: $model.commitMessage)
                    .font(.system(size: 12))
                    .focused($messageFocused)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.hidden)
                    .padding(6)
                if model.commitMessage.isEmpty {
                    Text(text("输入本次修改的说明…", "Describe your changes…"))
                        .font(.system(size: 11)).foregroundStyle(.tertiary).padding(.horizontal, 11).padding(.top, 10).allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).stroke(messageFocused ? Color.accentColor.opacity(0.6) : Color.primary.opacity(0.11), lineWidth: 0.75))

            if model.gitChanges.contains(where: \.isConflicted) {
                Text(text("请先解决冲突，再提交。", "Resolve conflicts before committing.")).font(.system(size: 10)).foregroundStyle(.orange)
            }

            HStack(spacing: 6) {
                let paths = checkedChanges.map(\.path)
                let canAmendInline = isAmending && !model.isGitBusy && !model.gitCommits.isEmpty && model.gitOperationState == nil && !model.gitChanges.contains(where: \.isConflicted) && !model.commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let commitEnabled = isAmending ? canAmendInline : canCommit
                Button {
                    if isAmending {
                        model.amendInline(checkedPaths: paths, pushAfter: false) { succeeded in
                            if succeeded {
                                isAmending = false
                                checkedUntrackedPaths.subtract(paths)
                            }
                        }
                    } else {
                        model.commitCheckedPaths(paths, pushAfter: false) { succeeded in
                            if succeeded { checkedUntrackedPaths.subtract(paths) }
                        }
                    }
                } label: {
                    Text(isAmending ? text("修正提交", "Amend") : text("提交", "Commit"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(commitEnabled ? Color.white : Color.secondary)
                        .padding(.horizontal, 12)
                        .frame(height: 25)
                        .background(
                            commitEnabled ? Color.accentColor : Color.primary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!commitEnabled)
                .keyboardShortcut(.return, modifiers: .command)
                .help(text("提交已勾选更改 ⌘↩", "Commit checked changes ⌘↩"))

                Button {
                    if isAmending {
                        model.amendInline(checkedPaths: paths, pushAfter: true) { succeeded in
                            if succeeded {
                                isAmending = false
                                checkedUntrackedPaths.subtract(paths)
                            }
                        }
                    } else {
                        model.commitCheckedPaths(paths, pushAfter: true) { succeeded in
                            if succeeded { checkedUntrackedPaths.subtract(paths) }
                        }
                    }
                } label: {
                    Text(isAmending ? text("修正并推送…", "Amend & Push…") : text("提交并推送…", "Commit & Push…"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(commitEnabled ? Color.primary : Color.secondary.opacity(0.7))
                        .padding(.horizontal, 10)
                        .frame(height: 25)
                        .background(
                            Color.primary.opacity(commitEnabled ? 0.065 : 0.035),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(Color.primary.opacity(commitEnabled ? 0.14 : 0.07), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!commitEnabled)

                Spacer(minLength: 2)

                Menu {
                    Button(text("修改最近一次提交…", "Amend last commit…")) { showAmendSheet = true }
                    Divider()
                    Button(text("清空提交说明", "Clear commit message")) { model.commitMessage = "" }
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            .padding(.top, 2)
        }
    }

    private var visibleSelections: Set<GitChangeSelection> {
        var result: Set<GitChangeSelection> = []
        if conflictsExpanded { result.formUnion(conflicted.map { GitChangeSelection(path: $0.path, staged: false) }) }
        if modifiedExpanded {
            let tracked = model.gitChanges.filter { !$0.isConflicted && $0.state != "??" && matches($0) }
            result.formUnion(tracked.map { GitChangeSelection(path: $0.path, staged: $0.isStaged) })
        }
        if untrackedExpanded { result.formUnion(untracked.map { GitChangeSelection(path: $0.path, staged: $0.isStaged) }) }
        return result
    }
    private func pruneSelection() { selection.formIntersection(visibleSelections) }
    private func syncSelection() {
        guard let project = model.selectedProject, model.historyCommit == nil, !model.diffContent.isEmpty else { selection = []; return }
        let prefix = project.path + "/"
        guard model.selectedFile.hasPrefix(prefix) else { return }
        let entry = GitChangeSelection(path: String(model.selectedFile.dropFirst(prefix.count)), staged: model.diffIsStaged)
        guard visibleSelections.contains(entry) else { return }
        if !selection.contains(entry) { selection = [entry] }
    }
    private func targets(_ action: GitFileAction, selected: Set<GitChangeSelection>) -> [GitChange] {
        let paths = Set(selected.filter { action == .unstage ? $0.staged : !$0.staged }.map(\.path))
        return model.gitChanges.filter { paths.contains($0.path) && !$0.isConflicted && (action == .unstage ? $0.isStaged : $0.isUnstaged) }
    }
    private func targets(_ action: GitFileAction, clicked: GitChange, staged: Bool) -> [GitChange] {
        let entry = GitChangeSelection(path: clicked.path, staged: staged)
        return targets(action, selected: selection.contains(entry) ? selection : [entry])
    }
    private func actionTitle(_ action: GitFileAction, clicked: GitChange, staged: Bool) -> String {
        let count = targets(action, clicked: clicked, staged: staged).count
        switch action {
        case .stage: return count > 1 ? text("暂存所选 \(count) 个文件", "Stage \(count) selected files") : text("暂存文件", "Stage file")
        case .unstage: return count > 1 ? text("取消所选 \(count) 个文件暂存", "Unstage \(count) selected files") : text("取消暂存", "Unstage file")
        case .discard: return count > 1 ? text("回滚所选 \(count) 个文件…", "Rollback \(count) selected files…") : text("回滚工作区修改…", "Rollback working changes…")
        }
    }
    private func perform(_ action: GitFileAction, clicked: GitChange, staged: Bool) {
        model.gitBatchFileAction(action, changes: targets(action, clicked: clicked, staged: staged))
    }
    private var batchToolbar: some View {
        HStack(spacing: 7) {
            Text(text("已选 \(selection.count) 项", "\(selection.count) selected")).font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Menu(text("所选操作", "Selection actions")) {
                let toStage = targets(.stage, selected: selection)
                let toUnstage = targets(.unstage, selected: selection)
                Button(text("暂存 \(toStage.count) 个文件", "Stage \(toStage.count) files")) { model.gitBatchFileAction(.stage, changes: toStage) }.disabled(toStage.isEmpty)
                Button(text("取消 \(toUnstage.count) 个文件暂存", "Unstage \(toUnstage.count) files")) { model.gitBatchFileAction(.unstage, changes: toUnstage) }.disabled(toUnstage.isEmpty)
                Divider()
                Button(text("回滚 \(toStage.count) 个工作区文件…", "Rollback \(toStage.count) working files…"), role: .destructive) { model.gitBatchFileAction(.discard, changes: toStage) }.disabled(toStage.isEmpty)
            }.controlSize(.small).disabled(model.isGitBusy)
        }.padding(.vertical, 7)
    }
    private func openWorkingFile(_ change: GitChange) {
        guard let project = model.selectedProject else { return }
        model.openFilePath(URL(fileURLWithPath: project.path).appendingPathComponent(change.path).path)
    }

    private var shelfDirectory: URL? {
        guard let project = model.selectedProject else { return nil }
        let ideaShelf = URL(fileURLWithPath: project.path).appendingPathComponent(".idea/shelf")
        if FileManager.default.fileExists(atPath: ideaShelf.path) {
            return ideaShelf
        }
        return URL(fileURLWithPath: project.path).appendingPathComponent(".git/shelves")
    }

    private func loadShelves() {
        guard let dir = shelfDirectory else { shelfItems = []; return }
        let projectID = model.selectedProjectID
        Task {
            let items: [GitShelfItem] = await Task.detached(priority: .utility) {
                guard FileManager.default.fileExists(atPath: dir.path),
                      let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles) else {
                    return []
                }
                var loaded: [GitShelfItem] = []
                for file in files where file.pathExtension == "patch" || file.pathExtension == "diff" {
                    let attrs = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                    let date = attrs?.contentModificationDate ?? Date()
                    let rawName = file.deletingPathExtension().lastPathComponent
                    let displayName: String
                    if let underscoreIdx = rawName.firstIndex(of: "_") {
                        displayName = String(rawName[rawName.index(after: underscoreIdx)...]).replacingOccurrences(of: "_", with: " ")
                    } else {
                        displayName = rawName.replacingOccurrences(of: "_", with: " ")
                    }
                    loaded.append(GitShelfItem(id: file.lastPathComponent, name: displayName.isEmpty ? rawName : displayName, date: date, path: file.path))
                }
                loaded.sort { $0.date > $1.date }
                return loaded
            }.value
            guard model.selectedProjectID == projectID else { return }
            shelfItems = items
            if selectedShelfID == nil || !items.contains(where: { $0.id == selectedShelfID }) {
                selectedShelfID = items.first?.id
            }
            if let id = selectedShelfID, let item = items.first(where: { $0.id == id }) {
                loadShelfDiff(path: item.path)
            } else {
                shelfDiffText = ""
            }
        }
    }

    private func loadShelfDiff(path: String) {
        loadingShelfDiff = true
        let expectedPath = path
        Task {
            let text = await Task.detached(priority: .utility) {
                (try? String(contentsOfFile: expectedPath, encoding: .utf8)) ?? ""
            }.value
            guard let id = selectedShelfID,
                  shelfItems.first(where: { $0.id == id })?.path == expectedPath else {
                loadingShelfDiff = false
                return
            }
            shelfDiffText = text
            loadingShelfDiff = false
        }
    }

    private func createShelf(name: String, revert: Bool) {
        guard model.canLeaveUnsavedEdits() else { return }
        guard let project = model.selectedProject, let dir = shelfDirectory else { return }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            model.errorMessage = error.localizedDescription
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let safeName = trimmed.isEmpty ? "shelf" : trimmed.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "_")
        let filename = "\(Int(Date().timeIntervalSince1970))_\(safeName).patch"
        let dest = dir.appendingPathComponent(filename)
        Task {
            let diffResult = await CommandRunner.run(command: "git diff HEAD", cwd: project.path)
            guard diffResult.status == 0, !diffResult.output.isEmpty else {
                if diffResult.status != 0 {
                    model.errorMessage = diffResult.output.isEmpty ? text("生成搁置补丁失败。", "Failed to create shelf patch.") : diffResult.output
                }
                return
            }
            do {
                try Data(diffResult.output.utf8).write(to: dest, options: .atomic)
                let writtenSize = FilePreviewReader.fileSize(path: dest.path)
                guard writtenSize > 0 else {
                    model.errorMessage = text("搁置补丁写入为空，已取消还原工作区以保护代码。", "Shelf patch file was empty; skipped reverting working tree to protect your code.")
                    return
                }
            } catch {
                model.errorMessage = text("写入搁置文件失败，已取消还原工作区：\(error.localizedDescription)", "Failed to write shelf patch; working tree was NOT reverted: \(error.localizedDescription)")
                return
            }
            if revert {
                let checkoutRes = await CommandRunner.run(command: "git checkout -- .", cwd: project.path)
                if checkoutRes.status != 0 {
                    model.errorMessage = checkoutRes.output
                }
            }
            await model.refreshProject(project)
            loadShelves()
            selectedShelfID = filename
            loadShelfDiff(path: dest.path)
        }
    }

    private func unshelve(item: GitShelfItem) {
        guard model.canLeaveUnsavedEdits() else { return }
        guard let project = model.selectedProject else { return }
        Task {
            let res = await CommandRunner.run(command: "git apply --3way \(Shell.quote(item.path))", cwd: project.path)
            if res.status == 0 {
                try? FileManager.default.removeItem(atPath: item.path)
                await model.refreshProject(project)
                loadShelves()
                selectedShelfID = shelfItems.first?.id
            } else {
                model.errorMessage = res.output.isEmpty ? text("恢复搁置补丁失败，原补丁文件已保留。", "Failed to unshelve patch; original patch file was preserved.") : res.output
            }
        }
    }

    private func restoreShelf(item: GitShelfItem) {
        guard model.canLeaveUnsavedEdits() else { return }
        guard let project = model.selectedProject else { return }
        Task {
            let res = await CommandRunner.run(command: "git apply --3way \(Shell.quote(item.path))", cwd: project.path)
            if res.status != 0 {
                model.errorMessage = res.output.isEmpty ? text("应用搁置补丁失败。", "Failed to apply shelf patch.") : res.output
            }
            await model.refreshProject(project)
        }
    }

    private func dropShelf(item: GitShelfItem) {
        try? FileManager.default.removeItem(atPath: item.path)
        loadShelves()
        if selectedShelfID == item.id {
            selectedShelfID = shelfItems.first?.id
        }
    }

    private var shelfContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                // 1. 新建搁置 +
                Button {
                    newShelfName = ""
                    revertOnShelf = true
                    showCreateShelfPopover = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(model.gitChanges.isEmpty || model.isGitBusy)
                .help(text("搁置当前更改…", "Shelve changes…"))

                // 2. 取消搁置 ↳ (Unshelve: apply & delete from shelf)
                Button {
                    if let selected = shelfItems.first(where: { $0.id == selectedShelfID }) {
                        unshelve(item: selected)
                    }
                } label: {
                    Image(systemName: "arrow.turn.down.right")
                }
                .disabled(selectedShelfID == nil || model.isGitBusy)
                .help(text("取消搁置 (应用并从搁置中移除)", "Unshelve changes"))

                // 3. 恢复搁置 ⤓ (Restore: apply & keep in shelf)
                Button {
                    if let selected = shelfItems.first(where: { $0.id == selectedShelfID }) {
                        restoreShelf(item: selected)
                    }
                } label: {
                    Image(systemName: "arrow.down.to.line")
                }
                .disabled(selectedShelfID == nil || model.isGitBusy)
                .help(text("恢复搁置 (应用并保留在搁置中)", "Restore shelf (keep in shelf)"))

                // 4. 删除搁置 🗑 (Drop)
                Button {
                    if let selected = shelfItems.first(where: { $0.id == selectedShelfID }) {
                        dropShelf(item: selected)
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(selectedShelfID == nil || model.isGitBusy)
                .help(text("删除所选搁置", "Drop selected shelf"))

                Spacer()

                // 5. 刷新 ↻
                Button {
                    loadShelves()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .help(text("刷新搁置", "Refresh shelves"))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(WorkbenchChrome.bar)

            Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 0.5)

            if shelfItems.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "tray")
                        .font(.system(size: 28))
                        .foregroundStyle(.quaternary)
                    Text(text("暂无搁置记录", "No Shelved Changes"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    if !model.gitChanges.isEmpty {
                        Button(text("搁置当前更改…", "Shelve current changes…")) {
                            newShelfName = ""
                            revertOnShelf = true
                            showCreateShelfPopover = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedShelfID) {
                    ForEach(shelfItems) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: "tray.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.accentColor)
                                Text(item.name)
                                    .font(.system(size: 11, weight: .semibold))
                                Spacer()
                            }
                            Text(item.date.formatted(date: .numeric, time: .shortened))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 3)
                        .tag(item.id)
                        .contextMenu {
                            Button(text("取消搁置 (应用并移除)", "Unshelve Changes")) {
                                unshelve(item: item)
                            }
                            Button(text("恢复搁置 (应用并保留)", "Restore Shelf")) {
                                restoreShelf(item: item)
                            }
                            Divider()
                            Button(text("删除搁置", "Drop Shelf"), role: .destructive) {
                                dropShelf(item: item)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onChange(of: selectedShelfID) { id in
                    if let id = id, let item = shelfItems.first(where: { $0.id == id }) {
                        loadShelfDiff(path: item.path)
                    } else {
                        shelfDiffText = ""
                    }
                }

                if selectedShelfID != nil {
                    Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 1)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(text("搁置补丁预览", "Shelf patch preview"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if loadingShelfDiff {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 8).padding(.top, 4)

                        ScrollView {
                            Text(shelfDiffText.isEmpty ? text("无文本差异", "No text diff") : shelfDiffText)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .textSelection(.enabled)
                        }
                        .background(WorkbenchChrome.editor)
                    }
                    .frame(height: 160)
                }
            }
        }
        .popover(isPresented: $showCreateShelfPopover) {
            VStack(alignment: .leading, spacing: 10) {
                Text(text("搁置更改", "Shelve Changes"))
                    .font(.system(size: 12, weight: .semibold))

                TextField(text("搁置说明…", "Shelf description…"), text: $newShelfName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .frame(width: 240)

                Toggle(text("搁置后还原工作区更改", "Revert changes after shelving"), isOn: $revertOnShelf)
                    .font(.system(size: 11))

                HStack {
                    Button(text("取消", "Cancel")) {
                        showCreateShelfPopover = false
                    }
                    .controlSize(.small)

                    Spacer()

                    Button(text("搁置", "Shelve")) {
                        let name = newShelfName
                        let revert = revertOnShelf
                        showCreateShelfPopover = false
                        createShelf(name: name, revert: revert)
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(12)
        }
    }

    private var stashContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    showCreateStashPopover = true
                } label: {
                    Image(systemName: "plus")
                }
                .disabled(model.gitChanges.isEmpty || model.isGitBusy)
                .help(text("保存当前更改到 Stash…", "Save changes to Stash…"))

                Button {
                    model.gitAction(.stashPop)
                } label: {
                    Image(systemName: "arrow.down.to.line")
                }
                .disabled(model.gitStashes.isEmpty || model.isGitBusy)
                .help(text("恢复并弹出最近 Stash (Pop)", "Pop latest stash"))

                Button {
                    if let selected = model.gitStashes.first(where: { $0.hash == selectedStashHash }) {
                        model.stashAction(.apply, stash: selected)
                    }
                } label: {
                    Image(systemName: "arrow.uturn.down")
                }
                .disabled(selectedStashHash == nil || model.isGitBusy)
                .help(text("应用所选 Stash (Apply)", "Apply selected stash"))

                Button {
                    if let selected = model.gitStashes.first(where: { $0.hash == selectedStashHash }) {
                        model.stashAction(.drop, stash: selected)
                    }
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(selectedStashHash == nil || model.isGitBusy)
                .help(text("丢弃所选 Stash (Drop)", "Drop selected stash"))

                Spacer()

                Button {
                    if let project = model.selectedProject {
                        Task { await model.refreshProject(project) }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(model.isGitBusy)
                .help(text("刷新", "Refresh"))
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(WorkbenchChrome.bar)

            Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 0.5)

            if model.gitStashes.isEmpty {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "archivebox")
                        .font(.system(size: 28))
                        .foregroundStyle(.quaternary)
                    Text(text("暂无储藏记录", "No Stashes"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    if !model.gitChanges.isEmpty {
                        Button(text("保存当前更改到 Stash…", "Save current changes to Stash…")) {
                            showCreateStashPopover = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.bordered)
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selectedStashHash) {
                    ForEach(model.gitStashes) { stash in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Image(systemName: "archivebox")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Color.accentColor)
                                Text(stash.reference)
                                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                Spacer()
                            }
                            Text(stash.message)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 3)
                        .tag(stash.hash)
                        .contextMenu {
                            Button(text("应用此 Stash (Apply)", "Apply Stash")) {
                                model.stashAction(.apply, stash: stash)
                            }
                            Button(text("弹出此 Stash (Pop)", "Pop Stash")) {
                                model.gitAction(.stashPop)
                            }
                            Divider()
                            Button(text("丢弃此 Stash (Drop)", "Drop Stash"), role: .destructive) {
                                model.stashAction(.drop, stash: stash)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
                .onChange(of: selectedStashHash) { hash in
                    loadStashDiff(hash: hash)
                }
                .onAppear {
                    if selectedStashHash == nil { selectedStashHash = model.gitStashes.first?.hash }
                    loadStashDiff(hash: selectedStashHash)
                }

                if model.gitStashes.contains(where: { $0.hash == selectedStashHash }) {
                    Rectangle().fill(WorkbenchChrome.subtleDivider).frame(height: 1)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(text("修改预览", "Diff preview"))
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            if loadingStashDiff {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        .padding(.horizontal, 8).padding(.top, 4)

                        ScrollView {
                            Text(stashDiffText.isEmpty ? text("无文本差异", "No text diff") : stashDiffText)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .textSelection(.enabled)
                        }
                        .background(WorkbenchChrome.editor)
                    }
                    .frame(height: 160)
                }
            }
        }
        .popover(isPresented: $showCreateStashPopover) {
            VStack(alignment: .leading, spacing: 10) {
                Text(text("保存更改到 Stash", "Stash Changes"))
                    .font(.system(size: 12, weight: .semibold))
                TextField(text("说明信息（可选）", "Message (optional)"), text: $newStashMessage)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 240)
                HStack {
                    Button(text("取消", "Cancel")) {
                        showCreateStashPopover = false
                        newStashMessage = ""
                    }
                    Spacer()
                    Button(text("保存", "Stash")) {
                        let msg = newStashMessage
                        showCreateStashPopover = false
                        newStashMessage = ""
                        model.saveStash(message: msg, includeUntracked: true, keepIndex: false) { _ in
                            if let project = model.selectedProject {
                                Task { await model.refreshProject(project) }
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(12)
        }
    }

    private func loadStashDiff(hash: String?) {
        guard let hash, let stash = model.gitStashes.first(where: { $0.hash == hash }), let path = model.selectedProject?.path else {
            stashDiffText = ""
            return
        }
        loadingStashDiff = true
        Task {
            let diff = await GitService.stashDiff(stash, at: path)
            await MainActor.run {
                if selectedStashHash == hash {
                    stashDiffText = diff
                    loadingStashDiff = false
                }
            }
        }
    }
}

struct GitChangeRowView: View {
    let change: GitChange
    let staged: Bool
    let checked: Bool
    var showDirectory: Bool = true
    @ObservedObject var model: WorkbenchModel
    let onToggleChecked: () -> Void
    let onOpenWorkingFile: () -> Void
    let onPerformAction: (GitFileAction) -> Void
    let actionTitle: (GitFileAction) -> String

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovering = false

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var filename: String { URL(fileURLWithPath: change.path).lastPathComponent }
    private var dir: String { change.path.contains("/") ? (change.path as NSString).deletingLastPathComponent : "" }
    private var isDeleted: Bool { change.state.contains("D") }

    private var softCheckboxTint: Color {
        colorScheme == .dark
            ? Color(red: 0.231, green: 0.510, blue: 0.965)
            : Color(red: 0.118, green: 0.431, blue: 0.922)
    }

    private var textColor: Color {
        let dark = colorScheme == .dark
        if change.isConflicted {
            return dark ? Color(red: 0.88, green: 0.42, blue: 0.46) : Color(red: 0.79, green: 0.23, blue: 0.23)
        }
        if change.state == "??" {
            return dark ? Color(red: 0.82, green: 0.60, blue: 0.40) : Color(red: 0.71, green: 0.36, blue: 0.10)
        }
        if change.state.hasPrefix("A") {
            return dark ? Color(red: 0.45, green: 0.79, blue: 0.57) : Color(red: 0.17, green: 0.48, blue: 0.29)
        }
        if isDeleted { return Color.secondary }
        if change.state.contains("M") || staged {
            return dark ? Color(red: 0.392, green: 0.710, blue: 0.965) : Color(red: 0.043, green: 0.369, blue: 0.780)
        }
        return Color(nsColor: .labelColor)
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onToggleChecked) {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                    .foregroundStyle(checked ? softCheckboxTint : Color.secondary.opacity(0.72))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .disabled(model.isGitBusy || change.isConflicted)
            .help(text(checked ? "取消勾选（本次不提交）" : "勾选以加入本次提交", checked ? "Uncheck (exclude from commit)" : "Check to include in commit"))

            GitFileIconView(path: change.path)

            Text(filename)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(textColor)
                .strikethrough(isDeleted)
                .lineLimit(1)

            if showDirectory && !dir.isEmpty {
                Text(dir)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.secondary.opacity(0.62))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if change.isConflicted {
                Text("!").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(.red)
            } else if isHovering && !model.isGitBusy {
                HStack(spacing: 3) {
                    if change.isUnstaged {
                        Button {
                            onPerformAction(.discard)
                        } label: {
                            Image(systemName: "arrow.uturn.backward")
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 16, height: 16)
                                .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                        .help(text("回滚工作区修改 ⌘⌥Z", "Rollback working changes ⌘⌥Z"))
                    }

                    Button {
                        onOpenWorkingFile()
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
                    }
                    .buttonStyle(.plain)
                    .help(text("跳转到源码", "Jump to source"))
                }
                .transition(.opacity)
            }
        }
        .frame(height: 21)
        .padding(.vertical, 0.5)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .help(change.displayPath)
        .contextMenu {
            Button(text("查看差异", "Show diff")) { model.openDiff(change, staged: staged) }
            Button(text("打开工作区文件", "Open working file")) { onOpenWorkingFile() }
            Divider()
            Button(actionTitle(staged ? .unstage : .stage)) { onPerformAction(staged ? .unstage : .stage) }.disabled(model.isGitBusy || change.isConflicted)
            if change.state == "??", URL(fileURLWithPath: change.path).lastPathComponent != ".gitignore" {
                Button(text("忽略此文件", "Ignore this file")) { model.ignoreUntrackedFile(change.path) }.disabled(model.isGitBusy)
            }
            if change.isConflicted {
                Button(text("保留当前分支版本", "Keep ours")) { model.resolveConflict(change, using: .ours) }
                Button(text("保留对方版本", "Keep theirs")) { model.resolveConflict(change, using: .theirs) }
            }
            if !staged && !change.isConflicted {
                Button(actionTitle(.discard), role: .destructive) { onPerformAction(.discard) }.disabled(model.isGitBusy)
            }
        }
    }
}

/// Crisp native SF Symbol semantic file icons matching the editor tab bar.
struct GitFileIconView: View {
    let path: String

    var body: some View {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        Image(systemName: symbolName(for: ext))
            .font(.system(size: 11))
            .foregroundStyle(symbolColor(for: ext))
            .frame(width: 14, height: 14)
    }

    private func symbolName(for ext: String) -> String {
        switch ext {
        case "swift": return "swift"
        case "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte", "php", "java", "kt", "kts", "go", "py", "rs": return "curlybraces"
        case "json", "jsonc", "yaml", "yml", "toml": return "curlybraces.square"
        case "html", "xhtml", "xml", "svg", "plist": return "chevron.left.forwardslash.chevron.right"
        case "css", "scss", "less": return "paintbrush"
        case "md", "markdown": return "doc.richtext"
        case "sql": return "cylinder.split.1x2"
        case "sh", "bash", "zsh": return "terminal"
        default: return "doc.text"
        }
    }

    private func symbolColor(for ext: String) -> Color {
        switch ext {
        case "swift": return .orange
        case "ts", "tsx": return .blue
        case "js", "mjs", "cjs", "jsx": return .yellow
        case "vue": return .green
        case "php", "java", "kt", "kts": return .indigo
        case "py", "go": return .teal
        case "json", "jsonc", "yaml", "yml", "toml": return .purple
        case "css", "scss", "less": return .cyan
        case "html", "xml", "svg": return .orange
        case "md", "markdown": return .blue.opacity(0.85)
        case "sql": return .purple
        default: return .secondary
        }
    }
}

struct GitDiffWorkspace: View {
    @ObservedObject var model: WorkbenchModel
    @AppStorage("splitGitDiff") private var split = true
    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var change: GitChange? {
        guard model.historyCommit == nil, let root = model.selectedProject?.path, model.selectedFile.hasPrefix(root + "/") else { return nil }
        return model.gitChanges.first { $0.path == String(model.selectedFile.dropFirst(root.count + 1)) }
    }
    private var entries: [GitChangeSelection] {
        model.gitChanges.filter(\.isStaged).map { GitChangeSelection(path: $0.path, staged: true) } + model.gitChanges.filter(\.isUnstaged).map { GitChangeSelection(path: $0.path, staged: false) }
    }
    private var index: Int? { guard let change else { return nil }; return entries.firstIndex(of: GitChangeSelection(path: change.path, staged: model.diffIsStaged)) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if let hash = model.historyCommit {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(.secondary)
                    Text(text("提交", "Commit") + " " + String(hash.prefix(8))).font(.system(size: 11, design: .monospaced))
                    Spacer()
                    if FileManager.default.fileExists(atPath: model.selectedFile) {
                        Button(text("打开工作区文件", "Open working file")) { model.openFilePath(model.selectedFile) }
                    }
                } else {
                    Button { move(-1) } label: { Image(systemName: "chevron.up").font(.system(size: 10)) }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .disabled(index == nil || index == 0).help(text("上一个文件", "Previous file"))
                    Button { move(1) } label: { Image(systemName: "chevron.down").font(.system(size: 10)) }
                        .buttonStyle(WorkbenchIconButtonStyle())
                        .disabled(index == nil || index == entries.count - 1).help(text("下一个文件", "Next file"))
                    if let index { Text("\(index + 1)/\(entries.count)").font(.system(size: 10)).monospacedDigit().foregroundStyle(.secondary) }
                    Divider().frame(height: 14)
                    if let change {
                        Picker("", selection: Binding(get: { model.diffIsStaged }, set: { model.openDiff(change, staged: $0) })) {
                            if change.isUnstaged { Text(text("工作区", "Working tree")).tag(false) }
                            if change.isStaged { Text(text("暂存区", "Staged")).tag(true) }
                        }.pickerStyle(.segmented).frame(maxWidth: 160).controlSize(.small)
                        Text(model.diffIsStaged ? "HEAD → Index" : change.state == "??" ? text("未跟踪文件", "Untracked file") : "Index → Working Tree").font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                        if !model.diffIsStaged && !change.isConflicted {
                            Button { model.gitBatchFileAction(.discard, changes: [change]) } label: { Image(systemName: "arrow.uturn.backward").font(.system(size: 10.5)) }
                                .buttonStyle(WorkbenchIconButtonStyle())
                                .disabled(model.isGitBusy)
                                .help(text("回滚此文件更改 ⌘⌥Z", "Rollback file changes ⌘⌥Z"))
                        }
                        Button { model.openFilePath(model.selectedFile) } label: { Image(systemName: "doc.text").font(.system(size: 10.5)) }
                            .buttonStyle(WorkbenchIconButtonStyle())
                            .help(text("跳转到源码", "Jump to source"))
                        Button(model.diffIsStaged ? text("取消暂存", "Unstage") : text("暂存", "Stage")) { model.gitFileAction(model.diffIsStaged ? .unstage : .stage, path: change.path) }
                            .disabled(model.isGitBusy || change.isConflicted).controlSize(.small)
                    } else { Spacer() }
                }
                Picker("", selection: $split) {
                    Image(systemName: "rectangle.split.2x1").accessibilityLabel(text("双栏差异", "Side by side diff")).tag(true)
                    Image(systemName: "list.bullet").accessibilityLabel(text("统一差异", "Unified diff")).tag(false)
                }.pickerStyle(.segmented).frame(width: 64).controlSize(.small).help(text("双栏／统一差异", "Side by side / unified diff"))
            }.font(.system(size: 11)).buttonStyle(.borderless).padding(.horizontal, 12).padding(.vertical, 7)
            Divider().opacity(0.4)
            GitStructuredDiff(content: model.diffContent, language: model.language, split: split, canApply: !model.isGitBusy && change.map { [" M", "M ", "MM"].contains($0.state) } == true, staged: model.diffIsStaged, oldLabel: model.historyCommit == nil ? (model.diffIsStaged ? "HEAD" : "Index") : text("父提交", "Parent"), newLabel: model.historyCommit.map { String($0.prefix(8)) } ?? (model.diffIsStaged ? "Index" : text("工作区", "Working tree")), codeLanguage: URL(fileURLWithPath: model.selectedFile).pathExtension.lowercased(), discard: { index, expected in
                if let change { model.discardDiffHunk(index, file: change.path, expectedDiff: expected) }
            }) { index, expected, staged in
                if let change { model.applyDiffHunk(index, file: change.path, expectedDiff: expected, staged: staged) }
            }
        }
    }
    private func move(_ offset: Int) {
        guard let index, entries.indices.contains(index + offset) else { return }
        let entry = entries[index + offset]
        if let target = model.gitChanges.first(where: { $0.path == entry.path }) { model.openDiff(target, staged: entry.staged) }
    }
}

/// Use native controls for group actions instead of disabled section-header content.
private struct GitChangesIconButton: NSViewRepresentable {
    let symbol: String
    let label: String
    var enabled = true
    let action: () -> Void
    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func invoke(_ sender: NSButton) { action() }
    }
    func makeCoordinator() -> Coordinator { Coordinator(action: action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.target = context.coordinator
        button.action = #selector(Coordinator.invoke(_:))
        return button
    }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = action
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.isEnabled = enabled
    }
}