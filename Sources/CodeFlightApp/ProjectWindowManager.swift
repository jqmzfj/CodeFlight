import SwiftUI
import AppKit

/// Manages detached native macOS project windows using AppKit's built-in
/// `NSWindow` tabbing system (`tabbingMode = .preferred`, shared `tabbingIdentifier`).
/// Guarantees zero memory leaks on window close by breaking all controller/delegate
/// retain cycles and keeping a single MCP server owner across all windows.
@MainActor
final class ProjectWindowManager: NSObject, NSWindowDelegate {
    static let shared = ProjectWindowManager()
    static let tabbingIdentifier = NSWindow.TabbingIdentifier("com.codeflight.project")

    private struct Entry {
        let window: NSWindow
        let model: WorkbenchModel
    }

    private var detached: [ObjectIdentifier: Entry] = [:]
    weak var primaryModel: WorkbenchModel?

    var detachedModels: [WorkbenchModel] {
        detached.values.map(\.model)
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

    static func configureNativeTabbing(for window: NSWindow, title: String? = nil) {
        window.tabbingMode = .preferred
        window.tabbingIdentifier = tabbingIdentifier
        if let title, !title.isEmpty, window.title != title {
            window.title = title
        }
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

    /// Opens a folder directly in a fresh native macOS window without disturbing the source window.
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
        let targetModel = makeDetachedModel(copyingPreferencesFrom: sourceModel)
        targetModel.projects = [project]
        targetModel.selectProject(project)
        presentDetachedWindow(for: targetModel, title: project.name)
    }

    /// Detaches `project` from `sourceModel` into its own native macOS window without
    /// terminating any live dev servers or terminal sessions belonging to that project.
    func detach(project: Project, from sourceModel: WorkbenchModel) {
        guard sourceModel.projects.count > 1 else { return }
        guard sourceModel.canLeaveConflict(), sourceModel.canLeaveUnsavedEdits() else { return }

        let targetModel = makeDetachedModel(copyingPreferencesFrom: sourceModel)

        // Migrate live running tasks & terminal sessions losslessly so dev servers keep running!
        if let tasks = sourceModel.runningTasks.removeValue(forKey: project.id) {
            targetModel.runningTasks[project.id] = tasks
        }
        sourceModel.terminals.transferProject(project.id, to: targetModel.terminals)
        if let loc = sourceModel.projectEditorLocations.removeValue(forKey: project.id) {
            targetModel.projectEditorLocations[project.id] = loc
        }

        // Remove project from source model without killing migrated processes/terminals
        sourceModel.projects.removeAll { $0.id == project.id }
        if sourceModel.selectedProjectID == project.id {
            if let fallback = sourceModel.projects.first {
                sourceModel.selectProject(fallback)
            } else {
                sourceModel.selectedProjectID = nil
            }
        }
        if sourceModel === primaryModel {
            UserDefaults.standard.set(sourceModel.projects.map(\.path), forKey: "recentProjectPaths")
        }

        targetModel.projects = [project]
        targetModel.selectProject(project)
        presentDetachedWindow(for: targetModel, title: project.name)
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

    /// Merges all CodeFlight project windows using macOS native window tabbing.
    func mergeAllWindows() {
        guard let keyWindow = NSApp?.keyWindow ?? NSApp?.windows.first(where: { $0.isVisible }) else { return }
        keyWindow.mergeAllWindows(nil)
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
        return model
    }

    private func presentDetachedWindow(for model: WorkbenchModel, title: String) {
        let contentView = WorkbenchView(model: model)
            .background(WorkbenchWindowMinimumSize(minimum: NSSize(width: 1120, height: 720)))
            .frame(minWidth: 1120, minHeight: 720)

        let hosting = NSHostingController(rootView: contentView)
        let window = NSWindow(contentViewController: hosting)
        window.title = title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unifiedCompact
        window.setContentSize(NSSize(width: 1240, height: 800))
        window.center()
        Self.configureNativeTabbing(for: window, title: title)
        window.delegate = self
        window.isReleasedWhenClosed = false

        detached[ObjectIdentifier(window)] = Entry(window: window, model: model)
        window.makeKeyAndOrderFront(nil)
    }
}
