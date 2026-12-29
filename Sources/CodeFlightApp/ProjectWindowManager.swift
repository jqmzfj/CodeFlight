import SwiftUI
import AppKit

/// Manages detached standalone macOS project windows with ZERO native NSWindow tabbing
/// (so CodeFlight NEVER shows a duplicate macOS tab bar on top of its own `projectTabs`).
/// Guarantees lossless project/process/terminal migration across Detach & Merge All Windows,
/// and zero memory leaks on window close.
@MainActor
final class ProjectWindowManager: NSObject, NSWindowDelegate {
    static let shared = ProjectWindowManager()

    private struct Entry {
        let window: NSWindow
        let model: WorkbenchModel
    }

    private var detached: [ObjectIdentifier: Entry] = [:]
    weak var primaryModel: WorkbenchModel?

    var detachedModels: [WorkbenchModel] {
        detached.values.map(\.model)
    }

    var hasDetachedWindows: Bool {
        !detached.isEmpty
    }

    /// Returns every project currently open across primary and all detached windows.
    var allOpenProjects: [(project: Project, isActiveWindow: Bool, model: WorkbenchModel)] {
        var result: [(Project, Bool, WorkbenchModel)] = []
        if let primary = primaryModel {
            for p in primary.projects {
                result.append((p, p.id == primary.selectedProjectID, primary))
            }
        }
        for entry in detached.values {
            let isKey = entry.window.isKeyWindow
            for p in entry.model.projects {
                result.append((p, isKey && p.id == entry.model.selectedProjectID, entry.model))
            }
        }
        return result
    }

    /// Disables macOS automatic native tabbing on every CodeFlight window so only
    /// CodeFlight's single rounded `projectTabs` bar ever appears.
    static func configureWindow(_ window: NSWindow) {
        window.tabbingMode = .disallowed
        window.titleVisibility = .hidden
    }

    /// If `normalizedPath` is already open in a detached window, focuses that window and returns true.
    @discardableResult
    func focusExistingDetachedWindow(forPath normalizedPath: String) -> Bool {
        for entry in detached.values {
            if let existing = entry.model.projects.first(where: {
                URL(fileURLWithPath: $0.path).standardizedFileURL.path == normalizedPath
            }) {
                entry.model.selectProject(existing)
                entry.window.makeKeyAndOrderFront(nil)
                NSApp?.activate(ignoringOtherApps: true)
                return true
            }
        }
        return false
    }

    /// Opens a folder directly in a fresh standalone macOS window without disturbing the source window.
    func openInNewWindow(url: URL, from sourceModel: WorkbenchModel) {
        let normalizedPath = url.standardizedFileURL.path
        if focusExistingDetachedWindow(forPath: normalizedPath) { return }
        if let primary = primaryModel,
           let existing = primary.projects.first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == normalizedPath }) {
            primary.selectProject(existing)
            NSApp?.windows.first(where: { detached[ObjectIdentifier($0)] == nil && $0.isVisible })?.makeKeyAndOrderFront(nil)
            return
        }

        let name = url.lastPathComponent.isEmpty ? normalizedPath : url.lastPathComponent
        let project = Project(name: name, path: normalizedPath)
        sourceModel.recordRecentProject(name: name, path: normalizedPath)
        let targetModel = makeDetachedModel(copyingPreferencesFrom: sourceModel)
        targetModel.projects = [project]
        targetModel.selectProject(project)
        presentDetachedWindow(for: targetModel, title: project.name)
    }

    /// Detaches `project` from `sourceModel` into its own standalone macOS window without
    /// terminating any live dev servers or terminal sessions belonging to that project.
    func detach(project: Project, from sourceModel: WorkbenchModel) {
        guard sourceModel.projects.count > 1 else { return }
        guard sourceModel.canLeaveConflict(), sourceModel.canLeaveUnsavedEdits() else { return }

        let targetModel = makeDetachedModel(copyingPreferencesFrom: sourceModel)
        migrateProject(project, from: sourceModel, to: targetModel)
        if sourceModel === primaryModel {
            UserDefaults.standard.set(sourceModel.projects.map(\.path), forKey: "recentProjectPaths")
        }
        presentDetachedWindow(for: targetModel, title: project.name)
    }

    /// Losslessly migrates every project (along with live running tasks and terminal sessions)
    /// from all detached windows back into the primary window's single `projectTabs` bar,
    /// then closes the now-empty detached windows cleanly with zero memory leaks.
    @discardableResult
    func mergeAllWindows() -> Int {
        guard let primary = primaryModel else { return 0 }
        guard !detached.isEmpty else { return 0 }

        let entries = Array(detached.values)
        var mergedCount = 0
        for entry in entries {
            let projectsToMove = entry.model.projects
            for project in projectsToMove {
                let normalized = URL(fileURLWithPath: project.path).standardizedFileURL.path
                if primary.projects.contains(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == normalized }) {
                    // Already present in primary; just transfer any live tasks/terminals if needed
                    if let tasks = entry.model.runningTasks.removeValue(forKey: project.id) {
                        primary.runningTasks[project.id, default: []].append(contentsOf: tasks)
                    }
                    entry.model.terminals.transferProject(project.id, to: primary.terminals)
                    continue
                }
                migrateProject(project, from: entry.model, to: primary)
                mergedCount += 1
            }
            let key = ObjectIdentifier(entry.window)
            detached.removeValue(forKey: key)
            entry.model.cleanupOnWindowClose()
            entry.window.delegate = nil
            entry.window.contentViewController = nil
            entry.window.close()
        }

        UserDefaults.standard.set(primary.projects.map(\.path), forKey: "recentProjectPaths")
        if let primaryWindow = NSApp?.windows.first(where: { detached[ObjectIdentifier($0)] == nil && $0.isVisible }) {
            primaryWindow.makeKeyAndOrderFront(nil)
            NSApp?.activate(ignoringOtherApps: true)
        }
        return mergedCount
    }

    /// Losslessly moves `project` (plus its live running tasks, terminal sessions, and editor state)
    /// from `sourceModel` into `targetModel` without terminating any running processes.
    func migrateProject(_ project: Project, from sourceModel: WorkbenchModel, to targetModel: WorkbenchModel) {
        if let tasks = sourceModel.runningTasks.removeValue(forKey: project.id) {
            targetModel.runningTasks[project.id, default: []].append(contentsOf: tasks)
        }
        sourceModel.terminals.transferProject(project.id, to: targetModel.terminals)
        if let loc = sourceModel.projectEditorLocations.removeValue(forKey: project.id) {
            targetModel.projectEditorLocations[project.id] = loc
        }

        sourceModel.projects.removeAll { $0.id == project.id }
        if sourceModel.selectedProjectID == project.id {
            if let fallback = sourceModel.projects.first {
                sourceModel.selectProject(fallback)
            } else {
                sourceModel.selectedProjectID = nil
            }
        }

        targetModel.projects.append(project)
        targetModel.selectProject(project)
    }

    /// Broadcasts AI/MCP configuration edits across all open windows while ensuring only
    /// the primary window owns the single local MCP TCP listener (preventing port conflicts).
    func syncAIConfiguration(_ config: AIConfiguration, from source: WorkbenchModel) {
        if let primary = primaryModel {
            if primary !== source && primary.aiConfig != config {
                primary.aiConfig = config
            }
            primary.mcpServer.apply(config: config)
        }
        for entry in detached.values where entry.model !== source {
            if entry.model.aiConfig != config {
                entry.model.aiConfig = config
            }
        }
    }

    /// Keeps the lightweight Recent Projects list synchronized across all open windows.
    func syncRecentProjects(_ items: [RecentProjectItem], from source: WorkbenchModel) {
        if let primary = primaryModel, primary !== source, primary.recentProjects != items {
            primary.recentProjects = items
        }
        for entry in detached.values where entry.model !== source {
            if entry.model.recentProjects != items {
                entry.model.recentProjects = items
            }
        }
    }

    func canTerminateAll() -> Bool {
        for entry in detached.values {
            if !entry.model.canLeaveConflict() || !entry.model.canLeaveUnsavedEdits() {
                entry.window.makeKeyAndOrderFront(nil)
                return false
            }
        }
        return true
    }

    func prepareAllForTermination() {
        for entry in detached.values {
            entry.model.prepareForTermination()
            entry.model.cleanupOnWindowClose()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let entry = detached[ObjectIdentifier(sender)] else { return true }
        return entry.model.canLeaveConflict() && entry.model.canLeaveUnsavedEdits()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let key = ObjectIdentifier(window)
        if let entry = detached.removeValue(forKey: key) {
            entry.model.cleanupOnWindowClose()
        }
        // Break AppKit -> SwiftUI hosting -> WorkbenchModel retain chain to guarantee zero leaks.
        window.delegate = nil
        window.contentViewController = nil
    }

    private func makeDetachedModel(copyingPreferencesFrom source: WorkbenchModel) -> WorkbenchModel {
        let model = WorkbenchModel(restoringSession: false, ownsMCPServer: false)
        model.language = source.language
        model.theme = source.theme
        model.background = source.background
        model.editorFontSize = source.editorFontSize
        model.aiConfig = source.aiConfig
        model.recentProjects = source.recentProjects
        return model
    }

    private func presentDetachedWindow(for model: WorkbenchModel, title: String) {
        let contentView = WorkbenchView(model: model)
            .background(WorkbenchWindowMinimumSize(minimum: NSSize(width: 1120, height: 720)))
            .frame(minWidth: 1120, minHeight: 720)

        let hosting = NSHostingController(rootView: contentView)
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("CodeFlightDetachedToolbar.\(UUID().uuidString)"))
        toolbar.showsBaselineSeparator = false
        window.toolbar = toolbar
        window.toolbarStyle = .unifiedCompact
        window.setContentSize(NSSize(width: 1240, height: 800))
        window.center()
        Self.configureWindow(window)
        window.delegate = self
        window.isReleasedWhenClosed = false

        detached[ObjectIdentifier(window)] = Entry(window: window, model: model)
        window.makeKeyAndOrderFront(nil)
    }
}
