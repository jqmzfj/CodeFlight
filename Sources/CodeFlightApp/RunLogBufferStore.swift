import Foundation

/// Dedicated high-frequency observable store for streaming dev-server / build logs.
/// Isolates 60Hz+ log bursts from `WorkbenchModel` so streaming output NEVER triggers
/// cascading SwiftUI re-renders across the toolbar, file tree, editor, or Git panels.
@MainActor
final class RunLogBufferStore: ObservableObject {
    @Published private(set) var outputs: [UUID: String] = [:]
    @Published private(set) var truncated: Set<UUID> = []

    func update(taskID: UUID, text: String, isTruncated: Bool) {
        outputs[taskID] = text
        if isTruncated {
            truncated.insert(taskID)
        } else {
            truncated.remove(taskID)
        }
    }

    func output(for task: RunningTask) -> String {
        outputs[task.id] ?? task.output
    }

    func isTruncated(for task: RunningTask) -> Bool {
        truncated.contains(task.id) || task.logWasTruncated
    }

    func clear(taskID: UUID) {
        outputs[taskID] = ""
        truncated.remove(taskID)
    }

    func remove(taskID: UUID) {
        outputs.removeValue(forKey: taskID)
        truncated.remove(taskID)
    }

    func removeAll(for taskIDs: Set<UUID>) {
        for id in taskIDs {
            outputs.removeValue(forKey: id)
            truncated.remove(id)
        }
    }

    func clearAll() {
        outputs.removeAll()
        truncated.removeAll()
    }
}
