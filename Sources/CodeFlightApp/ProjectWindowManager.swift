import SwiftUI
import AppKit

/// Manages detached native macOS project windows using AppKit's built-in
/// `NSWindow` tabbing system (`tabbingMode = .preferred`, shared `tabbingIdentifier`).
/// This gives CodeFlight zero-overhead Xcode/Safari-style native tear-off,
/// drag-back tab merging, and Window -> Merge All Windows while preserving
/// live running processes and terminal sessions across detach/merge.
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

    static func configureNativeTabbing(for window: NSWindow, title: String? = nil) {
        window.tabbingMode = .preferred
        window.tabbingIdentifier = tabbingIdentifier
        if let title, !title.isEmpty, window.title != title {
            window.title = title
        }
    }

    /// Detaches `project` from `sourceModel` into its own native macOS window without
    /// terminating any live dev servers or terminal sessions belonging to that project.
    func detach(project: Project, from sourceModel: WorkbenchModel) {
        guard sourceModel.projects.count > 1 else { return }
        guard sourceModel.canLeaveConflict(), sourceModel.canLeaveUnsavedEdits() else { return }

        let targetModel = WorkbenchModel(restoringSession: false)
        targetModel.language = sourceModel.language
        targetModel.theme = sourceModel.theme
        targetModel.background = sourceModel.background
        targetModel.editorFontSize = sourceModel.editorFontSize
        targetModel.aiConfig = sourceModel.aiConfig

        // Migrate live running tasks & terminal sessions losslessly so dev servers keep running!
        if let tasks = sourceModel.runningTasks.removeValue(forKey: project.id) {
            targetModel.runningTasks[project.id] = tasks
        }
        sourceModel.terminals.transferProject(project.id, to: targetModel.terminals)
        if let loc = sourceModel.projectEditorLocations.removeValue(forKey: project.id) {
            targetModel.projectEditorLocations[project.id] = loc
        }

        // Remove project from source model (without killing migrated processes/terminals)
        sourceModel.projects.removeAll { $0.id == project.id }
        if sourceModel.selectedProjectID == project.id {
            if let fallback = sourceModel.projects.first {
                sourceModel.selectProject(fallback)
            } else {
                sourceModel.selectedProjectID = nil
            }
        }
        UserDefaults.standard.set(sourceModel.projects.map(\.path), forKey: "recentProjectPaths")

        // Attach project to the new detached window model
        targetModel.projects = [project]
        targetModel.selectProject(project)

        let contentView = WorkbenchView(model: targetModel)
            .background(WorkbenchWindowMinimumSize(minimum: NSSize(width: 1120, height: 720)))
            .frame(minWidth: 1120, minHeight: 720)

        let hosting = NSHostingController(rootView: contentView)
        let window = NSWindow(contentViewController: hosting)
        window.title = project.name
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unifiedCompact
        window.setContentSize(NSSize(width: 1240, height: 800))
        window.center()
        Self.configureNativeTabbing(for: window, title: project.name)
        window.delegate = self
        window.isReleasedWhenClosed = false

        detached[ObjectIdentifier(window)] = Entry(window: window, model: targetModel)
        window.makeKeyAndOrderFront(nil)
    }

    /// Merges all CodeFlight project windows using macOS native window tabbing.
    func mergeAllWindows() {
        guard let keyWindow = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else { return }
        keyWindow.mergeAllWindows(nil)
    }

    /// Re-attaches all projects from detached windows back into the primary window when requested.
    func mergeDetachedProjectsIntoPrimary() {
        mergeAllWindows()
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
            entry.model.terminals.closeAll()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard let entry = detached[ObjectIdentifier(sender)] else { return true }
        return entry.model.canLeaveConflict() && entry.model.canLeaveUnsavedEdits()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if let entry = detached.removeValue(forKey: ObjectIdentifier(window)) {
            entry.model.terminals.closeAll()
            for project in entry.model.projects {
                for task in entry.model.runningTasks[project.id, default: []] where task.isRunning {
                    entry.model.stopTask(task.id, projectID: project.id)
                }
            }
        }
    }
}
