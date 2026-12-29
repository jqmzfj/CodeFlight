import SwiftUI
import AppKit

struct WorkbenchCommands: Commands {
    @ObservedObject var model: WorkbenchModel
    var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button(Copy.t("退出 CodeFlight", "Quit CodeFlight", language: model.language)) { model.requestApplicationQuit() }
                .keyboardShortcut("q", modifiers: .command)
        }
        CommandGroup(replacing: .appSettings) {
            Button(Copy.t("设置…", "Settings…", language: model.language)) { model.showSettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .undoRedo) {
            Button(Copy.t("撤销", "Undo", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.undo(_:)), to: nil, from: nil)
            }.keyboardShortcut("z", modifiers: .command)
            Button(Copy.t("重做", "Redo", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.redo(_:)), to: nil, from: nil)
            }.keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .newItem) {
            Button(Copy.t("打开项目…", "Open Project…", language: model.language)) { model.addProject() }.keyboardShortcut("o", modifiers: .command)
            Menu(Copy.t("最近打开的项目", "Open Recent", language: model.language)) {
                if model.recentProjects.isEmpty {
                    Text(Copy.t("暂无最近项目", "No Recent Projects", language: model.language))
                } else {
                    ForEach(model.recentProjects.prefix(15)) { item in
                        Button("\(item.pinned ? "★ " : "")\(item.name)  —  \(item.displayPath)") {
                            model.openRecentProject(item)
                        }
                    }
                    Divider()
                    Button(Copy.t("清空未固定记录", "Clear Unpinned Recents", language: model.language)) {
                        for item in model.recentProjects where !item.pinned {
                            model.removeRecentProject(path: item.path)
                        }
                    }
                }
            }
            Button(Copy.t("克隆仓库…", "Clone Repository…", language: model.language)) { model.showCloneSheet = true }
            Button(Copy.t("关闭当前文件", "Close File", language: model.language)) { model.closeOpenFile(model.selectedFile) }.keyboardShortcut("w", modifiers: .command).disabled(model.selectedFile.isEmpty)
            Button(Copy.t("保存文件", "Save File", language: model.language)) { _ = model.flushAutoSave() }.keyboardShortcut("s", modifiers: .command).disabled(!model.hasUnsavedEdits)
            Button(Copy.t("关闭当前项目", "Close Project", language: model.language)) { if let id = model.selectedProjectID { model.closeProject(id) } }.keyboardShortcut("w", modifiers: [.command, .shift]).disabled(model.selectedProjectID == nil)
        }
        CommandMenu(Copy.t("工作台", "Workbench", language: model.language)) {
            Button(Copy.t("命令面板", "Command Palette", language: model.language)) { model.showCommandPalette = true }.keyboardShortcut("k", modifiers: [.command])
            Button(Copy.t("项目导航", "Project Navigator", language: model.language)) { model.fileNavigatorFocusRequest = UUID() }
                .keyboardShortcut("1", modifiers: .command)
            Button(Copy.t("Git 更改", "Git Changes", language: model.language)) { model.gitNavigatorFocusRequest = UUID() }
                .keyboardShortcut("0", modifiers: .command)
            Button(Copy.t("快速打开文件", "Go to File", language: model.language)) { model.fileSearchFocusRequest = UUID() }
                .keyboardShortcut("p", modifiers: .command)
            Button(Copy.t("项目内全局搜索…", "Find in Files…", language: model.language)) { model.showProjectTextSearch = true }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(model.selectedProjectID == nil)
            Button(Copy.t("聚焦终端", "Focus Terminal", language: model.language)) { model.focusTerminal() }
                .keyboardShortcut("2", modifiers: .command).disabled(model.selectedProjectID == nil)
            Button(Copy.t("新建终端会话", "New Terminal Session", language: model.language)) { model.focusTerminal(newSession: true) }
                .keyboardShortcut("t", modifiers: [.command, .option]).disabled(model.selectedProjectID == nil)
            Button(Copy.t("运行进程", "Processes", language: model.language)) { model.focusBottomTool(.processes) }
                .keyboardShortcut("4", modifiers: .command).disabled(model.selectedProjectID == nil)
            Button(Copy.t("服务与 Docker", "Services & Docker", language: model.language)) { model.focusBottomTool(.services) }
                .keyboardShortcut("8", modifiers: .command).disabled(model.selectedProjectID == nil)
            Button(Copy.t("Git 树", "Git Tree", language: model.language)) { model.focusBottomTool(.gitTree) }
                .keyboardShortcut("9", modifiers: .command).disabled(model.selectedProjectID == nil)
            Button(Copy.t("显示／隐藏底部工具窗口", "Show/Hide Tool Window", language: model.language)) { model.toggleBottomTool() }
                .keyboardShortcut("j", modifiers: .command).disabled(model.selectedProjectID == nil)
            Divider()
            if !model.projects.isEmpty {
                Divider()
                ForEach(Array(model.projects.prefix(9).enumerated()), id: \.element.id) { index, project in
                    Button(Copy.t("切换到项目 \(index + 1)：\(project.name)", "Switch to Project \(index + 1): \(project.name)", language: model.language)) { model.selectProject(project) }
                        .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                }
                Button(Copy.t("下一个项目", "Next Project", language: model.language)) { model.selectAdjacentProject(offset: 1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button(Copy.t("上一个项目", "Previous Project", language: model.language)) { model.selectAdjacentProject(offset: -1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            }
            Divider()
            Button(Copy.t("运行／重新运行", "Run / Rerun", language: model.language)) { model.runSelectedConfiguration() }.keyboardShortcut("r", modifiers: [.command]).disabled(model.selectedProjectID == nil)
            Button(Copy.t("停止当前项目进程", "Stop project processes", language: model.language)) { model.stopCommand() }.keyboardShortcut(".", modifiers: [.command]).disabled(model.selectedProject?.isRunning != true)
            Divider()
            Menu(Copy.t("主题", "Theme", language: model.language)) {
                Button {
                    model.theme = .system
                    model.persistPreferences()
                } label: {
                    themeMenuLabel(Copy.t("跟随系统", "System", language: model.language), selected: model.theme == .system)
                }
                Button {
                    model.theme = .light
                    model.persistPreferences()
                } label: {
                    themeMenuLabel(Copy.t("浅色", "Light", language: model.language), selected: model.theme == .light)
                }
                Button {
                    model.theme = .dark
                    model.persistPreferences()
                } label: {
                    themeMenuLabel(Copy.t("深色", "Dark", language: model.language), selected: model.theme == .dark)
                }
                Divider()
                Button(Copy.t("切换浅色／深色", "Toggle Light / Dark", language: model.language)) {
                    model.theme = model.theme == .dark ? .light : .dark
                    model.persistPreferences()
                }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
        CommandMenu("Git") {
            Button(Copy.t("提交更改", "Commit Changes", language: model.language)) { model.gitNavigatorFocusRequest = UUID() }
                .disabled(model.selectedProjectID == nil)
            Button(Copy.t("更新项目 (Pull)", "Update Project (Pull)", language: model.language)) { model.gitAction(.pull) }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy)
            Button(Copy.t("拉取指定分支 (Pull)…", "Pull from Branch…", language: model.language)) { model.gitSyncKind = .pull }
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy)
            Button(Copy.t("推送 (Push)…", "Push…", language: model.language)) { model.gitAction(.push) }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy)
            Button(Copy.t("提取远程更新 (Fetch)", "Fetch", language: model.language)) { model.gitAction(.fetch) }
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy)
            Divider()
            Button(Copy.t("分支与仓库操作…", "Branches & VCS Operations…", language: model.language)) { model.branchPopoverToggleRequest = UUID() }
                .keyboardShortcut("v", modifiers: .control)
                .disabled(model.selectedProjectID == nil)
            Button(Copy.t("回滚当前文件更改…", "Rollback Current File…", language: model.language)) { model.rollbackCurrentFile() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy || model.selectedFile.isEmpty)
            Button(Copy.t("撤回最近一次提交…", "Undo Last Commit…", language: model.language)) { model.undoLastCommit() }
                .disabled(model.selectedProjectID == nil || !model.isGitRepository || model.isGitBusy || model.gitCommits.isEmpty || model.gitOperationState != nil)
            Divider()
            Button(Copy.t("打开 Git 日志", "Show Git Log", language: model.language)) { model.focusBottomTool(.gitTree) }
                .disabled(model.selectedProjectID == nil)
        }
        CommandGroup(after: .windowArrangement) {
            Divider()
            Button(Copy.t("将当前项目移到独立窗口", "Move Project to New Window", language: model.language)) {
                if let project = model.selectedProject {
                    ProjectWindowManager.shared.detach(project: project, from: model)
                }
            }
            .disabled(model.projects.count <= 1 || model.selectedProject == nil)
            Button(Copy.t("合并所有窗口", "Merge All Windows", language: model.language)) {
                _ = ProjectWindowManager.shared.mergeAllWindows()
            }
        }
        CommandMenu(Copy.t("编辑器", "Editor", language: model.language)) {
            Button(Copy.t("切换行注释 (⌘/)", "Toggle Line Comment (⌘/)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.toggleLineCommentAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("向下复制当前行 / 选区 (⌘D)", "Duplicate Line or Selection (⌘D)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.duplicateLineAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("删除当前行 (⌘⌫)", "Delete Line (⌘⌫)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.deleteCurrentLinesAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("在下方另起新行 (⇧↵)", "Open Line Below (⇧↵)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.openLineBelowAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("在上方另起新行 (⌥⌘↵)", "Open Line Above (⌥⌘↵)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.openLineAboveAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("上移当前行 (⌥⇧↑)", "Move Line Up (⌥⇧↑)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.moveLinesUpAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("下移当前行 (⌥⇧↓)", "Move Line Down (⌥⇧↓)", language: model.language)) {
                NSApp.sendAction(#selector(EditorTextView.moveLinesDownAction(_:)), to: nil, from: nil)
            }
            .disabled(!model.shouldUseInlineEditor)
            Divider()
            Button(Copy.t("查找并替换…", "Find and Replace…", language: model.language)) { model.openReplaceRequest = UUID() }
                .keyboardShortcut("f", modifiers: [.command, .option]).disabled(!model.shouldUseInlineEditor)
            Button(Copy.t("跳转行号…", "Go to Line…", language: model.language)) { model.showGoToLineSheet = true }
                .keyboardShortcut("l", modifiers: .command).disabled(!model.shouldUseInlineEditor)
            Divider()
            Button(Copy.t("放大字号", "Increase Font Size", language: model.language)) { model.adjustEditorFontSize(by: 1) }
                .keyboardShortcut("+", modifiers: .command).disabled(model.selectedFile.isEmpty)
            Button(Copy.t("缩小字号", "Decrease Font Size", language: model.language)) { model.adjustEditorFontSize(by: -1) }
                .keyboardShortcut("-", modifiers: .command).disabled(model.selectedFile.isEmpty)
            Button(Copy.t("恢复默认字号", "Reset Font Size", language: model.language)) { model.resetEditorFontSize() }
                .keyboardShortcut("0", modifiers: [.command, .option]).disabled(model.selectedFile.isEmpty)
            Text(Copy.t("当前字号：\(Int(model.editorFontSize)) pt", "Current size: \(Int(model.editorFontSize)) pt", language: model.language))
        }
        CommandGroup(replacing: .help) {
            Button(Copy.t("打开诊断日志目录…", "Open Diagnostic Logs Folder…", language: model.language)) {
                DiagnosticLogger.shared.openLogsFolder()
            }
            Button(Copy.t("复制诊断信息", "Copy Diagnostic Report", language: model.language)) {
                DiagnosticLogger.shared.copyDiagnosticReportToPasteboard()
                model.gitFeedbackBanner = GitFeedbackBanner(
                    message: Copy.t("已复制诊断信息到剪贴板", "Diagnostic report copied to clipboard", language: model.language),
                    hasIncoming: false
                )
            }
        }
    }

    private func themeMenuLabel(_ title: String, selected: Bool) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 24)
            if selected { Image(systemName: "checkmark") }
        }
    }
}
