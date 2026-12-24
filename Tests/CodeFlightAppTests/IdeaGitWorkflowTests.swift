import XCTest
@testable import CodeFlightApp

final class IdeaGitWorkflowTests: XCTestCase {
    private func runGit(_ args: String, at path: String) async throws {
        let result = await CommandRunner.run(command: "git \(args)", cwd: path)
        XCTAssertEqual(result.status, 0, "git \(args) failed: \(result.output)")
    }

    private func makeRepo() async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-idea-git-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try await runGit("init -b main", at: dir.path)
        try await runGit("config user.name 'Test Dev'", at: dir.path)
        try await runGit("config user.email 'dev@example.com'", at: dir.path)
        try "hello\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try await runGit("add README.md", at: dir.path)
        try await runGit("commit -m 'Initial commit'", at: dir.path)
        return dir
    }

    func testOutgoingCommitsListsAheadCommitsAndHandlesNewRemoteBranch() async throws {
        let repo = try await makeRepo()
        let bare = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-idea-bare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: repo)
            try? FileManager.default.removeItem(at: bare)
        }
        try await runGit("init --bare", at: bare.path)
        try await runGit("remote add origin \(Shell.quote(bare.path))", at: repo.path)

        // Before first push, remote branch does not exist -> marked as new remote branch
        let initialOutgoing = await GitService.outgoingCommits(remote: "origin", branch: "main", at: repo.path)
        XCTAssertTrue(initialOutgoing.isNewRemoteBranch)
        XCTAssertEqual(initialOutgoing.commits.count, 1)
        XCTAssertEqual(initialOutgoing.commits.first?.subject, "Initial commit")

        // Push main to origin
        try await runGit("push -u origin main", at: repo.path)

        // Right after push -> 0 outgoing commits
        let syncedOutgoing = await GitService.outgoingCommits(remote: "origin", branch: "main", at: repo.path)
        XCTAssertFalse(syncedOutgoing.isNewRemoteBranch)
        XCTAssertTrue(syncedOutgoing.commits.isEmpty)

        // Add two new local commits -> both appear in outgoing preview
        try "line2\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await runGit("add a.txt", at: repo.path)
        try await runGit("commit -m 'feat: add a'", at: repo.path)

        try "line3\n".write(to: repo.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await runGit("add b.txt", at: repo.path)
        try await runGit("commit -m 'fix: add b'", at: repo.path)

        let aheadOutgoing = await GitService.outgoingCommits(remote: "origin", branch: "main", at: repo.path)
        XCTAssertFalse(aheadOutgoing.isNewRemoteBranch)
        XCTAssertEqual(aheadOutgoing.commits.map(\.subject), ["fix: add b", "feat: add a"])
    }

    func testUndoLastCommitRestoresMessageAndKeepsStagedChangesAndRejectsInitialCommit() async throws {
        let repo = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        // Cannot undo initial commit (no parent)
        let initialUndo = await GitService.undoLastCommit(at: repo.path)
        XCTAssertNotEqual(initialUndo.result.status, 0)
        XCTAssertNil(initialUndo.restoredMessage)

        // Make a second commit and undo it
        let file = repo.appendingPathComponent("feature.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)
        try await runGit("add feature.swift", at: repo.path)
        try await runGit("commit -m 'feat: implement x'", at: repo.path)

        let undone = await GitService.undoLastCommit(at: repo.path)
        XCTAssertEqual(undone.result.status, 0)
        XCTAssertEqual(undone.restoredMessage, "feat: implement x")

        // File must remain staged in index and intact on disk
        let status = await GitService.status(at: repo.path)
        XCTAssertTrue(status.changes.contains { $0.path == "feature.swift" && $0.isStaged })
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "let x = 1\n")
    }

    func testCommitCheckedCommitsOnlyCheckedTrackedAndUntrackedFilesLeavingUncheckedIntact() async throws {
        let repo = try await makeRepo()
        defer { try? FileManager.default.removeItem(at: repo) }

        // Seed a second tracked file
        let uncheckedFile = repo.appendingPathComponent("keep-unchecked.txt")
        try "v1\n".write(to: uncheckedFile, atomically: true, encoding: .utf8)
        try await runGit("add keep-unchecked.txt", at: repo.path)
        try await runGit("commit -m 'add keep-unchecked'", at: repo.path)

        // Modify README.md (unstaged), modify & pre-stage keep-unchecked.txt, add untracked new-checked.txt
        try "hello updated\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "v2\n".write(to: uncheckedFile, atomically: true, encoding: .utf8)
        try await runGit("add keep-unchecked.txt", at: repo.path)
        try "new content\n".write(to: repo.appendingPathComponent("new-checked.txt"), atomically: true, encoding: .utf8)

        let before = await GitService.status(at: repo.path)
        let result = await GitService.commitChecked(
            paths: ["README.md", "new-checked.txt"],
            allChanges: before.changes,
            message: "feat: selective IDEA commit",
            at: repo.path
        )
        XCTAssertEqual(result.status, 0, result.output)

        // Verify HEAD commit contains only README.md and new-checked.txt
        let committedFiles = await GitService.commitFiles("HEAD", at: repo.path)
        XCTAssertEqual(Set(committedFiles), Set(["README.md", "new-checked.txt"]))

        // Verify keep-unchecked.txt stayed untouched in working tree and was NOT committed
        let after = await GitService.status(at: repo.path)
        XCTAssertEqual(after.changes.map(\.path), ["keep-unchecked.txt"])
        XCTAssertEqual(try String(contentsOf: uncheckedFile, encoding: .utf8), "v2\n")
    }
}
