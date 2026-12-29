import SwiftUI

/// Keeps the checked-out branch at the top of the local list without
/// re-sorting the remaining ones, so the list stays stable across refreshes.
enum GitBranchOrdering {
    static func currentFirst(_ branches: [String], current: String) -> [String] {
        guard !current.isEmpty, let index = branches.firstIndex(of: current), index > 0 else { return branches }
        var values = branches
        let branch = values.remove(at: index)
        values.insert(branch, at: 0)
        return values
    }
}

/// Explicit per-level indentation for the Git branch tree so nested remote
/// subfolders (e.g. `company/feat/...`) never align flush with top-level remotes.
enum GitBranchTreeMetrics {
    static let indentStep: CGFloat = 14
    static func leadingIndent(depth: Int) -> CGFloat {
        CGFloat(max(0, depth)) * indentStep
    }
}

/// Selecting a reference only changes the log scope. Repository mutations are
/// explicit context-menu actions using the existing checked model operations.
struct GitHistoryNavigator: View {
    @ObservedObject var model: WorkbenchModel
    @Binding var selection: String
    let compare: (String) -> Void
    let newBranch: () -> Void
    let manageTags: () -> Void
    var onCollapse: (() -> Void)? = nil
    var onNavigateToBranchHead: ((String) -> Void)? = nil

    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @AppStorage("layout.gitHistory.localExpanded") private var localExpanded = true
    @AppStorage("layout.gitHistory.remoteExpanded") private var remoteExpanded = true
    @AppStorage("layout.gitHistory.tagsExpanded") private var tagsExpanded = false
    @AppStorage("git.favoriteBranches") private var favoriteBranchesJSON: String = "[]"
    @State private var showOnlyFavorites = false
    @State private var groupByDirectory = true
    @State private var expandedFolders: Set<String> = ["origin"]
    @State private var branchToDelete: String? = nil

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private func filtered(_ names: [String]) -> [String] {
        names.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
    }

    private var favoriteBranches: Set<String> {
        (try? JSONDecoder().decode(Set<String>.self, from: Data(favoriteBranchesJSON.utf8))) ?? []
    }
    private func toggleFavorite(_ branch: String) {
        var set = favoriteBranches
        if set.contains(branch) { set.remove(branch) } else { set.insert(branch) }
        if let data = try? JSONEncoder().encode(set), let str = String(data: data, encoding: .utf8) {
            favoriteBranchesJSON = str
        }
    }

    private var selectedReference: String? {
        selection.isEmpty ? nil : selection
    }
    private var selectedBranchName: String? {
        for prefix in ["refs/heads/", "refs/remotes/"] {
            if selection.hasPrefix(prefix) { return String(selection.dropFirst(prefix.count)) }
        }
        return selection == "HEAD" ? model.gitBranch : nil
    }
    private var isSelectedFavorite: Bool {
        guard let name = selectedBranchName else { return false }
        return favoriteBranches.contains(name)
    }

    private func handleCheckoutSelected() {
        guard let name = selectedBranchName else { return }
        if selection.hasPrefix("refs/remotes/") {
            model.checkoutRemoteBranch(name)
        } else {
            model.checkoutBranch(name)
        }
    }

    private func handleSelectCurrentBranch() {
        localExpanded = true
        let currentRef = "refs/heads/" + model.gitBranch
        selection = currentRef
        onNavigateToBranchHead?(currentRef)
    }

    private func handleFilterLogBySelected() {
        if let ref = selectedReference {
            selection = ref
            onNavigateToBranchHead?(ref)
        }
        searchFocused = true
    }

    private func expandAll() {
        localExpanded = true
        remoteExpanded = true
        tagsExpanded = true
        expandedFolders = Set(allRemoteFolders)
    }

    private func collapseAll() {
        localExpanded = false
        remoteExpanded = false
        tagsExpanded = false
        expandedFolders.removeAll()
    }

    private var allRemoteFolders: [String] {
        var folders: Set<String> = []
        for branch in model.gitBranches {
            let parts = branch.split(separator: "/")
            if parts.count > 1 {
                folders.insert("local/\(parts[0])")
            }
        }
        for branch in model.gitRemoteBranches {
            let parts = branch.split(separator: "/")
            if parts.count > 1 {
                folders.insert(String(parts[0]))
                if parts.count > 2 {
                    folders.insert("\(parts[0])/\(parts[1])")
                }
            }
        }
        return Array(folders)
    }

    var body: some View {
        HStack(spacing: 0) {
            verticalRail
            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 0.5)

            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        TextField(text("分支或标签", "Branch or tag"), text: $search)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .focused($searchFocused)
                        if !search.isEmpty {
                            Button { search = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3.5)
                    .background(WorkbenchChrome.editor, in: Capsule())
                    .overlay(Capsule().stroke(WorkbenchChrome.subtleDivider, lineWidth: 0.5))
                }
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(WorkbenchChrome.panel)
                .onSubmit { selectFirstMatch() }
                .onExitCommand { search = "" }

                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.triangle.branch")
                                .font(.system(size: 11))
                                .foregroundStyle(selection == "HEAD" ? Color.accentColor : Color.secondary)
                                .frame(width: 14)
                            Text("HEAD(\(text("当前分支", "current branch")))")
                                .font(.system(size: 11, weight: selection == "HEAD" ? .medium : .regular))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .workbenchRowHover(selected: selection == "HEAD", cornerRadius: 6)
                        .onTapGesture { selection = "HEAD" }

                        treeSection(title: text("本地", "Local"), isExpanded: $localExpanded) {
                            localBranchesTree
                        }

                        treeSection(title: text("远程", "Remote"), isExpanded: $remoteExpanded) {
                            remoteBranchesTree
                        }

                        treeSection(title: text("标签", "Tags"), isExpanded: $tagsExpanded) {
                            tagsTree
                        }

                        if !search.isEmpty && filtered(model.gitBranches + model.gitRemoteBranches + model.gitTags).isEmpty {
                            Text(text("没有匹配的引用", "No matching references"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel(text("分支导航", "Branch navigator"))
                .font(.system(size: 11)).foregroundStyle(.primary).controlSize(.small)
            }
        }
        .frame(maxHeight: .infinity)
        .background(WorkbenchChrome.panel)
        .onReceive(NotificationCenter.default.publisher(for: WorkbenchLayout.didReset)) { _ in
            localExpanded = true
            remoteExpanded = true
            tagsExpanded = false
        }
        .onChange(of: search) { value in
            if !value.isEmpty { expandAll() }
        }
    }

    private var canDeleteSelected: Bool {
        guard let name = selectedBranchName, !selection.hasPrefix("refs/remotes/"), name != model.gitBranch else { return false }
        return !model.isGitBusy
    }

    private enum BranchRailItem: Int, CaseIterable, Identifiable {
        case collapse, fetch, pull, push, newBranch, checkout, delete, compare, filterLog, favorite, selectCurrent, viewOptions, groupByDirectory, expandAll, collapseAll
        var id: Int { rawValue }
    }

    private var verticalRail: some View {
        GeometryReader { geometry in
            let slotHeight: CGFloat = 24
            let usableHeight = max(0, geometry.size.height - 8)
            let allItems = BranchRailItem.allCases
            let totalCapacity = Int(usableHeight / slotHeight)
            let needsOverflow = totalCapacity < allItems.count
            let visibleCount = needsOverflow ? max(0, totalCapacity - 1) : allItems.count
            let visibleItems = Array(allItems.prefix(visibleCount))
            let overflowItems = Array(allItems.dropFirst(visibleCount))

            VStack(spacing: 2) {
                ForEach(visibleItems) { item in
                    railItemView(item)
                }
                Spacer(minLength: 0)
                if !overflowItems.isEmpty {
                    Menu {
                        ForEach(overflowItems) { item in
                            overflowMenuItem(item)
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(text("更多操作", "More actions"))
                    .accessibilityLabel(text("更多操作", "More actions"))
                }
            }
            .padding(.vertical, 4)
            .frame(width: 28, height: geometry.size.height, alignment: .top)
        }
        .frame(width: 28)
        .background(WorkbenchChrome.panel)
        .alert(isPresented: Binding(get: { branchToDelete != nil }, set: { if !$0 { branchToDelete = nil } })) {
            let target = branchToDelete ?? ""
            return Alert(
                title: Text(text("删除分支", "Delete Branch")),
                message: Text(text("确定要删除分支“\(target)”吗？此操作无法撤销。", "Are you sure you want to delete branch “\(target)”? This action cannot be undone.")),
                primaryButton: .destructive(Text(text("删除", "Delete"))) {
                    model.deleteBranch(target)
                    branchToDelete = nil
                },
                secondaryButton: .cancel(Text(text("取消", "Cancel"))) {
                    branchToDelete = nil
                }
            )
        }
    }

    @ViewBuilder
    private func railItemView(_ item: BranchRailItem) -> some View {
        switch item {
        case .collapse:
            railButton(icon: "chevron.left", helpText: text("收起分支面板", "Collapse branches panel")) {
                onCollapse?()
            }
        case .fetch:
            Button {
                model.gitAction(.fetch)
            } label: {
                GitFetchDashedIcon(color: (model.isGitBusy || !model.isGitRepository) ? .secondary.opacity(0.35) : .secondary)
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5))
            .disabled(model.isGitBusy || !model.isGitRepository)
            .help(text("提取远程更新 (Fetch)", "Fetch remote updates"))
        case .pull:
            railButton(
                icon: "arrow.down.left",
                iconColor: (model.gitTracking?.behind ?? 0) > 0 ? .orange : nil,
                helpText: (model.gitTracking?.behind ?? 0) > 0
                    ? text("更新 / 拉取 (Pull) ⌘T（远程有 \(model.gitTracking?.behind ?? 0) 个新提交）", "Update / Pull ⌘T (\(model.gitTracking?.behind ?? 0) incoming)")
                    : text("更新 / 拉取 (Pull) ⌘T", "Update / Pull ⌘T")
            ) {
                model.gitAction(.pull)
            }
            .disabled(model.isGitBusy || !model.isGitRepository)
        case .push:
            railButton(
                icon: "arrow.up.right",
                iconColor: (model.gitTracking?.ahead ?? 0) > 0 ? Color.accentColor : nil,
                helpText: (model.gitTracking?.ahead ?? 0) > 0
                    ? text("推送 (Push) ⌘⇧K（领先 \(model.gitTracking?.ahead ?? 0) 个提交）", "Push ⌘⇧K (\(model.gitTracking?.ahead ?? 0) ahead)")
                    : text("推送 (Push) ⌘⇧K", "Push ⌘⇧K")
            ) {
                model.gitAction(.push)
            }
            .disabled(model.isGitBusy || !model.isGitRepository)
        case .newBranch:
            railButton(icon: "plus", helpText: text("新建分支…", "New branch…")) {
                newBranch()
            }
            .disabled(model.isGitBusy)
        case .checkout:
            railButton(icon: "arrow.triangle.branch", helpText: text("检出选中分支", "Checkout selected branch")) {
                handleCheckoutSelected()
            }
            .disabled(model.isGitBusy || selectedBranchName == nil || selectedBranchName == model.gitBranch)
        case .delete:
            railButton(icon: "trash", helpText: text("删除选中分支…", "Delete selected branch…")) {
                if let name = selectedBranchName { branchToDelete = name }
            }
            .disabled(!canDeleteSelected)
        case .compare:
            railButton(icon: "arrow.left.arrow.right", helpText: text("与当前分支比较…", "Compare with current branch…")) {
                if let ref = selectedReference { compare(ref) }
            }
            .disabled(selectedReference == nil)
        case .filterLog:
            railButton(icon: "magnifyingglass", helpText: text("搜索 / 筛选分支", "Search / filter branches")) {
                handleFilterLogBySelected()
            }
        case .favorite:
            railButton(
                icon: isSelectedFavorite ? "star.fill" : "star",
                iconColor: isSelectedFavorite ? .yellow : nil,
                helpText: text("收藏 / 取消收藏分支", "Favorite / unfavorite branch")
            ) {
                if let name = selectedBranchName { toggleFavorite(name) }
                else { showOnlyFavorites.toggle() }
            }
        case .selectCurrent:
            railButton(icon: "scope", helpText: text("定位到当前分支", "Select currently checked out branch")) {
                handleSelectCurrentBranch()
            }
            .disabled(model.gitBranch.isEmpty)
        case .viewOptions:
            Menu {
                Toggle(text("按目录分组", "Group by directory"), isOn: $groupByDirectory)
                Toggle(text("仅显示收藏分支", "Show only favorites"), isOn: $showOnlyFavorites)
                Toggle(text("展开本地分支", "Expand local branches"), isOn: $localExpanded)
                Toggle(text("展开远程分支", "Expand remote branches"), isOn: $remoteExpanded)
                Toggle(text("展开标签", "Expand tags"), isOn: $tagsExpanded)
                Divider()
                Button(text("全部展开", "Expand all")) { expandAll() }
                Button(text("全部折叠", "Collapse all")) { collapseAll() }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(text("分支选项", "Branch view options"))
        case .groupByDirectory:
            railButton(
                icon: "folder",
                iconColor: groupByDirectory ? Color.accentColor : nil,
                helpText: groupByDirectory ? text("切换为扁平列表", "Switch to flat list") : text("按目录分组", "Group by directory")
            ) {
                groupByDirectory.toggle()
            }
        case .expandAll:
            railButton(icon: "arrow.up.and.down", helpText: text("全部展开", "Expand all")) {
                expandAll()
            }
        case .collapseAll:
            railButton(icon: "arrow.down.and.line.horizontal.and.arrow.up", helpText: text("全部折叠", "Collapse all")) {
                collapseAll()
            }
        }
    }

    @ViewBuilder
    private func overflowMenuItem(_ item: BranchRailItem) -> some View {
        switch item {
        case .collapse:
            Button { onCollapse?() } label: { Label(text("收起分支面板", "Collapse branches panel"), systemImage: "chevron.left") }
        case .fetch:
            Button { model.gitAction(.fetch) } label: { Label(text("提取远程更新 (Fetch)", "Fetch remote updates"), systemImage: "arrow.down.left.circle") }
                .disabled(model.isGitBusy || !model.isGitRepository)
        case .pull:
            Button { model.gitAction(.pull) } label: { Label(text("更新 / 拉取 (Pull) ⌘T", "Update / Pull ⌘T"), systemImage: "arrow.down.left") }
                .disabled(model.isGitBusy || !model.isGitRepository)
        case .push:
            Button { model.gitAction(.push) } label: { Label(text("推送 (Push) ⌘⇧K", "Push ⌘⇧K"), systemImage: "arrow.up.right") }
                .disabled(model.isGitBusy || !model.isGitRepository)
        case .newBranch:
            Button { newBranch() } label: { Label(text("新建分支…", "New branch…"), systemImage: "plus") }
                .disabled(model.isGitBusy)
        case .checkout:
            Button { handleCheckoutSelected() } label: { Label(text("检出选中分支", "Checkout selected branch"), systemImage: "arrow.triangle.branch") }
                .disabled(model.isGitBusy || selectedBranchName == nil || selectedBranchName == model.gitBranch)
        case .delete:
            Button(role: .destructive) {
                if let name = selectedBranchName { branchToDelete = name }
            } label: { Label(text("删除选中分支…", "Delete selected branch…"), systemImage: "trash") }
                .disabled(!canDeleteSelected)
        case .compare:
            Button { if let ref = selectedReference { compare(ref) } } label: { Label(text("与当前分支比较…", "Compare with current branch…"), systemImage: "arrow.left.arrow.right") }
                .disabled(selectedReference == nil)
        case .filterLog:
            Button { handleFilterLogBySelected() } label: { Label(text("搜索 / 筛选分支", "Search / filter branches"), systemImage: "magnifyingglass") }
        case .favorite:
            Button {
                if let name = selectedBranchName { toggleFavorite(name) }
                else { showOnlyFavorites.toggle() }
            } label: { Label(isSelectedFavorite ? text("取消收藏分支", "Unfavorite branch") : text("收藏分支", "Favorite branch"), systemImage: isSelectedFavorite ? "star.fill" : "star") }
        case .selectCurrent:
            Button { handleSelectCurrentBranch() } label: { Label(text("定位到当前分支", "Select current branch"), systemImage: "scope") }
                .disabled(model.gitBranch.isEmpty)
        case .viewOptions:
            Menu {
                Toggle(text("按目录分组", "Group by directory"), isOn: $groupByDirectory)
                Toggle(text("仅显示收藏分支", "Show only favorites"), isOn: $showOnlyFavorites)
                Toggle(text("展开本地分支", "Expand local branches"), isOn: $localExpanded)
                Toggle(text("展开远程分支", "Expand remote branches"), isOn: $remoteExpanded)
                Toggle(text("展开标签", "Expand tags"), isOn: $tagsExpanded)
            } label: {
                Label(text("分支视图选项", "Branch view options"), systemImage: "gearshape")
            }
        case .groupByDirectory:
            Toggle(text("按目录分组", "Group by directory"), isOn: $groupByDirectory)
        case .expandAll:
            Button { expandAll() } label: { Label(text("全部展开", "Expand all"), systemImage: "arrow.up.and.down") }
        case .collapseAll:
            Button { collapseAll() } label: { Label(text("全部折叠", "Collapse all"), systemImage: "arrow.down.and.line.horizontal.and.arrow.up") }
        }
    }

    private func railButton(icon: String, iconColor: Color? = nil, helpText: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11))
        }
        .buttonStyle(WorkbenchIconButtonStyle(size: 22, cornerRadius: 5, tint: iconColor))
        .help(helpText)
    }

    private func selectFirstMatch() {
        if let name = GitBranchOrdering.currentFirst(filtered(model.gitBranches), current: model.gitBranch).first {
            selection = "refs/heads/" + name
            return
        }
        if let name = filtered(model.gitRemoteBranches).first { selection = "refs/remotes/" + name; return }
        if let name = filtered(model.gitTags).first { selection = "refs/tags/" + name }
    }

    @ViewBuilder
    private func treeSection<Content: View>(
        title: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Button {
                isExpanded.wrappedValue.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(title)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .workbenchRowHover(selected: false, cornerRadius: 5)
            }
            .buttonStyle(.plain)

            if isExpanded.wrappedValue {
                VStack(alignment: .leading, spacing: 1) {
                    content()
                }
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private func branchFolderRow(title: String, isExpanded: Binding<Bool>, depth: Int) -> some View {
        Button {
            isExpanded.wrappedValue.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 12)
                Image(systemName: "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.leading, 6 + GitBranchTreeMetrics.leadingIndent(depth: depth))
            .padding(.trailing, 8)
            .frame(height: 22)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .workbenchRowHover(selected: false, cornerRadius: 6)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var localBranchesTree: some View {
        let allLocal = filtered(model.gitBranches)
        let visible = showOnlyFavorites ? allLocal.filter { favoriteBranches.contains($0) } : allLocal
        let list = GitBranchOrdering.currentFirst(visible, current: model.gitBranch)
        if groupByDirectory {
            let direct = list.filter { !$0.contains("/") }
            let nested = list.filter { $0.contains("/") }
            let grouped = Dictionary(grouping: nested) { branch -> String in
                String(branch.split(separator: "/", maxSplits: 1).first ?? "")
            }
            ForEach(direct, id: \.self) { branch in
                branchRow(name: branch, displayName: branch, prefix: "refs/heads/", depth: 1)
            }
            ForEach(grouped.keys.sorted(), id: \.self) { folder in
                let folderKey = "local/\(folder)"
                let isExpandedBinding = Binding(
                    get: { expandedFolders.contains(folderKey) },
                    set: { expanded in
                        if expanded { expandedFolders.insert(folderKey) }
                        else { expandedFolders.remove(folderKey) }
                    }
                )
                branchFolderRow(title: folder, isExpanded: isExpandedBinding, depth: 1)

                if expandedFolders.contains(folderKey) {
                    let children = GitBranchOrdering.currentFirst(grouped[folder] ?? [], current: model.gitBranch)
                    ForEach(children, id: \.self) { branch in
                        let prefixStr = folder + "/"
                        let displayName = branch.hasPrefix(prefixStr) ? String(branch.dropFirst(prefixStr.count)) : branch
                        branchRow(name: branch, displayName: displayName, prefix: "refs/heads/", depth: 2)
                    }
                }
            }
        } else {
            ForEach(list, id: \.self) { branch in
                branchRow(name: branch, displayName: branch, prefix: "refs/heads/", depth: 1)
            }
        }
    }

    @ViewBuilder
    private var remoteBranchesTree: some View {
        let allRemotes = filtered(model.gitRemoteBranches)
        let list = showOnlyFavorites ? allRemotes.filter { favoriteBranches.contains($0) } : allRemotes
        if groupByDirectory {
            let grouped = Dictionary(grouping: list) { branch -> String in
                branch.split(separator: "/", maxSplits: 1).first.map(String.init) ?? "origin"
            }
            ForEach(grouped.keys.sorted(), id: \.self) { remoteName in
                let isExpandedBinding = Binding(
                    get: { expandedFolders.contains(remoteName) },
                    set: { expanded in
                        if expanded { expandedFolders.insert(remoteName) }
                        else { expandedFolders.remove(remoteName) }
                    }
                )
                branchFolderRow(title: remoteName, isExpanded: isExpandedBinding, depth: 1)

                if expandedFolders.contains(remoteName) {
                    let branchesInRemote = (grouped[remoteName] ?? []).sorted()
                    // Sub-group by subfolder if any (like feature/...)
                    let subGrouped = Dictionary(grouping: branchesInRemote) { branch -> String in
                        let rest = branch.hasPrefix(remoteName + "/") ? String(branch.dropFirst(remoteName.count + 1)) : branch
                        if rest.contains("/") {
                            return String(rest.split(separator: "/").first ?? "")
                        }
                        return ""
                    }
                    // Direct branches without subfolder (indented under remote)
                    ForEach(subGrouped[""] ?? [], id: \.self) { branch in
                        let displayName = branch.hasPrefix(remoteName + "/") ? String(branch.dropFirst(remoteName.count + 1)) : branch
                        branchRow(name: branch, displayName: displayName, prefix: "refs/remotes/", depth: 2)
                    }
                    // Subfolders (e.g. feat, legacy — clearly indented under remote)
                    ForEach(subGrouped.keys.filter { !$0.isEmpty }.sorted(), id: \.self) { subFolder in
                        let subFolderKey = "\(remoteName)/\(subFolder)"
                        let subExpandedBinding = Binding(
                            get: { expandedFolders.contains(subFolderKey) },
                            set: { expanded in
                                if expanded { expandedFolders.insert(subFolderKey) }
                                else { expandedFolders.remove(subFolderKey) }
                            }
                        )
                        branchFolderRow(title: subFolder, isExpanded: subExpandedBinding, depth: 2)

                        if expandedFolders.contains(subFolderKey) {
                            ForEach(subGrouped[subFolder] ?? [], id: \.self) { branch in
                                let fullSub = "\(remoteName)/\(subFolder)/"
                                let displayName = branch.hasPrefix(fullSub) ? String(branch.dropFirst(fullSub.count)) : branch
                                branchRow(name: branch, displayName: displayName, prefix: "refs/remotes/", depth: 3)
                            }
                        }
                    }
                }
            }
        } else {
            ForEach(list, id: \.self) { branch in
                branchRow(name: branch, displayName: branch, prefix: "refs/remotes/", depth: 1)
            }
        }
    }

    @ViewBuilder
    private var tagsTree: some View {
        let allTags = filtered(model.gitTags)
        ForEach(allTags, id: \.self) { tag in
            branchRow(name: tag, displayName: tag, prefix: "refs/tags/", depth: 1)
        }
    }

    private func branchRow(name: String, displayName: String, prefix: String, depth: Int = 0) -> some View {
        let reference = prefix + name
        let selected = selection == reference
        let current = prefix == "refs/heads/" && name == model.gitBranch
        let isFav = favoriteBranches.contains(name) || favoriteBranches.contains(displayName)

        return HStack(spacing: 6) {
            if isFav {
                Image(systemName: "star.fill")
                    .foregroundStyle(.yellow)
                    .frame(width: 12)
                    .font(.system(size: 10))
            } else if prefix == "refs/tags/" {
                Image(systemName: "tag")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 12)
            } else {
                Image(systemName: "arrow.triangle.branch")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                    .frame(width: 12)
            }

            Text(displayName)
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 0)

            if current {
                if let behind = model.gitTracking?.behind, behind > 0 {
                    HStack(spacing: 1) {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 8, weight: .bold))
                        Text("\(behind)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
                    .help(text("远程有 \(behind) 个新提交可拉取", "\(behind) incoming commits to pull"))
                }
                if let ahead = model.gitTracking?.ahead, ahead > 0 {
                    HStack(spacing: 1) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 8, weight: .bold))
                        Text("\(ahead)")
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                    .help(text("领先远程 \(ahead) 个提交可推送", "\(ahead) outgoing commits to push"))
                }
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .font(.system(size: 9, weight: .semibold))
            }
        }
        .padding(.leading, 8 + GitBranchTreeMetrics.leadingIndent(depth: depth))
        .padding(.trailing, 8)
        .frame(height: 22)
        .workbenchRowHover(selected: selected, cornerRadius: 6)
        .onTapGesture(count: 2) {
            selection = reference
            guard prefix != "refs/tags/", !current, !model.isGitBusy, model.gitOperationState == nil else { return }
            if prefix == "refs/remotes/" { model.checkoutRemoteBranch(name) }
            else { model.checkoutBranch(name) }
        }
        .onTapGesture(count: 1) {
            selection = reference
        }
        .help(prefix != "refs/tags/" && !current ? name + text("（双击切换分支）", " (Double-click to checkout)") : name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayName + (current ? text("，当前检出分支", ", checked out branch") : ""))
        .contextMenu {
            Button(text("显示提交历史", "Show history")) { selection = reference }
            Button(text("与当前分支比较…", "Compare with current branch…")) { compare(reference) }
            Divider()
            Button(isFav ? text("取消收藏", "Remove from Favorites") : text("添加到收藏", "Add to Favorites")) {
                toggleFavorite(name)
            }
            if prefix != "refs/tags/" {
                Divider()
                if current {
                    Button(text("提取 (Fetch)", "Fetch")) { model.gitAction(.fetch) }
                        .disabled(model.isGitBusy)
                    Button(text("更新 / 拉取 (Pull)", "Update / Pull")) { model.gitAction(.pull) }
                        .disabled(model.isGitBusy || model.gitOperationState != nil)
                    Button(text("拉取指定分支…", "Pull from Branch…")) { model.gitSyncKind = .pull }
                        .disabled(model.isGitBusy || model.gitOperationState != nil)
                    Button(text("推送 (Push)…", "Push…")) { model.gitAction(.push) }
                        .disabled(model.isGitBusy || model.gitOperationState != nil)
                } else {
                    Button(text("切换分支", "Checkout branch")) {
                        if prefix == "refs/remotes/" { model.checkoutRemoteBranch(name) }
                        else { model.checkoutBranch(name) }
                    }.disabled(model.isGitBusy || model.gitOperationState != nil)
                    Button(text("合并到当前分支…", "Merge into current branch…")) { model.mergeBranch(reference) }
                        .disabled(model.isGitBusy || model.gitOperationState != nil)
                    Button(text("将当前分支变基到此处…", "Rebase current branch onto this…")) { model.rebaseBranch(reference) }
                        .disabled(model.isGitBusy || model.gitOperationState != nil)
                    if prefix == "refs/heads/" {
                        Divider()
                        Button(text("删除分支…", "Delete branch…"), role: .destructive) { model.deleteBranch(name) }
                            .disabled(model.isGitBusy)
                    }
                }
            } else {
                Button(text("管理标签…", "Manage tags…"), action: manageTags)
            }
        }
    }
}

/// Matches JetBrains IDEA's "Fetch" (提取) icon:
/// a dashed corner box with a dashed diagonal down-left arrow pointing into it.
struct GitFetchDashedIcon: View {
    var color: Color = .secondary
    var size: CGFloat = 13

    var body: some View {
        Canvas { context, sz in
            let w = sz.width
            let h = sz.height
            let solidStroke = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round)
            let dashStroke = StrokeStyle(lineWidth: 1.25, lineCap: .round, lineJoin: .round, dash: [2.5, 2.0])

            // Left vertical dashed line
            var leftLine = Path()
            leftLine.move(to: CGPoint(x: w * 0.20, y: h * 0.35))
            leftLine.addLine(to: CGPoint(x: w * 0.20, y: h * 0.85))
            context.stroke(leftLine, with: .color(color), style: dashStroke)

            // Bottom horizontal dashed line
            var bottomLine = Path()
            bottomLine.move(to: CGPoint(x: w * 0.20, y: h * 0.85))
            bottomLine.addLine(to: CGPoint(x: w * 0.82, y: h * 0.85))
            context.stroke(bottomLine, with: .color(color), style: dashStroke)

            // Diagonal dashed arrow shaft
            var diag = Path()
            diag.move(to: CGPoint(x: w * 0.80, y: h * 0.20))
            diag.addLine(to: CGPoint(x: w * 0.34, y: h * 0.68))
            context.stroke(diag, with: .color(color), style: dashStroke)

            // Arrow head pointing to bottom-left corner
            var head = Path()
            head.move(to: CGPoint(x: w * 0.32, y: h * 0.46))
            head.addLine(to: CGPoint(x: w * 0.30, y: h * 0.72))
            head.addLine(to: CGPoint(x: w * 0.56, y: h * 0.72))
            context.stroke(head, with: .color(color), style: solidStroke)
        }
        .frame(width: size, height: size)
    }
}
