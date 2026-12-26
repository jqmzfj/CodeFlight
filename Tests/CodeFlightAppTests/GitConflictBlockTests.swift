import XCTest
@testable import CodeFlightApp

final class GitConflictBlockTests: XCTestCase {
    func testBlockChoicesPreserveUnrelatedTextAndRejectStaleDraft() throws {
        let input = "header\n<<<<<<< HEAD\nours one\n=======\ntheirs one\n>>>>>>> topic\nbetween\n<<<<<<< HEAD\nours two\n=======\ntheirs two\n>>>>>>> topic\nfooter"
        let blocks = GitConflictBlocks.parse(input)
        XCTAssertEqual(blocks.count, 2)
        let first = try XCTUnwrap(blocks.first)
        XCTAssertEqual(first.ours, "ours one\n")
        XCTAssertEqual(first.theirs, "theirs one\n")
        XCTAssertNil(GitConflictBlocks.replacing(first, choice: .ours, in: input + "modified", expected: input))
        let partial = try XCTUnwrap(GitConflictBlocks.replacing(first, choice: .ours, in: input, expected: input))
        XCTAssertTrue(partial.hasPrefix("header\nours one\nbetween\n"))
        let remaining = try XCTUnwrap(GitConflictBlocks.parse(partial).first)
        let final = try XCTUnwrap(GitConflictBlocks.replacing(remaining, choice: .theirs, in: partial, expected: partial))
        XCTAssertEqual(final, "header\nours one\nbetween\ntheirs two\nfooter")
        XCTAssertFalse(GitService.containsConflictMarkers(final))
    }

    func testDiff3CustomMarkersPreserveUnicodeAndCRLF() throws {
        let input = "前言\r\n<<<<<<<<<< ours\r\n当前🙂\r\n|||||||||| base\r\n祖先\r\n==========\r\n传入\r\n>>>>>>>>>> theirs\r\n结束\r\n"
        let block = try XCTUnwrap(GitConflictBlocks.parse(input).first)
        XCTAssertEqual(block.ours, "当前🙂\r\n")
        XCTAssertEqual(block.base, "祖先\r\n")
        XCTAssertEqual(block.theirs, "传入\r\n")
        XCTAssertTrue(GitService.containsConflictMarkers(input))
        let final = GitConflictBlocks.replacing(block, choice: .oursThenTheirs, in: input, expected: input)
        XCTAssertEqual(final, "前言\r\n当前🙂\r\n传入\r\n结束\r\n")
    }

    func testMalformedAndNestedMarkersDoNotOfferAutomaticReplacement() {
        for input in [
            "<<<<<<< HEAD\nours\n=======\ntheirs\n",
            "<<<<<<< HEAD\nours\n========\ntheirs\n>>>>>>> topic\n",
            "<<<<<<< HEAD\n<<<<<<< nested\nours\n=======\ntheirs\n>>>>>>> topic\n",
            "<<<<<<< HEAD\nours\n>>>>>>> topic\n"
        ] {
            XCTAssertTrue(GitConflictBlocks.parse(input).isEmpty, input)
            XCTAssertTrue(GitService.containsConflictMarkers(input), input)
        }
        XCTAssertFalse(GitService.containsConflictMarkers("a <<<<<<< comparison\n========heading\n>>>>>>>identifier"))
        XCTAssertTrue(GitConflictBlocks.parse("ordinary text").isEmpty)
    }

    func testEmptySidesAndBothOrdersWithUnterminatedEndMarker() throws {
        let input = "<<<<<<< ours\n=======\nnew line\n>>>>>>> theirs"
        let block = try XCTUnwrap(GitConflictBlocks.parse(input).first)
        XCTAssertEqual(block.ours, "")
        XCTAssertEqual(GitConflictBlocks.replacing(block, choice: .ours, in: input, expected: input), "")
        XCTAssertEqual(GitConflictBlocks.replacing(block, choice: .theirsThenOurs, in: input, expected: input), "new line\n")
        let two = "<<<<<<< ours\nfirst\n=======\nsecond\n>>>>>>> theirs\n"
        let other = try XCTUnwrap(GitConflictBlocks.parse(two).first)
        XCTAssertEqual(GitConflictBlocks.replacing(other, choice: .theirsThenOurs, in: two, expected: two), "second\nfirst\n")
    }

    @MainActor
    func testMixedBlockResolutionSavesOnlyChosenFileAndKeepsAutomaticMerge() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".git-conflict-block-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.swift")
        let original = (1...40).map { "let line\($0) = \($0)" }
        try Data((original.joined(separator: "\n") + "\n").utf8).write(to: file)
        try Data("keep".utf8).write(to: root.appendingPathComponent("other.txt"))
        let setup = await CommandRunner.run(command: "git init -q -b main && git config user.name Test && git config user.email test@example.com && git add . && git commit -qm base && git branch topic", cwd: root.path)
        XCTAssertEqual(setup.status, 0, setup.output)
        var ours = original
        ours[3] = "let line4 = 400"; ours[30] = "let line31 = 3100"
        try Data((ours.joined(separator: "\n") + "\n").utf8).write(to: file)
        let main = await CommandRunner.run(command: "git commit -qam ours && git checkout -q topic", cwd: root.path)
        XCTAssertEqual(main.status, 0, main.output)
        var theirs = original
        theirs[3] = "let line4 = 401"; theirs[30] = "let line31 = 3101"; theirs[20] = "let automatic = true"
        try Data((theirs.joined(separator: "\n") + "\n").utf8).write(to: file)
        let merge = await CommandRunner.run(command: "git commit -qam theirs && git checkout -q main && git merge --no-edit topic", cwd: root.path)
        XCTAssertNotEqual(merge.status, 0)
        try Data("local unstaged".utf8).write(to: root.appendingPathComponent("other.txt"))
        let snapshot = await GitService.conflictSnapshot("file.swift", at: root.path)
        XCTAssertTrue(snapshot.editable)
        let blocks = GitConflictBlocks.parse(snapshot.working)
        XCTAssertEqual(blocks.count, 2)
        let first = try XCTUnwrap(blocks.first)
        let partial = try XCTUnwrap(GitConflictBlocks.replacing(first, choice: .ours, in: snapshot.working, expected: snapshot.working))
        let second = try XCTUnwrap(GitConflictBlocks.parse(partial).first)
        let final = try XCTUnwrap(GitConflictBlocks.replacing(second, choice: .theirs, in: partial, expected: partial))
        var expected = original
        expected[3] = ours[3]; expected[30] = theirs[30]; expected[20] = theirs[20]
        XCTAssertEqual(final, expected.joined(separator: "\n") + "\n")
        let saved = await GitService.saveConflict("file.swift", result: final, snapshot: snapshot, at: root.path)
        XCTAssertEqual(saved.status, 0, saved.output)
        XCTAssertEqual(try String(contentsOf: file), final)
        let index = await CommandRunner.run(command: "git show :file.swift", cwd: root.path)
        XCTAssertEqual(index.output, final)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("other.txt")), "local unstaged")
        let unrelatedIndex = await CommandRunner.run(command: "git show :other.txt", cwd: root.path)
        XCTAssertEqual(unrelatedIndex.output, "keep")
    }

    func testPushRejectedDetectionDistinguishesRemoteAheadFromAuthAndHooks() {
        XCTAssertTrue(GitService.isPushRejectedError("! [rejected] main -> main (non-fast-forward)\nerror: failed to push some refs to 'origin'"))
        XCTAssertTrue(GitService.isPushRejectedError("! [rejected] main -> main (fetch first)\nhint: Updates were rejected because the remote contains work that you do not have locally."))
        XCTAssertTrue(GitService.isPushRejectedError("Updates were rejected because the tip of your current branch is behind its remote counterpart."))
        XCTAssertFalse(GitService.isPushRejectedError("remote: error: GH006: Protected branch update failed.\n! [remote rejected] main -> main (pre-receive hook declined)"))
        XCTAssertFalse(GitService.isPushRejectedError("fatal: Authentication failed for 'https://example.com/repo.git'"))
        XCTAssertFalse(GitService.isPushRejectedError("Permission denied (publickey)."))
    }

    func testPullStrategyAutoStashArguments() {
        XCTAssertTrue(GitPullStrategy.merge.arguments(autoStash: true).contains("--autostash"))
        XCTAssertFalse(GitPullStrategy.merge.arguments(autoStash: false).contains("--autostash"))
        XCTAssertTrue(GitPullStrategy.rebase.arguments(autoStash: true).contains("--autostash"))
        XCTAssertTrue(GitPullStrategy.rebase.arguments(autoStash: false).contains("--no-autostash"))
        XCTAssertTrue(GitPullStrategy.fastForward.arguments(autoStash: true).contains("--autostash"))
    }

    func testSmartPullAutoStashPreservesDirtyLocalEditsAndPushRejectedRecovery() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".git-smart-pull-test-" + UUID().uuidString)
        let bare = root.appendingPathComponent("remote.git")
        let peer = root.appendingPathComponent("peer")
        let local = root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let initBare = await CommandRunner.run(command: "git init --bare -q -b main \(Shell.quote(bare.path))", cwd: root.path)
        XCTAssertEqual(initBare.status, 0, initBare.output)

        let clonePeer = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(peer.path))", cwd: root.path)
        XCTAssertEqual(clonePeer.status, 0, clonePeer.output)
        try Data("base\n".utf8).write(to: peer.appendingPathComponent("shared.txt"))
        try Data("local-init\n".utf8).write(to: peer.appendingPathComponent("local.txt"))
        let seed = await CommandRunner.run(command: "git config user.name Peer && git config user.email peer@example.com && git add . && git commit -qm seed && git push -q -u origin main", cwd: peer.path)
        XCTAssertEqual(seed.status, 0, seed.output)

        let cloneLocal = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(local.path)) && git -C \(Shell.quote(local.path)) config user.name Local && git -C \(Shell.quote(local.path)) config user.email local@example.com", cwd: root.path)
        XCTAssertEqual(cloneLocal.status, 0, cloneLocal.output)

        // Peer pushes a new commit on remote.
        try Data("base\nfrom-peer\n".utf8).write(to: peer.appendingPathComponent("shared.txt"))
        let peerPush = await CommandRunner.run(command: "git commit -qam peer-update && git push -q origin main", cwd: peer.path)
        XCTAssertEqual(peerPush.status, 0, peerPush.output)

        // Local makes a local commit on a separate file, tries to push -> rejected!
        try Data("local-committed\n".utf8).write(to: local.appendingPathComponent("local.txt"))
        let localCommit = await CommandRunner.run(command: "git commit -qam local-commit", cwd: local.path)
        XCTAssertEqual(localCommit.status, 0, localCommit.output)

        let rejected = await GitService.push(remote: "origin", branch: "main", setUpstream: false, at: local.path)
        XCTAssertNotEqual(rejected.status, 0)
        XCTAssertTrue(GitService.isPushRejectedError(rejected.output), rejected.output)

        // Local also has uncommitted dirty edit in local.txt; Smart Pull (merge + autoStash) should succeed and keep the dirty edit!
        try Data("local-committed\nlocal-dirty-wip\n".utf8).write(to: local.appendingPathComponent("local.txt"))
        let smartPull = await GitService.pull(remote: "origin", branch: "main", strategy: .merge, autoStash: true, at: local.path)
        XCTAssertEqual(smartPull.status, 0, smartPull.output)
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("shared.txt")), "base\nfrom-peer\n")
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("local.txt")), "local-committed\nlocal-dirty-wip\n")

        // Now retrying push succeeds cleanly.
        let retryPush = await GitService.push(remote: "origin", branch: "main", setUpstream: false, at: local.path)
        XCTAssertEqual(retryPush.status, 0, retryPush.output)
    }

    @MainActor
    func testWorkbenchModelChainedPushRejectedMergeAndConflictContinueFlow() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".git-idea-flow-test-" + UUID().uuidString)
        let bare = root.appendingPathComponent("remote.git")
        let peer = root.appendingPathComponent("peer")
        let local = root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let r1 = await CommandRunner.run(command: "git init --bare -q -b main \(Shell.quote(bare.path))", cwd: root.path)
        XCTAssertEqual(r1.status, 0, r1.output)
        let r2 = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(peer.path))", cwd: root.path)
        XCTAssertEqual(r2.status, 0, r2.output)
        try Data("line1\nline2\n".utf8).write(to: peer.appendingPathComponent("app.swift"))
        try Data("clean\n".utf8).write(to: peer.appendingPathComponent("other.swift"))
        let r3 = await CommandRunner.run(command: "git config user.name Peer && git config user.email peer@example.com && git add . && git commit -qm seed && git push -q -u origin main", cwd: peer.path)
        XCTAssertEqual(r3.status, 0, r3.output)

        let r4 = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(local.path)) && git -C \(Shell.quote(local.path)) config user.name Local && git -C \(Shell.quote(local.path)) config user.email local@example.com", cwd: root.path)
        XCTAssertEqual(r4.status, 0, r4.output)

        // Attach WorkbenchModel to local repo
        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "local", path: local.path)
        model.projects = [project]
        model.selectedProjectID = project.id
        await model.refreshProject(project)

        // --- Journey A: Push Rejected -> Immediate chained Pull (Merge) -> Immediate chained Push (tests no isGitBusy race!) ---
        try Data("clean\npeer-other\n".utf8).write(to: peer.appendingPathComponent("other.swift"))
        let r5 = await CommandRunner.run(command: "git commit -qam peer-other && git push -q origin main", cwd: peer.path)
        XCTAssertEqual(r5.status, 0, r5.output)

        try Data("line1\nline2\nlocal-note\n".utf8).write(to: local.appendingPathComponent("app.swift"))
        let r6 = await CommandRunner.run(command: "git commit -qam local-note", cwd: local.path)
        XCTAssertEqual(r6.status, 0, r6.output)

        let chainedResult: CommandResult = await withCheckedContinuation { continuation in
            model.syncGit(.push, remote: "origin", branch: "main", setUpstream: false, strategy: .merge, autoStash: false) { pushRes in
                XCTAssertNotEqual(pushRes.status, 0)
                XCTAssertTrue(GitService.isPushRejectedError(pushRes.output), pushRes.output)
                // Immediately chain Pull inside completion callback (must NOT fail with "Git is busy")
                model.syncGit(.pull, remote: "origin", branch: "main", setUpstream: false, strategy: .merge, autoStash: true) { pullRes in
                    XCTAssertEqual(pullRes.status, 0, "Chained pull failed: \(pullRes.output)")
                    // Immediately chain Push inside Pull completion callback
                    model.syncGit(.push, remote: "origin", branch: "main", setUpstream: false, strategy: .merge, autoStash: false) { retryRes in
                        continuation.resume(returning: retryRes)
                    }
                }
            }
        }
        XCTAssertEqual(chainedResult.status, 0, "Chained retry push failed: \(chainedResult.output)")

        // --- Journey B: Conflicting Pull -> Auto-open Conflicts List -> 3-Way Resolve -> Auto-reopen Continue -> Continue & Push ---
        let r7 = await CommandRunner.run(command: "git pull -q --no-rebase origin main", cwd: peer.path)
        XCTAssertEqual(r7.status, 0, r7.output)
        try Data("peer-conflict-line\nline2\nlocal-note\n".utf8).write(to: peer.appendingPathComponent("app.swift"))
        let r8 = await CommandRunner.run(command: "git commit -qam peer-conflict && git push -q origin main", cwd: peer.path)
        XCTAssertEqual(r8.status, 0, r8.output)

        try Data("local-conflict-line\nline2\nlocal-note\n".utf8).write(to: local.appendingPathComponent("app.swift"))
        let r9 = await CommandRunner.run(command: "git commit -qam local-conflict", cwd: local.path)
        XCTAssertEqual(r9.status, 0, r9.output)

        let conflictPullRes: CommandResult = await withCheckedContinuation { continuation in
            model.syncGit(.pull, remote: "origin", branch: "main", setUpstream: false, strategy: .merge, autoStash: true) { res in
                continuation.resume(returning: res)
            }
        }
        XCTAssertNotEqual(conflictPullRes.status, 0)
        XCTAssertEqual(model.gitOperationState, .merging)
        XCTAssertTrue(model.gitChanges.contains(where: \.isConflicted))
        XCTAssertTrue(model.showConflictListSheet, "Pull conflict should auto-open Conflicts List Sheet")

        // User clicks Merge… in Conflicts List -> opens 3-way conflict document
        model.showConflictListSheet = false
        let conflictedChange = try XCTUnwrap(model.gitChanges.first(where: \.isConflicted))
        model.openDiff(conflictedChange)
        let doc = try XCTUnwrap(model.conflictDocument)
        await doc.load()
        let blocks = GitConflictBlocks.parse(doc.result)
        XCTAssertEqual(blocks.count, 1)
        doc.result = try XCTUnwrap(GitConflictBlocks.replacing(blocks[0], choice: .oursThenTheirs, in: doc.result, expected: doc.result))

        // User clicks Apply & Resolve
        model.saveConflictDocument()
        for _ in 0..<40 where model.isGitBusy || model.conflictDocument != nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNil(model.conflictDocument)
        XCTAssertFalse(model.gitChanges.contains(where: \.isConflicted))
        XCTAssertEqual(model.gitOperationState, .merging)
        XCTAssertTrue(model.showConflictListSheet, "Resolving last conflict while merging should re-open Conflicts List for one-click Continue")

        // User clicks Continue in Conflicts List -> completes merge commit
        let continueRes: CommandResult = await withCheckedContinuation { continuation in
            model.gitAdvanced(.mergeContinue) { res in
                continuation.resume(returning: res)
            }
        }
        XCTAssertEqual(continueRes.status, 0, continueRes.output)
        XCTAssertNil(model.gitOperationState)

        // Final push succeeds
        let finalPush: CommandResult = await withCheckedContinuation { continuation in
            model.syncGit(.push, remote: "origin", branch: "main", setUpstream: false, strategy: .merge, autoStash: false) { res in
                continuation.resume(returning: res)
            }
        }
        XCTAssertEqual(finalPush.status, 0, finalPush.output)
    }

    func testProtectedBranchAndAuthErrorDetection() {
        XCTAssertTrue(GitService.isProtectedBranch("main"))
        XCTAssertTrue(GitService.isProtectedBranch("master"))
        XCTAssertTrue(GitService.isProtectedBranch("release/2.0"))
        XCTAssertTrue(GitService.isProtectedBranch("hotfix/urgent"))
        XCTAssertFalse(GitService.isProtectedBranch("feature/login"))
        XCTAssertFalse(GitService.isProtectedBranch("dev-wzh"))

        XCTAssertTrue(GitService.isAuthenticationError("fatal: Authentication failed for 'https://gitee.com/demo.git'"))
        XCTAssertTrue(GitService.isAuthenticationError("Permission denied (publickey)."))
        XCTAssertFalse(GitService.isAuthenticationError("! [rejected] main -> main (non-fast-forward)"))
    }

    func testDiscardTrackedFileSavesSafetyBackupPatchInsideGitDir() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".git-rollback-backup-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("important.swift")
        try Data("let v = 1\n".utf8).write(to: file)
        let setup = await CommandRunner.run(command: "git init -q -b main && git config user.name Test && git config user.email test@example.com && git add . && git commit -qm init", cwd: root.path)
        XCTAssertEqual(setup.status, 0, setup.output)

        // Modify tracked file and discard it
        try Data("let v = 999 // precious local work\n".utf8).write(to: file)
        let discard = await GitService.fileAction(.discard, path: "important.swift", at: root.path)
        XCTAssertEqual(discard.status, 0, discard.output)
        XCTAssertEqual(try String(contentsOf: file), "let v = 1\n")

        // Verify a safety backup patch was created inside .git/codeflight-rollback-backup/
        let backupDir = root.appendingPathComponent(".git/codeflight-rollback-backup")
        let patches = try FileManager.default.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: nil)
        XCTAssertFalse(patches.isEmpty, "Expected rollback safety backup patch")
        let patchContent = try String(contentsOf: patches[0])
        XCTAssertTrue(patchContent.contains("precious local work"), patchContent)
    }

    @MainActor
    func testDirectUpdateProjectPullsWithoutDialogWhenUpstreamExistsAndFallsBackWhenMissing() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".git-direct-pull-test-" + UUID().uuidString)
        let bare = root.appendingPathComponent("remote.git")
        let peer = root.appendingPathComponent("peer")
        let local = root.appendingPathComponent("local")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let r1 = await CommandRunner.run(command: "git init --bare -q -b main \(Shell.quote(bare.path))", cwd: root.path)
        XCTAssertEqual(r1.status, 0, r1.output)
        let r2 = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(peer.path))", cwd: root.path)
        XCTAssertEqual(r2.status, 0, r2.output)
        try Data("v1\n".utf8).write(to: peer.appendingPathComponent("note.txt"))
        let r3 = await CommandRunner.run(command: "git config user.name Peer && git config user.email peer@example.com && git add . && git commit -qm seed && git push -q -u origin main", cwd: peer.path)
        XCTAssertEqual(r3.status, 0, r3.output)
        let r4 = await CommandRunner.run(command: "git clone -q \(Shell.quote(bare.path)) \(Shell.quote(local.path)) && git -C \(Shell.quote(local.path)) config user.name Local && git -C \(Shell.quote(local.path)) config user.email local@example.com", cwd: root.path)
        XCTAssertEqual(r4.status, 0, r4.output)

        // Peer pushes v2
        try Data("v2\n".utf8).write(to: peer.appendingPathComponent("note.txt"))
        let r5 = await CommandRunner.run(command: "git commit -qam v2 && git push -q origin main", cwd: peer.path)
        XCTAssertEqual(r5.status, 0, r5.output)

        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "local", path: local.path)
        model.projects = [project]
        model.selectedProjectID = project.id
        await model.refreshProject(project)

        // Case 1: Upstream exists -> direct pull without opening GitSyncSheet!
        model.gitAction(.pull)
        for _ in 0..<80 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if !model.isGitBusy, (try? String(contentsOf: local.appendingPathComponent("note.txt"))) == "v2\n" { break }
        }
        XCTAssertNil(model.gitSyncKind, "Direct pull should NOT pop up GitSyncSheet when upstream is configured")
        XCTAssertEqual(try String(contentsOf: local.appendingPathComponent("note.txt")), "v2\n")

        // Case 2: Branch without upstream -> falls back to opening GitSyncSheet(.pull)
        let r6 = await CommandRunner.run(command: "git checkout -q -b local-only", cwd: local.path)
        XCTAssertEqual(r6.status, 0, r6.output)
        await model.refreshProject(project)
        model.gitAction(.pull)
        for _ in 0..<40 where model.gitSyncKind == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(model.gitSyncKind, .pull, "Branch without upstream should open GitSyncSheet(.pull)")
    }
}
