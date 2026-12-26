import XCTest
@testable import CodeFlightApp

final class DiagnosticLoggerTests: XCTestCase {
    func testRedactsSecretsLogsSlowOpsAndRotatesWithinCap() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codeflight-diag-test-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logger = DiagnosticLogger(directoryURL: dir, maxFileBytes: 1024, maxRotatedFiles: 3)

        // 1. Secret redaction
        logger.logError(category: "git.push", message: "fatal: https://alice:supersecret_token_999@gitee.com/org/repo.git failed")
        logger.logSlowOperation(category: "git", label: "sync.pull", durationSeconds: 3.2)
        logger.logSlowOperation(category: "git", label: "fast.op", durationSeconds: 0.4)
        logger.flushForTesting()

        let report = logger.diagnosticReport(maxLines: 20)
        XCTAssertTrue(report.contains("CodeFlight Diagnostic Report"))
        XCTAssertTrue(report.contains("git.push"))
        XCTAssertFalse(report.contains("supersecret_token_999"), "Secret token must be redacted")
        XCTAssertTrue(report.contains("Slow operation 'sync.pull' took 3200 ms"))
        XCTAssertFalse(report.contains("fast.op"), "Fast operations below threshold must not be logged")

        // 2. Rotation cap: write enough bytes to trigger multiple rotations
        let filler = String(repeating: "x", count: 350)
        for idx in 0..<15 {
            logger.log(.error, category: "rotate", message: "entry-\(idx) \(filler)")
        }
        logger.flushForTesting()

        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        XCTAssertLessThanOrEqual(files.count, 3, "Rotated files must stay within maxRotatedFiles cap")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logger.currentLogURL.path))
    }
}
