import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct WorkbenchView: View {
    @ObservedObject var model: WorkbenchModel
    @StateObject private var backdrop = WorkbenchBackdrop()
    @Environment(\.colorScheme) private var colorScheme
    @State private var showBranches = false
    @State private var showRecentProjects = false
    @State private var showToolbarPlusProjects = false
    @State private var showTabPlusProjects = false
    @State private var showRunConfigurations = false
    @State private var showBranchSheet = false
    @State private var showRenameBranchSheet = false
    @State private var showUpstreamSheet = false
    @State private var showRemoteSheet = false
    @State private var showTagSheet = false
    @State private var comparisonTarget: GitComparisonTarget?
    @State private var remoteBranchToDelete: GitComparisonTarget?
    @State private var showWorktrees = false
    @State private var showSubmodules = false
    @State private var gitPromptKind: GitPromptKind?
    @State private var topPanel: TopPanel = .files
    @State private var bottomTool: BottomTool = .console
    @State private var bottomToolExpanded = false
    @State private var gitHistoryRevision = UUID()
    @State private var showGitOperations = false
    @State private var sidebarVisible = true
    @State private var sidebarWidth: CGFloat = 252
    @State private var toolRailWidth: CGFloat = 38
    @State private var bottomToolHeight: CGFloat = 180
    @State private var toolHeights: [BottomTool: CGFloat] = [:]
    @State private var expandedFileItems: [UUID: Set<String>] = [:]
    @State private var fileSearch = ""
    @State private var showEditorSearch = false
    @State private var showEditorReplace = false
    @State private var editorSearch = ""
    @State private var editorReplaceText = ""
    @State private var editorReplaceCaseSensitive = false
    @State private var editorReplaceStatus: String?
    @State private var pendingUndoableReplace: EditorUndoableReplace?
    @State private var editorNavigation: FileSearchNavigation?
    enum RichPreviewMode: String { case source, split, preview }
    @State private var markdownViewMode: RichPreviewMode = .split
    @State private var structuredPreviewActive = false
    @State private var editorCursorLine = 1
    @State private var editorCursorColumn = 1
    @FocusState private var editorSearchFocused: Bool
    @FocusState private var editorReplaceFocused: Bool
    @FocusState private var fileSearchFocused: Bool
    @State private var previewSnapshot: PreviewSearchSnapshot?
    @State private var draggingProjectID: UUID?
    @State private var projectDragOffset: CGSize = .zero
    @State private var projectDragOriginShift: CGFloat = 0
    @State private var isDetachingProject = false
    @State private var draggingFilePath: String?
    private var searchableDocument: PreparedCodeDocument? {
        previewSnapshot?.document(file: model.selectedFile, source: model.fileContent)
    }
    private var fileLineCount: Int {
        if model.shouldUseInlineEditor {
            return model.editorDraft.isEmpty ? 0 : (model.editorDraft.utf8.filter { $0 == 10 }.count + 1)
        }
        return searchableDocument?.offsets.count ?? 0
    }
    private var canSearchPreview: Bool {
        guard !model.selectedFile.isEmpty, model.diffContent.isEmpty, model.conflictDocument == nil else { return false }
        guard let kind = model.filePreviewDocument?.kind else { return true }
        return kind == .text || kind == .empty
    }

    init(model: WorkbenchModel) {
        self.model = model
        let defaults = UserDefaults.standard
        let savedSidebar = defaults.double(forKey: "sidebarWidth")
        let savedRail = defaults.double(forKey: "layout.toolRailWidth")
        let savedTool = defaults.string(forKey: "bottomTool") ?? BottomTool.console.rawValue
        let savedTopPanel = TopPanel(rawValue: defaults.string(forKey: "topPanel") ?? "") ?? .files
        let perTool = defaults.double(forKey: "layout.split.main.bottom." + savedTool)
        let savedBottom = perTool > 0 ? perTool : defaults.double(forKey: "bottomToolHeight")
        _sidebarWidth = State(initialValue: savedSidebar > 0 ? max(180, savedSidebar) : 285)
        _toolRailWidth = State(initialValue: savedRail > 0 ? min(72, max(36, savedRail)) : 38)
        _bottomToolHeight = State(initialValue: savedBottom > 0 ? max(160, savedBottom) : 180)
        _bottomToolExpanded = State(initialValue: defaults.bool(forKey: "bottomToolExpanded"))
        _bottomTool = State(initialValue: BottomTool(rawValue: defaults.string(forKey: "bottomTool") ?? "") ?? .console)
        _topPanel = State(initialValue: savedTopPanel)
        _sidebarVisible = State(initialValue: defaults.object(forKey: "layout.sidebarVisible") as? Bool ?? true)
    }

    var body: some View {
        ZStack {
            backgroundView
            VStack(alignment: .leading, spacing: 0) {
                if model.projects.count > 1 {
                    projectTabs
                }
                HStack(spacing: 0) {
                    toolRail
                    SplitDivider(axis: .vertical, dimension: $toolRailWidth, range: 36...72,
                                 reset: { toolRailWidth = 38 },
                                 commit: { UserDefaults.standard.set(toolRailWidth, forKey: "layout.toolRailWidth") })
                        .frame(width: SplitSizing.divider)
                        .frame(maxHeight: .infinity)
                        .zIndex(20)
                    if bottomToolExpanded {
                        WorkbenchSplit("main.bottom.\(bottomTool.rawValue)", axis: .horizontal,
                            initial: bottomTool == .gitTree ? 280 : 180, minimum: 160, otherMinimum: upperWorkspaceMinimumHeight,
                            resizesSecond: true, dimension: $bottomToolHeight) {
                            upperWorkspace
                        } second: {
                            bottomToolWindow
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .layoutPriority(1)
                    } else {
                        upperWorkspace
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .layoutPriority(1)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
                statusBar
            }
        }
        .background(WorkbenchWindowAnchor(theme: model.theme).frame(width: 0, height: 0))
        .preferredColorScheme(model.theme.colorScheme)
        .toolbarRole(.editor)
        .toolbar { workbenchToolbar }
        .task(id: model.background) { await backdrop.load(backgroundURL) }
        .onChange(of: model.fileNavigatorFocusRequest) { _ in topPanel = .files; sidebarVisible = true }
        .onChange(of: model.gitNavigatorFocusRequest) { _ in topPanel = .git; sidebarVisible = true }
        .onChange(of: model.fileSearchFocusRequest) { _ in
            topPanel = .files
            sidebarVisible = true
            DispatchQueue.main.async { fileSearchFocused = true }
        }
        .onChange(of: model.terminalFocusRequest) { _ in revealBottomTool(.console) }
        .onChange(of: model.branchPopoverToggleRequest) { _ in
            guard model.selectedProjectID != nil else { return }
            showBranches.toggle()
        }
        .onChange(of: model.bottomToolFocusRequest) { request in handleBottomToolFocus(request) }
        .onChange(of: model.bottomToolToggleRequest) { _ in
            guard model.selectedProjectID != nil else { return }
            withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded.toggle() }
        }
        .sheet(isPresented: $model.showRunSettings) { RunCommandSettings(model: model) }
        .sheet(item: $model.gitBlameTarget) { target in GitBlameSheet(model: model, target: target) }
        .sheet(isPresented: $model.showCloneSheet) { GitCloneSheet(model: model) }
        .sheet(item: $model.gitSyncKind) { kind in GitSyncSheet(model: model, kind: kind) }
        .sheet(isPresented: $model.showConflictListSheet) { GitConflictListSheet(model: model) }
        .sheet(isPresented: $model.showProjectTextSearch) { ProjectTextSearchSheet(model: model) }
        .sheet(isPresented: $model.showGoToLineSheet) { GoToLineSheet(model: model) }
        .sheet(item: $model.aiReviewRequest) { req in AICodeReviewSheet(model: model, projectPath: req.projectPath, paths: req.paths, initialDiff: req.diff) }
        .sheet(item: $model.aiDiagnosisRequest) { req in AIRunLogDiagnosisSheet(model: model, command: req.command, output: req.output) }
        .sheet(item: $model.aiSummaryRequest) { req in AIGitSummarySheet(model: model, title: req.title, commitsText: req.commitsText) }
        .sheet(item: $model.pushRejectedContext) { context in GitPushRejectedSheet(model: model, context: context) }
        .onChange(of: model.openReplaceRequest) { _ in
            guard canSearchPreview, model.shouldUseInlineEditor else { return }
            if let seed = EditorTextView.activeSelectedSearchSeed() {
                editorSearch = seed
            }
            showEditorSearch = true
            showEditorReplace = true
            editorReplaceStatus = nil
            DispatchQueue.main.async {
                if editorSearch.isEmpty { editorSearchFocused = true } else { editorReplaceFocused = true }
            }
        }
        .sheet(isPresented: $model.showSettings) { SettingsView(model: model, backdrop: backdrop) }
        .sheet(isPresented: $model.showCommandPalette, onDismiss: { model.completePaletteDismissal() }) { CommandPaletteView(model: model) }
        .sheet(isPresented: $showBranchSheet) { BranchSheet(model: model) }
        .sheet(isPresented: $showRenameBranchSheet) { RenameBranchSheet(model: model) }
        .sheet(isPresented: $showUpstreamSheet) { GitUpstreamSheet(model: model) }
        .sheet(isPresented: $showRemoteSheet) { RemoteSheet(model: model) }
        .sheet(isPresented: $showTagSheet) { GitTagsSheet(model: model) }
        .sheet(item: $comparisonTarget) { target in GitBranchComparisonSheet(model: model, target: target.id) }
        .sheet(item: $remoteBranchToDelete) { target in GitRemoteBranchDeleteSheet(model: model, target: target.id) }
        .sheet(isPresented: $showWorktrees) { GitWorktreesSheet(model: model) }
        .sheet(isPresented: $showSubmodules) { GitSubmodulesSheet(model: model) }
        .sheet(item: $gitPromptKind) { kind in GitPromptSheet(model: model, kind: kind) }
        .overlay(alignment: .topTrailing) {
            if let error = model.errorMessage {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label(Copy.t("操作未完成", "Operation failed", language: model.language), systemImage: "exclamationmark.circle").font(.system(size: 12, weight: .semibold)).foregroundStyle(.orange)
                        Spacer()
                        Button { model.errorMessage = nil } label: { Image(systemName: "xmark").font(.system(size: 9.5)) }.buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 4)).help(Copy.t("关闭提示", "Dismiss", language: model.language))
                    }
                    Text(error).font(.system(size: 11)).lineLimit(3).textSelection(.enabled)
                    Button(Copy.t("查看详细信息", "Show details", language: model.language)) {
                        model.revealErrorInConsole()
                        showGitOperations = true; revealBottomTool(.gitTree)
                    }.buttonStyle(.link).font(.system(size: 11))
                }.padding(12).frame(width: 320).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.primary.opacity(0.12)))
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 4).padding(.top, 58).padding(.trailing, 16)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: WorkbenchLayout.didReset)) { _ in resetLayoutState() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshOnAppActivationIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            if model.hasUnsavedEdits {
                _ = model.flushAutoSave(forceOverwrite: false)
            }
        }
        .onChange(of: sidebarWidth) { _ in UserDefaults.standard.set(sidebarWidth, forKey: "sidebarWidth") }
        .onChange(of: toolRailWidth) { value in UserDefaults.standard.set(min(72, max(36, value)), forKey: "layout.toolRailWidth") }
        .onChange(of: bottomToolHeight) { _ in UserDefaults.standard.set(bottomToolHeight, forKey: "bottomToolHeight") }
        .onChange(of: bottomToolExpanded) { UserDefaults.standard.set($0, forKey: "bottomToolExpanded") }
        .onChange(of: topPanel) { UserDefaults.standard.set($0.rawValue, forKey: "topPanel") }
        .onChange(of: sidebarVisible) { UserDefaults.standard.set($0, forKey: "layout.sidebarVisible") }
        .onChange(of: bottomTool) { UserDefaults.standard.set($0.rawValue, forKey: "bottomTool") }
        .onChange(of: model.projects.map(\.id)) { ids in
            expandedFileItems = expandedFileItems.filter { ids.contains($0.key) }
        }
        .onChange(of: model.selectedFile) { file in
            editorNavigation = nil
            editorCursorLine = 1
            editorCursorColumn = 1
            structuredPreviewActive = false
            if previewSnapshot?.file != file { previewSnapshot = nil }
        }
        .onChange(of: model.fileContent) { content in
            editorNavigation = nil
            if previewSnapshot?.source != content { previewSnapshot = nil }
        }
        .onChange(of: canSearchPreview) { canSearch in if !canSearch { closeEditorSearch() } }
        .onChange(of: model.selectedProjectID) { _ in
            fileSearch = ""
            editorSearch = ""
            showEditorSearch = false
            if model.selectedProjectID == nil {
                withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded = false }
            }
        }
        .onChange(of: model.runRequestID) { _ in
            revealBottomTool(.processes)
        }
        .onChange(of: model.gitFileHistoryRequest) { _ in
            showGitOperations = false
            revealBottomTool(.gitTree)
        }
    }

    private var backgroundURL: URL? {
        if case .image(let url) = model.background { return url }
        return nil
    }

    private var backgroundView: some View {
        Group {
            switch model.background {
            case .plain: WorkbenchChrome.canvas
            case .aurora:
                LinearGradient(colors: colorScheme == .dark ? [Color(red: 0.035, green: 0.045, blue: 0.07), Color(red: 0.09, green: 0.07, blue: 0.14)] : [Color.white, Color(red: 0.92, green: 0.95, blue: 1)], startPoint: .topLeading, endPoint: .bottomTrailing)
            case .image:
                if let image = backdrop.image {
                    GeometryReader { geometry in
                        Image(nsImage: image).resizable().scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height).clipped()
                            .overlay(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.62 : 0.76))
                            .accessibilityHidden(true)
                    }
                } else { WorkbenchChrome.canvas }
            }
        }.ignoresSafeArea()
    }

    @ToolbarContentBuilder private var workbenchToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            Button { sidebarVisible.toggle() } label: { Image(systemName: "sidebar.left") }
                .accessibilityLabel(Copy.t("显示或隐藏导航栏", "Toggle navigator", language: model.language)).help(Copy.t("显示或隐藏导航栏", "Toggle navigator", language: model.language))
            Rectangle()
                .fill(WorkbenchChrome.quietSeparator)
                .frame(width: 1, height: 14)
                .padding(.horizontal, 4)
            RunToolbar(model: model)
            if model.projects.count <= 1 {
                Button { showToolbarPlusProjects.toggle() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 26, cornerRadius: 6))
                .accessibilityLabel(Copy.t("项目管理 / 打开项目", "Projects / Open project", language: model.language))
                .help(Copy.t("项目管理与最近项目（右键直接打开本地目录）", "Recent projects & project manager (right-click to browse folder)", language: model.language))
                .popover(isPresented: $showToolbarPlusProjects, arrowEdge: .bottom) {
                    RecentProjectsPopover(model: model) {
                        showToolbarPlusProjects = false
                    }
                }
                .contextMenu {
                    Button(Copy.t("打开本地项目…", "Open local project…", language: model.language)) { model.addProject() }
                    Button(Copy.t("克隆仓库…", "Clone repository…", language: model.language)) { model.showCloneSheet = true }
                }
            }
        }
        ToolbarItem(placement: .principal) {
            // Unified Xcode-style Activity Bar pill: clickable project switcher + branch in one clean surface
            HStack(spacing: 6) {
                Button { showRecentProjects.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.accentColor.opacity(0.85))
                            .accessibilityHidden(true)
                        Text(model.selectedProject?.name ?? "CodeFlight")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle)
                            .frame(width: WorkbenchChipMetrics.labelWidth(model.selectedProject?.name ?? "CodeFlight",
                                                                          font: .systemFont(ofSize: 12, weight: .semibold),
                                                                          minimum: 56, maximum: 155, slack: 4), alignment: .leading)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(Copy.t("切换或快速打开最近项目", "Switch or open recent projects", language: model.language))
                .popover(isPresented: $showRecentProjects, arrowEdge: .bottom) {
                    RecentProjectsPopover(model: model) { showRecentProjects = false }
                }
                if model.selectedProjectID != nil {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    branchControl
                }
                if model.isGitBusy {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, model.selectedProjectID == nil ? 10 : 6)
            .frame(height: 26)
            .background(Color.primary.opacity(0.048), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.085), lineWidth: 0.5)
            )
            .fixedSize(horizontal: true, vertical: false)
        }
        ToolbarItemGroup(placement: .primaryAction) {
            runConfigurationMenu
            Button { model.showCommandPalette = true } label: { Image(systemName: "magnifyingglass") }
                .accessibilityLabel(Copy.t("命令面板 ⌘K", "Command palette ⌘K", language: model.language)).help(Copy.t("命令面板 ⌘K", "Command palette ⌘K", language: model.language))
        }
    }

    private var branchControl: some View {
            let label = model.gitBranch.isEmpty ? (model.isGitRepository ? "HEAD" : Copy.t("未初始化 Git", "Git not initialized", language: model.language)) : model.gitBranch
            let width = WorkbenchChipMetrics.labelWidth(label, font: .systemFont(ofSize: 11, weight: .medium), minimum: 44, maximum: 160, slack: 4)
            return Button { showBranches.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .semibold))
                    Text(label)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1).truncationMode(.middle).frame(width: width, alignment: .leading)
                    if let tracking = model.gitTracking {
                        if tracking.gone {
                            Text("!").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(.orange)
                                .help(Copy.t("上游分支已失效", "Upstream branch is gone", language: model.language))
                        } else {
                            if let ahead = tracking.ahead, ahead > 0 {
                                Text("↑\(ahead)").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(Color.accentColor)
                                    .help(Copy.t("领先 \(ahead) 个提交，可推送", "Ahead by \(ahead) commits; ready to push", language: model.language))
                            }
                            if let behind = tracking.behind, behind > 0 {
                                Text("↓\(behind)").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.orange)
                                    .help(Copy.t("落后 \(behind) 个提交，可拉取", "Behind by \(behind) commits; ready to pull", language: model.language))
                            }
                        }
                    }
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .workbenchRowHover(cornerRadius: 5)
            }.buttonStyle(.plain).accessibilityLabel(Copy.t("切换与管理分支", "Switch and manage branches", language: model.language))
                .accessibilityValue(model.gitBranch)
                .help(model.gitBranch.isEmpty ? Copy.t("切换与管理分支", "Switch and manage branches", language: model.language) : model.gitBranch)
                .disabled(model.selectedProjectID == nil)
                .popover(isPresented: $showBranches, arrowEdge: .bottom) {
                    GitBranchPopover(model: model, newBranch: { showBranches = false; showBranchSheet = true }, renameBranch: { showBranches = false; showRenameBranchSheet = true }, manageTags: { showBranches = false; showTagSheet = true }, manageUpstream: { showBranches = false; showUpstreamSheet = true }, compareBranch: { ref in showBranches = false; comparisonTarget = GitComparisonTarget(id: ref) }, deleteRemoteBranch: { name in showBranches = false; remoteBranchToDelete = GitComparisonTarget(id: name) }) {
                Group {
                    Button(Copy.t("撤销提交…", "Revert commit…", language: model.language)) { showBranches = false; gitPromptKind = .revert }
                    Button(Copy.t("拣选提交…", "Cherry-pick commit…", language: model.language)) { showBranches = false; gitPromptKind = .cherryPick }
                    Menu(Copy.t("重置当前分支…", "Reset current branch…", language: model.language)) {
                        Button(Copy.t("软重置", "Soft reset", language: model.language)) { showBranches = false; gitPromptKind = .resetSoft }
                        Button(Copy.t("混合重置", "Mixed reset", language: model.language)) { showBranches = false; gitPromptKind = .resetMixed }
                        Button(Copy.t("硬重置（危险）", "Hard reset (destructive)", language: model.language)) { showBranches = false; gitPromptKind = .resetHard }
                    }
                    Divider()
                    Button(Copy.t("继续变基", "Continue rebase", language: model.language)) { showBranches = false; model.gitAdvanced(.rebaseContinue) }
                    Button(Copy.t("中止变基", "Abort rebase", language: model.language)) { showBranches = false; model.gitAdvanced(.rebaseAbort) }
                    Button(Copy.t("中止合并", "Abort merge", language: model.language)) { showBranches = false; model.gitAdvanced(.mergeAbort) }
                    Divider()
                    Button(Copy.t("远程仓库…", "Remotes…", language: model.language)) { showBranches = false; showRemoteSheet = true }
                    Button(Copy.t("工作树…", "Worktrees…", language: model.language)) { showBranches = false; showWorktrees = true }
                    Button(Copy.t("子模块…", "Submodules…", language: model.language)) { showBranches = false; showSubmodules = true }
                }
                    }
                }

    }

    /// A toolbar `Menu` is bridged to a native pull-down button, which drops the
    /// custom pill and its width limit. A plain button keeps the chip identical
    /// to the project and branch controls, so long configuration names truncate.
    private var runConfigurationMenu: some View {
            let name = model.selectedRunConfiguration?.name ?? Copy.t("运行配置", "Run configuration", language: model.language)
            let width = WorkbenchChipMetrics.labelWidth(name, font: .systemFont(ofSize: 11, weight: .medium), minimum: 90, maximum: 200, slack: 4)
            return Button { showRunConfigurations.toggle() } label: {
                RunConfigurationChipLabel(name: name, width: width)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(model.selectedProjectID == nil)
            .help(name)
            .accessibilityLabel(Copy.t("选择运行配置", "Choose run configuration", language: model.language))
            .accessibilityValue(name)
            .popover(isPresented: $showRunConfigurations, arrowEdge: .bottom) { runConfigurationPopover }
    }

    private var runConfigurationPopover: some View {
        let configurations = model.selectedProject?.runConfigurations ?? []
        return VStack(alignment: .leading, spacing: 1) {
            if configurations.isEmpty {
                Text(Copy.t("此项目还没有运行配置", "This project has no run configurations", language: model.language))
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 10)
            } else {
                Text(Copy.t("运行配置", "Run configurations", language: model.language))
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
                ForEach(configurations) { config in
                    Button {
                        model.selectRunConfiguration(config)
                        showRunConfigurations = false
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: config.id == model.selectedRunConfigurationID ? "checkmark" : "play")
                                .font(.system(size: 9, weight: .semibold))
                                .frame(width: 14)
                                .foregroundStyle(config.id == model.selectedRunConfigurationID ? Color.accentColor : Color.secondary)
                            Text(config.name).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .workbenchRowHover(selected: config.id == model.selectedRunConfigurationID)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6)
                    .help(config.command)
                }
                Divider().padding(.vertical, 4)
            }
            Button {
                showRunConfigurations = false
                model.redetectRunConfigurations()
            } label: {
                Label(Copy.t("重新自动检测配置", "Detect run configurations", language: model.language), systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .workbenchRowHover()
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
            Button {
                showRunConfigurations = false
                model.showRunSettings = true
            } label: {
                Label(Copy.t("编辑运行配置…", "Edit configurations…", language: model.language), systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .workbenchRowHover()
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 6)
        }
        .font(.system(size: 11))
        .padding(.vertical, 4)
        .frame(width: 340)
    }

    private var projectTabs: some View {
        HStack(spacing: 4) {
            GeometryReader { geometry in
                let count = max(1, model.projects.count)
                let spacing: CGFloat = 4
                let horizontalPadding: CGFloat = 6
                let usable = max(0, geometry.size.width - horizontalPadding * 2)
                let equalWidth = (usable - CGFloat(count - 1) * spacing) / CGFloat(count)
                let tabWidth = max(136, equalWidth)
                let tabStep = tabWidth + spacing

                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: spacing) {
                            ForEach(Array(model.projects.enumerated()), id: \.element.id) { index, project in
                                let isActive = model.selectedProjectID == project.id
                                let isDragging = draggingProjectID == project.id
                                let nextIsActive = index + 1 < model.projects.count && model.selectedProjectID == model.projects[index + 1].id
                                let showTrailingDivider = index + 1 < model.projects.count && !isActive && !nextIsActive && !isDragging
                                ProjectTab(
                                    project: project,
                                    active: isActive,
                                    isDragging: isDragging,
                                    isDetaching: isDragging && isDetachingProject,
                                    showTrailingDivider: showTrailingDivider,
                                    canDetach: model.projects.count > 1,
                                    language: model.language,
                                    onSelect: { model.selectProject(project) },
                                    onClose: { model.closeProject(project.id) },
                                    onReveal: {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
                                    },
                                    onDetach: {
                                        ProjectWindowManager.shared.detach(project: project, from: model)
                                    }
                                )
                                .frame(width: tabWidth)
                                .offset(
                                    x: isDragging ? (projectDragOffset.width - projectDragOriginShift) : 0,
                                    y: isDragging && isDetachingProject ? min(14, max(-14, projectDragOffset.height * 0.25)) : 0
                                )
                                .scaleEffect(isDragging && isDetachingProject ? 0.94 : 1.0)
                                .zIndex(isDragging ? 30 : 0)
                                .gesture(
                                    DragGesture(minimumDistance: 6, coordinateSpace: .named("projectTabBar"))
                                        .onChanged { value in
                                            if draggingProjectID != project.id {
                                                draggingProjectID = project.id
                                                projectDragOriginShift = 0
                                                isDetachingProject = false
                                            }
                                            projectDragOffset = value.translation
                                            let detaching = model.projects.count > 1 && abs(value.translation.height) >= 40
                                            if isDetachingProject != detaching {
                                                withAnimation(.easeOut(duration: 0.12)) {
                                                    isDetachingProject = detaching
                                                }
                                            }
                                            guard !detaching, let currentIdx = model.projects.firstIndex(where: { $0.id == project.id }) else { return }
                                            let effectiveX = value.translation.width - projectDragOriginShift
                                            if effectiveX > tabStep * 0.55, currentIdx + 1 < model.projects.count {
                                                let neighborID = model.projects[currentIdx + 1].id
                                                withAnimation(.easeInOut(duration: 0.15)) {
                                                    model.moveProject(from: project.id, to: neighborID)
                                                }
                                                projectDragOriginShift += tabStep
                                            } else if effectiveX < -tabStep * 0.55, currentIdx > 0 {
                                                let neighborID = model.projects[currentIdx - 1].id
                                                withAnimation(.easeInOut(duration: 0.15)) {
                                                    model.moveProject(from: project.id, to: neighborID)
                                                }
                                                projectDragOriginShift -= tabStep
                                            }
                                        }
                                        .onEnded { value in
                                            let shouldDetach = model.projects.count > 1 && abs(value.translation.height) >= 40
                                            withAnimation(.easeOut(duration: 0.15)) {
                                                draggingProjectID = nil
                                                projectDragOffset = .zero
                                                projectDragOriginShift = 0
                                                isDetachingProject = false
                                            }
                                            if shouldDetach {
                                                ProjectWindowManager.shared.detach(project: project, from: model)
                                            }
                                        }
                                )
                                .id(project.id)
                            }
                        }
                        .padding(.horizontal, horizontalPadding)
                        .frame(minWidth: geometry.size.width, alignment: .leading)
                    }
                    .onAppear { if let id = model.selectedProjectID { proxy.scrollTo(id, anchor: .center) } }
                    .onChange(of: model.selectedProjectID) { id in
                        if let id { proxy.scrollTo(id, anchor: .center) }
                    }
                }
            }
            .frame(height: 28)
            .coordinateSpace(name: "projectTabBar")
            .overlay(alignment: .bottom) {
                if isDetachingProject {
                    Text(Copy.t("松开以在独立窗口打开", "Release to open in new window", language: model.language))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Color.accentColor.opacity(0.92), in: Capsule())
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        .offset(y: 26)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }

            Button { showTabPlusProjects.toggle() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 11, weight: .semibold))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 26, cornerRadius: 7))
            .padding(.trailing, 8)
            .accessibilityLabel(Copy.t("项目管理 / 添加项目", "Projects / Add project", language: model.language))
            .help(Copy.t("项目管理与最近项目（右键直接打开本地目录）", "Recent projects & project manager (right-click to browse folder)", language: model.language))
            .popover(isPresented: $showTabPlusProjects, arrowEdge: .bottom) {
                RecentProjectsPopover(model: model) {
                    showTabPlusProjects = false
                }
            }
            .contextMenu {
                Button(Copy.t("打开本地项目…", "Open local project…", language: model.language)) { model.addProject() }
                Button(Copy.t("克隆仓库…", "Clone repository…", language: model.language)) { model.showCloneSheet = true }
            }
        }
        .frame(height: 34)
        .background(WorkbenchChrome.bar)
        .zIndex(25)
    }

    private var toolRail: some View {
        let uncommittedCount = model.isGitRepository ? model.gitChanges.count : 0
        let incomingCount = model.isGitRepository ? (model.gitTracking?.behind ?? 0) : 0
        let outgoingCount = model.isGitRepository ? (model.gitTracking?.ahead ?? 0) : 0

        return VStack(spacing: 0) {
            VStack(spacing: 4) {
                Button { if topPanel == .files { sidebarVisible.toggle() } else { topPanel = .files; sidebarVisible = true } } label: { WorkbenchRailIcon(kind: .files) }.buttonStyle(RailButtonStyle(active: topPanel == .files && sidebarVisible)).accessibilityLabel(Copy.t("项目文件 ⌘1", "Project ⌘1", language: model.language)).help(Copy.t("项目文件 ⌘1", "Project ⌘1", language: model.language))
                Button { if topPanel == .git { sidebarVisible.toggle() } else { topPanel = .git; sidebarVisible = true } } label: {
                    WorkbenchRailIcon(kind: .commit)
                        .overlay(alignment: .topTrailing) {
                            if uncommittedCount > 0 {
                                railCountBadge(count: uncommittedCount, color: Color.accentColor)
                                    .offset(x: 4, y: -3)
                            }
                        }
                }
                .buttonStyle(RailButtonStyle(active: topPanel == .git && sidebarVisible))
                .accessibilityLabel(Copy.t("提交 ⌘0", "Commit ⌘0", language: model.language))
                .help(uncommittedCount > 0
                      ? Copy.t("提交 ⌘0（\(uncommittedCount) 个未提交更改）", "Commit ⌘0 (\(uncommittedCount) uncommitted changes)", language: model.language)
                      : Copy.t("提交 ⌘0", "Commit ⌘0", language: model.language))
            }
            Spacer(minLength: 16)
            VStack(spacing: 4) {
                ForEach(BottomTool.allCases) { tool in
                    if tool == .console {
                        Button { selectBottomTool(tool) } label: { WorkbenchRailIcon(kind: .init(tool)) }
                            .buttonStyle(RailButtonStyle(active: bottomTool == tool && bottomToolExpanded))
                            .accessibilityLabel(Copy.t("终端 ⌘2", "Terminal ⌘2", language: model.language)).help(Copy.t("终端 ⌘2", "Terminal ⌘2", language: model.language))
                            .disabled(model.selectedProjectID == nil)
                    } else if tool == .gitTree {
                        Button { selectBottomTool(tool) } label: {
                            WorkbenchRailIcon(kind: .init(tool))
                                .overlay(alignment: .topTrailing) {
                                    if incomingCount > 0 {
                                        railCountBadge(count: incomingCount, color: .orange)
                                            .offset(x: 4, y: -3)
                                    } else if outgoingCount > 0 {
                                        Circle()
                                            .fill(Color.accentColor)
                                            .frame(width: 6, height: 6)
                                            .offset(x: 2, y: -1)
                                    }
                                }
                        }
                        .buttonStyle(RailButtonStyle(active: bottomTool == tool && bottomToolExpanded))
                        .accessibilityLabel(bottomToolName(tool))
                        .help(incomingCount > 0
                              ? Copy.t("Git ⌘9（远程有 \(incomingCount) 个新提交可拉取）", "Git ⌘9 (\(incomingCount) incoming commits)", language: model.language)
                              : outgoingCount > 0
                                ? Copy.t("Git ⌘9（领先远程 \(outgoingCount) 个提交）", "Git ⌘9 (\(outgoingCount) ahead)", language: model.language)
                                : bottomToolName(tool))
                        .disabled(model.selectedProjectID == nil)
                    } else {
                        Button { selectBottomTool(tool) } label: { WorkbenchRailIcon(kind: .init(tool)) }.buttonStyle(RailButtonStyle(active: bottomTool == tool && bottomToolExpanded)).accessibilityLabel(bottomToolName(tool)).help(bottomToolName(tool)).disabled(model.selectedProjectID == nil)
                    }
                }
            }
            Spacer().frame(height: 12)
            Button { model.showSettings = true } label: {
                WorkbenchRailIcon(kind: .settings)
            }
            .buttonStyle(RailButtonStyle(active: model.showSettings))
            .accessibilityLabel(Copy.t("设置", "Settings", language: model.language)).help(Copy.t("设置", "Settings", language: model.language))
        }
        .padding(.vertical, 8)
        .frame(width: toolRailWidth)
        .background(WorkbenchChrome.bar)
    }

    private func railCountBadge(count: Int, color: Color) -> some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.system(size: 8.5, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, count > 9 ? 3.5 : 4)
            .frame(minWidth: 14, minHeight: 13)
            .background(color, in: Capsule())
    }

    private func preferredToolHeight(_ tool: BottomTool) -> CGFloat {
        if let height = toolHeights[tool] { return height }
        let saved = UserDefaults.standard.double(forKey: "layout.split.main.bottom." + tool.rawValue)
        return saved.isFinite && saved > 0 ? max(160, saved) : (tool == .gitTree ? 280 : 180)
    }

    private func handleBottomToolFocus(_ request: BottomToolFocusRequest?) {
        guard let request else { return }
        if request.tool == .gitTree { showGitOperations = false }
        revealBottomTool(request.tool)
    }

    private func resetLayoutState() {
        sidebarWidth = 285
        toolRailWidth = 38
        bottomToolHeight = bottomTool == .gitTree ? 280 : 180
        toolHeights.removeAll()
        topPanel = .files
        sidebarVisible = true
        bottomTool = .console
        bottomToolExpanded = false
    }

    private func selectBottomTool(_ tool: BottomTool) {
        if bottomTool == tool {
            withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded.toggle() }
            return
        }
        revealBottomTool(tool)
    }

    private func revealBottomTool(_ tool: BottomTool) {
        withAnimation(.easeInOut(duration: 0.18)) {
            if bottomTool != tool {
                toolHeights[bottomTool] = bottomToolHeight
                bottomToolHeight = preferredToolHeight(tool)
                bottomTool = tool
            }
            bottomToolExpanded = true
        }
    }

    private func bottomToolName(_ tool: BottomTool) -> String {
        switch tool { case .processes: return Copy.t("运行进程", "Processes", language: model.language); case .services: return Copy.t("服务与 Docker", "Services & Docker", language: model.language); case .console: return Copy.t("终端", "Terminal", language: model.language); case .gitTree: return Copy.t("Git 树", "Git Tree", language: model.language) }
    }

    private var upperWorkspaceMinimumHeight: CGFloat {
        guard sidebarVisible && topPanel == .git else { return 180 }
        return model.gitOperationState != nil || model.gitChanges.contains(where: \.isConflicted) ? 430 : 360
    }

    @ViewBuilder private var upperWorkspace: some View {
        if sidebarVisible {
            WorkbenchSplit("main.sidebar", initial: 285, minimum: topPanel == .git ? 240 : 180, otherMinimum: 360,
                           dimension: $sidebarWidth) {
                floatingPane(topSidebar)
            } second: {
                floatingPane(content)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            floatingPane(content).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func floatingPane<Content: View>(_ content: Content) -> some View {
        content
            .background(WorkbenchChrome.panel, in: RoundedRectangle(cornerRadius: WorkbenchChrome.paneCornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: WorkbenchChrome.paneCornerRadius, style: .continuous)
                    .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: WorkbenchChrome.paneCornerRadius, style: .continuous))
            .padding(WorkbenchChrome.paneInset)
    }

    @ViewBuilder private var topSidebar: some View {
        if topPanel == .files {
            VStack(spacing: 0) {
                HStack(spacing: 2) {
                    Text(Copy.t("项目导航", "Project Navigator", language: model.language)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                    Spacer()
                    Button { model.promptCreateFile() } label: {
                        Image(systemName: "doc.badge.plus").font(.system(size: 11))
                    }
                    .buttonStyle(WorkbenchIconButtonStyle())
                    .disabled(model.selectedProjectID == nil)
                    .help(Copy.t("新建文件…", "New file…", language: model.language))
                    Button { model.promptCreateFolder() } label: {
                        Image(systemName: "folder.badge.plus").font(.system(size: 11))
                    }
                    .buttonStyle(WorkbenchIconButtonStyle())
                    .disabled(model.selectedProjectID == nil)
                    .help(Copy.t("新建文件夹…", "New folder…", language: model.language))
                    Button { if let project = model.selectedProject { Task { await model.refreshProject(project) } } } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 11))
                    }
                    .buttonStyle(WorkbenchIconButtonStyle())
                    .accessibilityLabel(Copy.t("刷新文件", "Refresh files", language: model.language)).help(Copy.t("刷新文件", "Refresh files", language: model.language))
                }.padding(.horizontal, 10).frame(height: WorkbenchChrome.rowHeight).background(WorkbenchChrome.raised)
                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
                if let project = model.selectedProject {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(project.name, systemImage: "folder")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                        Text(project.path)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8).help(project.path)
                    FileTree(items: model.fileItems, model: model, search: fileSearch, expandedItems: Binding(
                        get: { expandedFileItems[project.id, default: []] },
                        set: { expandedFileItems[project.id] = $0 }))
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(Copy.t("最近项目", "Recent Projects", language: model.language))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(Copy.t("打开…", "Open…", language: model.language)) { model.addProject() }
                                .buttonStyle(.link)
                                .font(.system(size: 11))
                        }
                        .padding(.horizontal, 12)
                        .padding(.top, 10)

                        if model.recentProjects.isEmpty {
                            Text(Copy.t("打开项目以浏览文件", "Open a project to browse files", language: model.language))
                                .font(.system(size: 12)).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 2) {
                                    ForEach(model.recentProjects) { item in
                                        Button {
                                            model.openRecentProject(item)
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: item.pinned ? "pin.fill" : "folder.fill")
                                                    .font(.system(size: 10.5))
                                                    .foregroundStyle(item.pinned ? Color.orange : Color.accentColor.opacity(0.85))
                                                VStack(alignment: .leading, spacing: 1) {
                                                    Text(item.name)
                                                        .font(.system(size: 11.5, weight: .medium))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    Text(item.displayPath)
                                                        .font(.system(size: 9.5, design: .monospaced))
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }
                                                Spacer(minLength: 0)
                                            }
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 5)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .workbenchRowHover()
                                        }
                                        .buttonStyle(.plain)
                                        .padding(.horizontal, 4)
                                    }
                                }
                                .padding(.bottom, 8)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
                HStack(spacing: 6) {
                    Image(systemName: "line.3.horizontal.decrease").font(.system(size: 10)).foregroundStyle(.secondary)
                    TextField(Copy.t("筛选文件", "Filter files", language: model.language), text: $fileSearch)
                        .textFieldStyle(.plain)
                        .focused($fileSearchFocused)
                        .onExitCommand { fileSearchFocused = false }
                    if !fileSearch.isEmpty {
                        Button { fileSearch = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(fileSearchFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.08), lineWidth: 0.75)
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }.background(WorkbenchChrome.panel)
        } else {
            GitChangesPanel(model: model).background(WorkbenchChrome.panel)
        }
    }

    @ViewBuilder private var bottomToolWindow: some View {
        if bottomToolExpanded {
            floatingPane(
                Group {
                    switch bottomTool {
                    case .console:
                        TerminalTool(model: model, terminals: model.terminals, onHide: { withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded = false } })
                    case .processes:
                        ProcessTool(model: model, onHide: { withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded = false } })
                    case .services:
                        ServicesTool(model: model, onHide: { withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded = false } })
                    case .gitTree:
                        GitHistoryPanel(model: model, externalRefresh: gitHistoryRevision, showConsole: $showGitOperations, onHide: { withAnimation(.easeInOut(duration: 0.18)) { bottomToolExpanded = false } })
                    }
                }
                .background(WorkbenchChrome.panel)
            )
            .transition(.move(edge: .bottom).combined(with: .opacity))
        } else { Color.clear.frame(height: 0).transition(.opacity) }
    }

    private var content: some View {
        VStack(spacing: 0) {
            editorTabs
            if showEditorSearch && showEditorReplace && model.shouldUseInlineEditor {
                editorReplaceBar
            }
            if model.externalConflictPath == model.selectedFile, !model.selectedFile.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text(Copy.t("检测到该文件已在外部被修改，自动保存已暂停以防止覆盖。", "This file changed externally; auto-save paused to prevent overwriting.", language: model.language))
                        .font(.system(size: 11))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Button(Copy.t("重新加载外部版本", "Reload from Disk", language: model.language)) {
                        model.reloadExternalFile()
                    }
                    .controlSize(.small)
                    Button(Copy.t("用我的修改覆盖", "Overwrite Disk", language: model.language)) {
                        model.overwriteExternalFile()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.orange.opacity(0.25)).frame(height: 1)
                }
            }
            if model.selectedProjectID == nil {
                EmptyWorkspaceView(model: model)
            } else if let document = model.conflictDocument {
                GitConflictEditor(model: model, document: document).id(document.id)
            } else if !model.diffContent.isEmpty {
                GitDiffWorkspace(model: model)
            } else if model.shouldUseInlineEditor {
                let currentFilePath = model.selectedFile
                let resolvedLang = FileLanguageResolver.resolve(path: currentFilePath)
                let inlineEditor = CodeEditorSurface(
                    file: currentFilePath,
                    text: Binding(
                        get: { model.editorDraft },
                        set: { model.updateEditorDraft($0, forFile: currentFilePath) }
                    ),
                    fontSize: model.editorFontSize,
                    language: resolvedLang,
                    search: editorSearch,
                    navigation: editorNavigation?.file == model.selectedFile ? editorNavigation : nil,
                    goToLine: model.pendingLineTarget?.file == currentFilePath ? model.pendingLineTarget : nil,
                    undoableReplace: (model.pendingExternalReplace?.file == currentFilePath ? model.pendingExternalReplace : nil)
                        ?? (pendingUndoableReplace?.file == currentFilePath ? pendingUndoableReplace : nil),
                    onTextChange: { _ in },
                    onSave: { _ = model.flushAutoSave() },
                    onCursorChange: { line, column in
                        if editorCursorLine != line { editorCursorLine = line }
                        if editorCursorColumn != column { editorCursorColumn = column }
                    }
                )
                if FileLanguageResolver.isMarkdown(path: model.selectedFile) {
                    switch markdownViewMode {
                    case .source:
                        inlineEditor
                    case .preview:
                        MarkdownPreviewView(markdown: model.editorDraft, fontSize: model.editorFontSize, language: model.language)
                    case .split:
                        WorkbenchSplit("editor.markdown.split", axis: .vertical, initial: 440, minimum: 220, otherMinimum: 220) {
                            inlineEditor
                        } second: {
                            MarkdownPreviewView(markdown: model.editorDraft, fontSize: model.editorFontSize, language: model.language)
                        }
                    }
                } else if FileLanguageResolver.isTabular(path: model.selectedFile) && structuredPreviewActive {
                    TabularFilePreviewView(
                        text: model.editorDraft,
                        isTSV: resolvedLang == "tsv",
                        language: model.language
                    )
                } else if FileLanguageResolver.isSVG(path: model.selectedFile) && structuredPreviewActive {
                    ImageFilePreviewView(path: model.selectedFile, language: model.language)
                } else {
                    inlineEditor
                }
            } else if model.selectedFile.isEmpty {
                emptyEditorState
            } else {
                CodePreview(file: model.selectedFile, content: model.fileContent, search: editorSearch, appLanguage: model.language, fontSize: model.editorFontSize, document: model.filePreviewDocument, navigation: editorNavigation, onPrepared: { previewSnapshot = $0 })
            }
        }.frame(maxWidth: .infinity).background(WorkbenchChrome.editor)
    }

    private var editorTabs: some View {
        let tabs: [String] = {
            var list = model.openFiles
            if !model.selectedFile.isEmpty && !list.contains(model.selectedFile) {
                list.append(model.selectedFile)
            }
            return list
        }()
        return HStack(spacing: 0) {
            if tabs.isEmpty {
                HStack(spacing: 7) {
                    Image(systemName: "doc")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text(Copy.t("未打开文件", "No file open", language: model.language))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(height: WorkbenchChrome.rowHeight)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(tabs, id: \.self) { path in
                            let isActive = path == model.selectedFile
                            let isDirty = isActive && model.hasUnsavedEdits
                            let fileName = URL(fileURLWithPath: path).lastPathComponent
                            let relPath = relativeDisplayPath(for: path)
                            let tabIdx = tabs.firstIndex(of: path) ?? 0
                            EditorFileTab(
                                fileName: fileName,
                                relPath: relPath,
                                iconName: fileIcon(for: path),
                                iconColor: fileIconColor(for: path),
                                isActive: isActive,
                                isDirty: isDirty,
                                canCloseOthers: tabs.count > 1,
                                canCloseRight: tabIdx + 1 < tabs.count,
                                language: model.language,
                                onSelect: { if !isActive { model.openFilePath(path) } },
                                onClose: { model.closeOpenFile(path) },
                                onCloseOthers: { model.closeOtherOpenFiles(keeping: path) },
                                onCloseRight: { model.closeOpenFilesToRight(of: path) },
                                onCloseAll: { model.closeAllOpenFiles() },
                                onCopyRelativePath: {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(relPath, forType: .string)
                                },
                                onCopyFullPath: {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(path, forType: .string)
                                },
                                onReveal: {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                                }
                            )
                            .opacity(draggingFilePath == path ? 0.45 : 1)
                            .onDrag {
                                draggingFilePath = path
                                return NSItemProvider(object: path as NSString)
                            }
                            .onDrop(of: [.text], delegate: FileTabDropDelegate(
                                targetPath: path,
                                draggingPath: $draggingFilePath,
                                onMove: { from, to in
                                    withAnimation(.easeInOut(duration: 0.16)) {
                                        model.moveOpenFile(from: from, to: to)
                                    }
                                }
                            ))
                        }
                    }
                    .padding(.horizontal, 5)
                }
            }
            Spacer(minLength: 8)
            if model.shouldUseInlineEditor && model.diffContent.isEmpty && !model.selectedFile.isEmpty {
                if FileLanguageResolver.isMarkdown(path: model.selectedFile) {
                    HStack(spacing: 1) {
                        richModePill(Copy.t("源码", "Source", language: model.language), active: markdownViewMode == .source) { markdownViewMode = .source }
                        richModePill(Copy.t("分屏", "Split", language: model.language), active: markdownViewMode == .split) { markdownViewMode = .split }
                        richModePill(Copy.t("预览", "Preview", language: model.language), active: markdownViewMode == .preview) { markdownViewMode = .preview }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.trailing, 4)
                } else if FileLanguageResolver.isTabular(path: model.selectedFile) || FileLanguageResolver.isSVG(path: model.selectedFile) {
                    HStack(spacing: 1) {
                        richModePill(Copy.t("源码", "Source", language: model.language), active: !structuredPreviewActive) { structuredPreviewActive = false }
                        richModePill(Copy.t("预览", "Preview", language: model.language), active: structuredPreviewActive) { structuredPreviewActive = true }
                    }
                    .padding(2)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.trailing, 4)
                }
            }
            if showEditorSearch && canSearchPreview {
                let searchTextSource: String? = model.shouldUseInlineEditor ? model.editorDraft : (model.filePreviewDocument?.kind == .empty ? "" : searchableDocument?.text)
                let canNavigate = model.shouldUseInlineEditor || searchableDocument != nil
                HStack(spacing: 4) {
                    TextField(Copy.t("搜索当前文件", "Find in file", language: model.language), text: $editorSearch)
                        .textFieldStyle(.plain).font(.system(size: 11))
                        .frame(minWidth: 80, idealWidth: 140, maxWidth: 170)
                        .focused($editorSearchFocused)
                        .onAppear { DispatchQueue.main.async { editorSearchFocused = true } }
                        .onExitCommand { closeEditorSearch() }
                        .onSubmit { navigateSearch(.next) }
                    if !editorSearch.isEmpty {
                        FileSearchCount(content: searchTextSource, query: editorSearch, language: model.language)
                        Button { navigateSearch(.previous) } label: { Image(systemName: "chevron.up").font(.system(size: 9.5)) }
                            .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
                            .accessibilityLabel(Copy.t("上一个匹配", "Previous match", language: model.language))
                            .help(Copy.t("上一个匹配 ⇧⌘G", "Previous match ⇧⌘G", language: model.language))
                            .keyboardShortcut("g", modifiers: [.command, .shift])
                            .disabled(!canNavigate)
                        Button { navigateSearch(.next) } label: { Image(systemName: "chevron.down").font(.system(size: 9.5)) }
                            .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
                            .accessibilityLabel(Copy.t("下一个匹配", "Next match", language: model.language))
                            .help(Copy.t("下一个匹配 ⌘G", "Next match ⌘G", language: model.language))
                            .keyboardShortcut("g", modifiers: .command)
                            .disabled(!canNavigate)
                    }
                    if model.shouldUseInlineEditor {
                        Button {
                            showEditorReplace.toggle()
                            editorReplaceStatus = nil
                            if showEditorReplace { DispatchQueue.main.async { editorReplaceFocused = true } }
                        } label: {
                            Image(systemName: "arrow.2.squarepath")
                                .font(.system(size: 9.5))
                                .foregroundStyle(showEditorReplace ? Color.accentColor : .secondary)
                        }
                        .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
                        .help(Copy.t("切换替换栏 ⌥⌘F", "Toggle Replace ⌥⌘F", language: model.language))
                    }
                    Button(action: closeEditorSearch) { Image(systemName: "xmark").font(.system(size: 8.5)) }
                        .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
                        .accessibilityLabel(Copy.t("关闭搜索", "Close search", language: model.language))
                }
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(editorSearchFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 0.75)
                )
                .padding(.trailing, 4)
            }
            Button {
                guard canSearchPreview else { return }
                if let seed = EditorTextView.activeSelectedSearchSeed() {
                    editorSearch = seed
                }
                if showEditorSearch { editorSearchFocused = true } else { showEditorSearch = true }
            } label: { Image(systemName: "magnifyingglass").font(.system(size: 11)) }
                .buttonStyle(WorkbenchIconButtonStyle())
                .padding(.trailing, 8)
                .accessibilityLabel(Copy.t("搜索当前文件", "Find in file", language: model.language))
                .help(Copy.t("搜索当前文件 ⌘F", "Find in file ⌘F", language: model.language))
                .keyboardShortcut("f", modifiers: .command)
                .disabled(!canSearchPreview)
        }
        .frame(height: WorkbenchChrome.rowHeight)
        .background(WorkbenchChrome.raised)
        .overlay(alignment: .bottom) {
            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
        }
    }

    private func relativeDisplayPath(for filePath: String) -> String {
        guard let project = model.selectedProject else { return URL(fileURLWithPath: filePath).lastPathComponent }
        let root = URL(fileURLWithPath: project.path).path
        let path = URL(fileURLWithPath: filePath).path
        if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func navigateSearch(_ direction: FileSearchNavigation.Direction) {
        guard (model.shouldUseInlineEditor || searchableDocument != nil), !editorSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        editorNavigation = FileSearchNavigation(file: model.selectedFile, direction: direction)
    }

    private var editorReplaceBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.2.squarepath")
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            TextField(Copy.t("替换为…", "Replace with…", language: model.language), text: $editorReplaceText)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .frame(minWidth: 120, idealWidth: 200, maxWidth: 260)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(editorReplaceFocused ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.10), lineWidth: 0.75)
                )
                .focused($editorReplaceFocused)
                .onExitCommand { closeEditorSearch() }
                .onSubmit { performReplaceNext() }

            Toggle(isOn: $editorReplaceCaseSensitive) {
                Text("Aa").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            }
            .toggleStyle(.button)
            .controlSize(.mini)
            .help(Copy.t("区分大小写", "Match Case", language: model.language))

            Button(Copy.t("替换", "Replace", language: model.language)) { performReplaceNext() }
                .controlSize(.small)
                .disabled(editorSearch.isEmpty)

            Button(Copy.t("全部替换", "Replace All", language: model.language)) { performReplaceAll() }
                .controlSize(.small)
                .disabled(editorSearch.isEmpty)

            if let editorReplaceStatus {
                Text(editorReplaceStatus)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showEditorReplace = false
                editorReplaceStatus = nil
            } label: {
                Image(systemName: "xmark").font(.system(size: 8.5))
            }
            .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
            .help(Copy.t("隐藏替换栏", "Hide Replace", language: model.language))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(WorkbenchChrome.panel)
        .overlay(alignment: .bottom) {
            Rectangle().fill(WorkbenchChrome.quietSeparator).frame(height: 1)
        }
    }

    private func performReplaceNext() {
        guard !editorSearch.isEmpty, model.shouldUseInlineEditor else { return }
        let file = model.selectedFile
        let res = EditorReplaceEngine.replaceNext(
            in: model.editorDraft,
            query: editorSearch,
            replacement: editorReplaceText,
            caseSensitive: editorReplaceCaseSensitive
        )
        if res.replaced {
            pendingUndoableReplace = EditorUndoableReplace(file: file, newText: res.updated)
            editorReplaceStatus = Copy.t("已替换 1 处（⌘Z 可撤销）", "Replaced 1 (⌘Z to undo)", language: model.language)
        } else {
            editorReplaceStatus = Copy.t("未找到匹配项", "No match found", language: model.language)
        }
    }

    private func performReplaceAll() {
        guard !editorSearch.isEmpty, model.shouldUseInlineEditor else { return }
        let file = model.selectedFile
        let res = EditorReplaceEngine.replaceAll(
            in: model.editorDraft,
            query: editorSearch,
            replacement: editorReplaceText,
            caseSensitive: editorReplaceCaseSensitive
        )
        if res.count > 0 {
            pendingUndoableReplace = EditorUndoableReplace(file: file, newText: res.updated)
            editorReplaceStatus = Copy.t("已替换 \(res.count) 处（⌘Z 可撤销）", "Replaced \(res.count) (⌘Z to undo)", language: model.language)
        } else {
            editorReplaceStatus = Copy.t("未找到匹配项", "No match found", language: model.language)
        }
    }

    private func closeEditorSearch() {
        editorNavigation = nil
        showEditorSearch = false
        showEditorReplace = false
        editorReplaceStatus = nil
        editorSearch = ""
        editorSearchFocused = false
        editorReplaceFocused = false
    }

    private var displayFileName: String {
        guard let project = model.selectedProject else { return URL(fileURLWithPath: model.selectedFile).lastPathComponent }
        let root = URL(fileURLWithPath: project.path).path
        let path = URL(fileURLWithPath: model.selectedFile).path
        if path.hasPrefix(root + "/") { return String(path.dropFirst(root.count + 1)) }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func fileIcon(for path: String) -> String {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "swift": return "swift"
        case "js", "mjs", "cjs", "ts", "tsx", "jsx", "vue", "svelte": return "curlybraces"
        case "json", "jsonc", "yaml", "yml", "toml": return "curlybraces.square"
        case "xml", "html", "xhtml", "svg", "plist": return "chevron.left.forwardslash.chevron.right"
        case "css", "scss", "less": return "paintbrush"
        case "md", "markdown": return "doc.richtext"
        case "sh", "bash", "zsh": return "terminal"
        default: return "doc.text"
        }
    }

    private func fileIconColor(for path: String) -> Color {
        switch URL(fileURLWithPath: path).pathExtension.lowercased() {
        case "swift": return .orange
        case "ts", "tsx": return .blue
        case "js", "mjs", "cjs", "jsx": return .yellow
        case "vue": return .green
        case "java", "kt", "kts": return .red
        case "py": return .teal
        case "json", "jsonc", "yaml", "yml", "toml": return .purple
        case "css", "scss", "less": return .indigo
        case "html", "xml", "svg": return .orange
        case "sql": return .cyan
        default: return .accentColor
        }
    }

    private var statusBar: some View {
        HStack(spacing: 10) {
            if !model.selectedFile.isEmpty {
                if model.shouldUseInlineEditor || model.filePreviewDocument?.kind == .text {
                    Text(model.filePreviewDocument?.encoding.rawValue ?? "UTF-8")
                    if !fileLanguageLabel.isEmpty {
                        Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                        Text(fileLanguageLabel)
                    }
                } else if !fileLanguageLabel.isEmpty {
                    Text(fileLanguageLabel)
                }
                if model.shouldUseInlineEditor && model.diffContent.isEmpty {
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                    Text(EditorIndentStyle.detect(
                        text: model.fileContent,
                        language: FileLanguageResolver.resolve(path: model.selectedFile)
                    ).statusLabel)
                }
            }
            if let activeOp = model.activeGitOperationTitle {
                if !model.selectedFile.isEmpty {
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                }
                HStack(spacing: 6) {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 68)
                    Text(Copy.t("正在\(activeOp)…", "\(activeOp)…", language: model.language))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .help(Copy.t("正在执行 Git 操作：\(activeOp)", "Running Git task: \(activeOp)", language: model.language))
            } else if let banner = model.gitFeedbackBanner {
                if !model.selectedFile.isEmpty {
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                }
                Button {
                    if banner.hasIncoming {
                        model.gitAction(.pull)
                    } else {
                        showGitOperations = true
                        revealBottomTool(.gitTree)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: banner.hasIncoming ? "arrow.down.left.circle.fill" : "checkmark.circle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(banner.hasIncoming ? Color.orange : Color.green)
                        Text(banner.message)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background((banner.hasIncoming ? Color.orange : Color.green).opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(banner.hasIncoming
                      ? Copy.t("点击拉取远程更新 (⌘T)", "Click to pull remote updates (⌘T)", language: model.language)
                      : Copy.t("点击查看 Git 控制台", "Click to open Git console", language: model.language))
            } else if !model.gitLastResult.isEmpty {
                if !model.selectedFile.isEmpty {
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                }
                Button {
                    showGitOperations = true
                    revealBottomTool(.gitTree)
                } label: {
                    Text(model.gitLastResult)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 360, alignment: .leading)
                }
                .buttonStyle(.plain)
                .help(model.selectedGitConsoleEntry?.output ?? model.gitLastResult)
            }
            Spacer(minLength: 8)
            if let notice = model.autoSaveNotice {
                Text(notice)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
            }
            if !model.selectedFile.isEmpty {
                if model.diffContent.isEmpty && model.shouldUseInlineEditor {
                    Button {
                        model.showGoToLineSheet = true
                    } label: {
                        Text("Ln \(editorCursorLine), Col \(editorCursorColumn)")
                            .monospacedDigit()
                    }
                    .buttonStyle(.plain)
                    .help(Copy.t("跳转到行号 ⌘L", "Go to Line ⌘L", language: model.language))
                    Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
                }
                Text(model.diffContent.isEmpty ? (model.shouldUseInlineEditor || searchableDocument != nil || model.filePreviewDocument?.kind == .empty ? Copy.t("\(fileLineCount) 行", "\(fileLineCount) lines", language: model.language) : "—") : Copy.t("差异", "Diff", language: model.language))
                    .monospacedDigit()
                Rectangle().fill(WorkbenchChrome.quietSeparator).frame(width: 1, height: 10)
            }
            Button { model.showCommandPalette = true } label: {
                HStack(spacing: 4) {
                    WorkbenchKeycap(text: "⌘K")
                    Text(Copy.t("命令面板", "Command palette", language: model.language))
                }
            }
            .buttonStyle(.plain)
            .help(Copy.t("打开命令面板 ⌘K", "Open command palette ⌘K", language: model.language))

            if model.selectedProjectID != nil {
                Button { model.runSelectedConfiguration() } label: {
                    HStack(spacing: 4) {
                        WorkbenchKeycap(text: "⌘R")
                        Text(Copy.t("运行", "Run", language: model.language))
                    }
                }
                .buttonStyle(.plain)
                .help(Copy.t("运行当前配置 ⌘R", "Run current configuration ⌘R", language: model.language))
            }
        }
        .font(.system(size: 10))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(WorkbenchChrome.canvas)
    }

    private var emptyEditorState: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.text")
                .font(.system(size: 32, weight: .ultraLight))
                .foregroundStyle(.tertiary)
            Text(Copy.t("从左侧选择文件开始编辑", "Select a file from the navigator to start editing", language: model.language))
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
            VStack(spacing: 8) {
                emptyShortcutRow("⌘P", Copy.t("快速打开文件", "Go to File", language: model.language))
                emptyShortcutRow("⌘K", Copy.t("命令面板", "Command Palette", language: model.language))
                emptyShortcutRow("⌘0", Copy.t("Git 提交更改", "Git Commit Changes", language: model.language))
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WorkbenchChrome.editor)
    }

    private func emptyShortcutRow(_ key: String, _ title: String) -> some View {
        HStack(spacing: 10) {
            WorkbenchKeycap(text: key)
                .frame(width: 34, alignment: .trailing)
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .frame(width: 120, alignment: .leading)
        }
    }

    private func richModePill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 10.5, weight: active ? .medium : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .padding(.horizontal, 7)
                .frame(height: 18)
                .background(active ? WorkbenchChrome.activeTabSurface : Color.clear, in: RoundedRectangle(cornerRadius: 5.5, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var fileLanguageLabel: String {
        guard !model.selectedFile.isEmpty else { return "" }
        switch FileLanguageResolver.resolve(path: model.selectedFile) {
        case "swift": return "Swift"
        case "js", "mjs", "cjs": return "JavaScript"
        case "ts", "tsx": return "TypeScript"
        case "jsx": return "JSX"
        case "py": return "Python"
        case "go": return "Go"
        case "rs": return "Rust"
        case "java": return "Java"
        case "php": return "PHP"
        case "json", "jsonc": return "JSON"
        case "yaml", "yml": return "YAML"
        case "md": return "Markdown"
        case "sh", "bash", "zsh": return "Shell"
        case "sql": return "SQL"
        case "xml", "plist": return "XML"
        case "html", "xhtml": return "HTML"
        case "css": return "CSS"
        case "scss": return "SCSS"
        case "less": return "Less"
        case "vue": return "Vue"
        case "kt", "kts": return "Kotlin"
        case "toml": return "TOML"
        case "markdown", "mdown", "mkd": return "Markdown"
        case "svg": return "SVG"
        case "svelte": return "Svelte"
        case "csv": return "CSV"
        case "tsv": return "TSV"
        case "pdf": return "PDF"
        case "dockerfile": return "Dockerfile"
        case "makefile": return "Makefile"
        case "gitignore": return "Gitignore"
        case "env": return "Env"
        case "properties", "conf", "ini": return "Config"
        default: return URL(fileURLWithPath: model.selectedFile).pathExtension.uppercased()
        }
    }


}

struct ProjectTab: View {
    let project: Project
    let active: Bool
    var isDragging: Bool = false
    var isDetaching: Bool = false
    var showTrailingDivider: Bool = false
    var canDetach: Bool = false
    let language: AppLanguage
    let onSelect: () -> Void
    let onClose: () -> Void
    let onReveal: () -> Void
    var onDetach: (() -> Void)? = nil
    @State private var hovering = false

    var body: some View {
        ZStack {
            HStack(spacing: 6) {
                Image(systemName: project.isRunning ? "circle.fill" : "folder")
                    .font(.system(size: 11))
                    .foregroundStyle(project.isRunning ? .green : (active ? Color.accentColor : Color.secondary))
                Text(project.name)
                    .font(.system(size: 11, weight: active ? .medium : .regular))
                    .foregroundStyle(active ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 26)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
            .accessibilityLabel(project.name)
            .accessibilityValue(active ? Copy.t("当前项目", "Selected project", language: language) : Copy.t("项目标签", "Project tab", language: language))
            .accessibilityHint(Copy.t("点击切换，左右拖动排序，向下拖出可拆为独立窗口", "Click to switch, drag horizontally to reorder, drag out to detach window", language: language))

            HStack {
                Spacer(minLength: 0)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8.5, weight: .medium))
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 18, cornerRadius: 4))
                .opacity((hovering || active) && !isDragging ? 1 : 0)
                .help(Copy.t("关闭项目", "Close project", language: language))
                .accessibilityLabel(Copy.t("关闭项目 ", "Close project ", language: language) + project.name)
                .padding(.trailing, 5)
            }
        }
        .frame(height: 28)
        .background(
            isDetaching
                ? Color.accentColor.opacity(0.16)
                : (active || isDragging ? WorkbenchChrome.activeTabSurface : (hovering ? Color.primary.opacity(0.05) : .clear)),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay {
            if isDetaching {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1)
            } else if active || isDragging {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
            }
        }
        .shadow(color: isDragging ? .black.opacity(0.16) : (active ? .black.opacity(0.04) : .clear), radius: isDragging ? 5 : 1.5, y: isDragging ? 2 : 0.5)
        .overlay(alignment: .trailing) {
            if showTrailingDivider && !hovering {
                Rectangle()
                    .fill(WorkbenchChrome.quietSeparator)
                    .frame(width: 1, height: 14)
                    .offset(x: 2)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture { onSelect() }
        .help(project.path)
        .contextMenu {
            if canDetach, let onDetach {
                Button(Copy.t("移到独立窗口", "Move to New Window", language: language), action: onDetach)
                Divider()
            }
            Button(Copy.t("在 Finder 中显示", "Reveal in Finder", language: language), action: onReveal)
            Divider()
            Button(Copy.t("关闭项目", "Close Project", language: language), action: onClose)
        }
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: active)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct FileTabDropDelegate: DropDelegate {
    let targetPath: String
    @Binding var draggingPath: String?
    let onMove: (String, String) -> Void

    func dropEntered(info: DropInfo) {
        guard let sourcePath = draggingPath, sourcePath != targetPath else { return }
        onMove(sourcePath, targetPath)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingPath = nil
        return true
    }
}

struct WorkbenchToolTab: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: selected ? .medium : .regular))
                .padding(.horizontal, 8)
                .frame(height: 22)
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Color.primary : (hovering ? Color.primary.opacity(0.85) : Color.secondary))
        .background(
            selected ? WorkbenchChrome.selectedSurface : (hovering ? Color.primary.opacity(0.055) : .clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(WorkbenchChrome.selectedBorder.opacity(0.75), lineWidth: 0.5)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.12), value: selected)
    }
}

struct EditorFileTab: View {
    let fileName: String
    let relPath: String
    let iconName: String
    let iconColor: Color
    let isActive: Bool
    let isDirty: Bool
    let canCloseOthers: Bool
    let canCloseRight: Bool
    let language: AppLanguage
    let onSelect: () -> Void
    let onClose: () -> Void
    let onCloseOthers: () -> Void
    let onCloseRight: () -> Void
    let onCloseAll: () -> Void
    let onCopyRelativePath: () -> Void
    let onCopyFullPath: () -> Void
    let onReveal: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: iconName)
                .font(.system(size: 11))
                .foregroundStyle(isActive ? iconColor : iconColor.opacity(0.68))
                .accessibilityHidden(true)
            Text(fileName)
                .font(.system(size: 11, weight: isActive ? .medium : .regular))
                .foregroundStyle(isActive ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            ZStack {
                if isDirty && !hovering {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .help(Copy.t("有未保存的修改", "Unsaved changes", language: language))
                } else {
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.system(size: 8.5, weight: .medium))
                    }
                    .buttonStyle(WorkbenchIconButtonStyle(size: 16, cornerRadius: 4))
                    .opacity(hovering || isActive ? 1 : 0)
                    .accessibilityLabel(Copy.t("关闭文件", "Close file", language: language))
                    .help(Copy.t("关闭文件 ⌘W", "Close file ⌘W", language: language))
                }
            }
            .frame(width: 16, height: 16)
        }
        .padding(.leading, 9)
        .padding(.trailing, 5)
        .frame(height: 22)
        .background(
            isActive ? WorkbenchChrome.editor : (hovering ? Color.primary.opacity(0.055) : Color.clear),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay {
            if isActive {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
            }
        }
        .shadow(color: isActive ? .black.opacity(0.035) : .clear, radius: 1, y: 0.5)
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .onTapGesture(perform: onSelect)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .animation(.easeOut(duration: 0.12), value: isActive)
        .help(relPath)
        .contextMenu {
            Button(Copy.t("复制相对路径", "Copy Relative Path", language: language), action: onCopyRelativePath)
            Button(Copy.t("复制完整路径", "Copy Full Path", language: language), action: onCopyFullPath)
            Button(Copy.t("在 Finder 中显示", "Reveal in Finder", language: language), action: onReveal)
            Divider()
            Button(Copy.t("关闭", "Close", language: language), action: onClose)
            Button(Copy.t("关闭其他标签", "Close Other Tabs", language: language), action: onCloseOthers)
                .disabled(!canCloseOthers)
            Button(Copy.t("关闭右侧标签", "Close Tabs to the Right", language: language), action: onCloseRight)
                .disabled(!canCloseRight)
            Button(Copy.t("关闭全部标签", "Close All Tabs", language: language), action: onCloseAll)
        }
    }
}

struct RailButtonStyle: ButtonStyle {
    let active: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 28, height: 28)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .foregroundStyle(active ? Color.accentColor : Color.primary.opacity(hovering ? 0.88 : 0.55))
            .background(active ? Color.accentColor.opacity(0.13) : hovering ? Color.primary.opacity(0.055) : .clear,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(isEnabled ? (configuration.isPressed ? 0.65 : 1) : 0.32)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
            .animation(.easeOut(duration: 0.12), value: active)
    }
}
