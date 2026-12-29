import Foundation
import CoreServices

/// Ultra-lightweight macOS FSEvents watcher for the active project workspace.
/// - Runs on a single low-priority serial DispatchQueue (zero polling, zero CPU when idle).
/// - Filters out high-churn build/dependency/internal Git directories before waking MainActor.
/// - Coalesces bursts with a 500ms trailing debounce.
/// - Releases FSEventStream and context deterministically in `stop()` / `deinit` (zero leaks).
final class ProjectFileWatcher: @unchecked Sendable {
    private static let ignoredPathSegments: Set<String> = [
        "node_modules", ".build", "dist", "build", "target", ".next", ".nuxt",
        "__pycache__", ".venv", "venv", ".pytest_cache", ".mypy_cache",
        ".codeflight", ".DS_Store", "DerivedData", ".swiftpm"
    ]

    private let queue = DispatchQueue(label: "com.codeflight.fs-watcher", qos: .utility)
    private let debounceNanoseconds: UInt64
    private let onChange: @Sendable () -> Void
    private var stream: FSEventStreamRef?
    private var watchedPath: String?
    private var pendingWorkItem: DispatchWorkItem?
    private var stopped = false

    init(debounceMilliseconds: Int = 500, onChange: @escaping @Sendable () -> Void) {
        self.debounceNanoseconds = UInt64(max(50, debounceMilliseconds)) * 1_000_000
        self.onChange = onChange
    }

    deinit {
        stop()
    }

    var currentPath: String? {
        queue.sync { watchedPath }
    }

    func watch(path: String?) {
        let normalized = path.map { URL(fileURLWithPath: $0).standardizedFileURL.path }
        queue.sync {
            if normalized == watchedPath, stream != nil { return }
            stopLocked()
            guard let normalized, !normalized.isEmpty, FileManager.default.fileExists(atPath: normalized) else {
                return
            }
            stopped = false
            watchedPath = normalized
            startStreamLocked(for: normalized)
        }
    }

    func stop() {
        queue.sync {
            stopLocked()
        }
    }

    /// Pure path filter tested directly by unit tests.
    static func shouldIgnore(path: String) -> Bool {
        if path.contains("/.git/objects/") || path.hasSuffix("/.git/objects") { return true }
        if path.contains("/.git/logs/") || path.hasSuffix("/.git/logs") { return true }
        if path.hasSuffix(".lock") || path.hasSuffix(".tmp") || path.hasSuffix("~") { return true }
        for segment in path.split(separator: "/") {
            if ignoredPathSegments.contains(String(segment)) {
                return true
            }
        }
        return false
    }

    private func startStreamLocked(for path: String) {
        let unmanagedSelf = Unmanaged.passUnretained(self)
        var context = FSEventStreamContext(
            version: 0,
            info: unmanagedSelf.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<ProjectFileWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let cfArray = unsafeBitCast(eventPaths, to: CFArray.self) as? [String] else { return }
            let count = min(numEvents, cfArray.count)
            for i in 0..<count {
                if !ProjectFileWatcher.shouldIgnore(path: cfArray[i]) {
                    watcher.scheduleDebounceLocked()
                    return
                }
            }
        }

        let pathsToWatch = [path] as CFArray
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes |
            kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagNoDefer |
            kFSEventStreamCreateFlagIgnoreSelf
        )
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            pathsToWatch,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,
            flags
        ) else {
            return
        }
        FSEventStreamSetDispatchQueue(created, queue)
        if FSEventStreamStart(created) {
            stream = created
        } else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
    }

    private func scheduleDebounceLocked() {
        guard !stopped else { return }
        pendingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pendingWorkItem = work
        queue.asyncAfter(deadline: .now() + .nanoseconds(Int(debounceNanoseconds)), execute: work)
    }

    private func stopLocked() {
        stopped = true
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        watchedPath = nil
        if let existing = stream {
            FSEventStreamStop(existing)
            FSEventStreamInvalidate(existing)
            FSEventStreamRelease(existing)
            stream = nil
        }
    }
}
