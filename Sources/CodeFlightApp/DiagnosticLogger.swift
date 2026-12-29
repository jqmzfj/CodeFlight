import Foundation
import AppKit

/// Ultra-lightweight, zero-dependency local diagnostic logger.
/// - Writes only on errors, slow operations (>2.5s), or uncaught exceptions.
/// - Runs on a single low-priority serial queue (zero main-thread blocking).
/// - Redacts credentials/tokens automatically via `GitDiagnosticRedactor`.
/// - Hard-capped disk footprint: 2 MB per file × 3 rotated files (≤ 6 MB total).
final class DiagnosticLogger: @unchecked Sendable {
    static let shared = DiagnosticLogger()

    enum Level: String, Sendable {
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
        case crash = "CRASH"
    }

    let directoryURL: URL
    let maxFileBytes: Int
    let maxRotatedFiles: Int

    private let queue = DispatchQueue(label: "com.codeflight.diagnostic-logger", qos: .utility)
    private let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    var currentLogURL: URL { directoryURL.appendingPathComponent("codeflight.log") }

    private static func defaultDirectoryURL() -> URL {
        // Isolate unit-test logs in a temporary directory so running `swift test` or Xcode tests
        // never pollutes the user's real `~/Library/Logs/CodeFlight/codeflight.log`.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName == "xctest"
            || NSClassFromString("XCTestCase") != nil {
            return FileManager.default.temporaryDirectory
                .appendingPathComponent("CodeFlightTestLogs", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/CodeFlight", isDirectory: true)
    }

    init(
        directoryURL: URL = DiagnosticLogger.defaultDirectoryURL(),
        maxFileBytes: Int = 2 * 1024 * 1024,
        maxRotatedFiles: Int = 3
    ) {
        self.directoryURL = directoryURL
        self.maxFileBytes = max(1024, maxFileBytes)
        self.maxRotatedFiles = max(1, maxRotatedFiles)
    }

    func installUncaughtExceptionHandler() {
        NSSetUncaughtExceptionHandler { exception in
            let reason = exception.reason ?? "Unknown reason"
            let stack = exception.callStackSymbols.prefix(12).joined(separator: " | ")
            DiagnosticLogger.shared.logSync(
                .crash,
                category: "exception",
                message: "\(exception.name.rawValue): \(reason) :: \(stack)"
            )
        }
    }

    func log(_ level: Level, category: String, message: String) {
        let timestamp = formatter.string(from: Date())
        let redacted = Self.sanitize(message)
        let line = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(redacted)\n"
        queue.async { [weak self] in
            self?.appendLine(line)
        }
    }

    func logError(category: String, message: String) {
        log(.error, category: category, message: message)
    }

    func logSlowOperation(category: String, label: String, durationSeconds: Double) {
        guard durationSeconds >= 2.5 else { return }
        let ms = Int((durationSeconds * 1000).rounded())
        log(.warn, category: category, message: "Slow operation '\(label)' took \(ms) ms")
    }

    /// Synchronous write used only for fatal uncaught exceptions or test verification.
    func logSync(_ level: Level, category: String, message: String) {
        let timestamp = formatter.string(from: Date())
        let redacted = Self.sanitize(message)
        let line = "[\(timestamp)] [\(level.rawValue)] [\(category)] \(redacted)\n"
        queue.sync {
            appendLine(line)
        }
    }

    func flushForTesting() {
        queue.sync {}
    }

    /// Reads the last `maxLines` entries and formats a ready-to-share diagnostic report.
    func diagnosticReport(maxLines: Int = 50) -> String {
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "-"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif

        let recentLines: [String] = queue.sync {
            guard let data = try? Data(contentsOf: currentLogURL),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
            return Array(lines.suffix(max(1, maxLines)))
        }

        var report = """
        CodeFlight Diagnostic Report
        Version: \(version) (\(build))
        macOS: \(osVersion)
        Architecture: \(arch)
        Log File: \(currentLogURL.path)
        ---
        """
        if recentLines.isEmpty {
            report += "\n(No diagnostic errors recorded)"
        } else {
            report += "\n" + recentLines.joined(separator: "\n")
        }
        return report
    }

    @MainActor
    func openLogsFolder() {
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directoryURL)
    }

    @MainActor
    func copyDiagnosticReportToPasteboard(maxLines: Int = 50) {
        let report = diagnosticReport(maxLines: maxLines)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report, forType: .string)
    }

    private static func sanitize(_ raw: String) -> String {
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " \\n ")
            .replacingOccurrences(of: "\n", with: " \\n ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let redacted = GitDiagnosticRedactor.redact(singleLine)
        if redacted.count > 1200 {
            return String(redacted.prefix(1200)) + "…"
        }
        return redacted
    }

    private func appendLine(_ line: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        rotateIfNeeded(fileManager: fm)
        let data = Data(line.utf8)
        if fm.fileExists(atPath: currentLogURL.path) {
            if let handle = try? FileHandle(forWritingTo: currentLogURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: currentLogURL, options: .atomic)
        }
    }

    private func rotateIfNeeded(fileManager fm: FileManager) {
        guard let attrs = try? fm.attributesOfItem(atPath: currentLogURL.path),
              let size = (attrs[.size] as? NSNumber)?.intValue,
              size >= maxFileBytes else { return }

        // Shift rotated files: .2 -> removed, .1 -> .2, current -> .1
        let maxIndex = maxRotatedFiles - 1
        if maxIndex >= 1 {
            let oldest = directoryURL.appendingPathComponent("codeflight.\(maxIndex).log")
            try? fm.removeItem(at: oldest)
            if maxIndex >= 2 {
                for index in stride(from: maxIndex - 1, through: 1, by: -1) {
                    let src = directoryURL.appendingPathComponent("codeflight.\(index).log")
                    let dst = directoryURL.appendingPathComponent("codeflight.\(index + 1).log")
                    if fm.fileExists(atPath: src.path) {
                        try? fm.moveItem(at: src, to: dst)
                    }
                }
            }
            let firstRotated = directoryURL.appendingPathComponent("codeflight.1.log")
            try? fm.moveItem(at: currentLogURL, to: firstRotated)
        } else {
            try? fm.removeItem(at: currentLogURL)
        }
    }
}
