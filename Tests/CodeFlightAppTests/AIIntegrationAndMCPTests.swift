import XCTest
@testable import CodeFlightApp

final class AIIntegrationAndMCPTests: XCTestCase {
    func testAPIKeysAreEncryptedOnDiskWith0600PermissionsAndRoundTripCleanly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codeflight-ai-config-test-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("ai-config.json")
        let store = AIConfigurationStore(fileURL: fileURL)

        var cfg = AIConfiguration()
        XCTAssertFalse(cfg.mcpEnabled, "MCP must default to OFF")
        cfg.apiKey = "sk-live-primary-secret-98765"
        cfg.fastSlot = AIModelSlot(reusePrimaryEndpoint: false, provider: .gemini, baseURL: AIProviderKind.gemini.defaultBaseURL, apiKey: "AIzaSySecretFastKey123", model: "gemini-2.5-flash")
        cfg.reasoningSlot = AIModelSlot(reusePrimaryEndpoint: false, provider: .anthropic, baseURL: AIProviderKind.anthropic.defaultBaseURL, apiKey: "sk-ant-reasoning-secret-777", model: "claude-opus-4-20250514")

        XCTAssertTrue(store.save(cfg))

        // Verify disk file contains ZERO plaintext keys
        let rawDisk = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertFalse(rawDisk.contains("sk-live-primary-secret-98765"))
        XCTAssertFalse(rawDisk.contains("AIzaSySecretFastKey123"))
        XCTAssertFalse(rawDisk.contains("sk-ant-reasoning-secret-777"))
        XCTAssertTrue(rawDisk.contains("enc:v1:"))

        // Verify strict 0600 POSIX permissions
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Verify round-trip decryption
        let loaded = store.load()
        XCTAssertEqual(loaded.apiKey, "sk-live-primary-secret-98765")
        XCTAssertEqual(loaded.fastSlot.apiKey, "AIzaSySecretFastKey123")
        XCTAssertEqual(loaded.reasoningSlot.apiKey, "sk-ant-reasoning-secret-777")
    }

    func testThreeTierModelRoutingFallsBackToPrimaryAndSupportsEndpointReuse() {
        var cfg = AIConfiguration()
        cfg.provider = .openAICompatible
        cfg.baseURL = "https://api.deepseek.com/v1"
        cfg.apiKey = "sk-main"
        cfg.primaryModel = "deepseek-chat"

        // Empty optional slots fall back to primary
        XCTAssertEqual(cfg.resolvedEndpoint(for: .fast).model, "deepseek-chat")
        XCTAssertEqual(cfg.resolvedEndpoint(for: .reasoning).model, "deepseek-chat")

        // Reuse primary endpoint with different model name
        cfg.reasoningSlot.reusePrimaryEndpoint = true
        cfg.reasoningSlot.model = "deepseek-reasoner"
        let reasoning = cfg.resolvedEndpoint(for: .reasoning)
        XCTAssertEqual(reasoning.model, "deepseek-reasoner")
        XCTAssertEqual(reasoning.baseURL, "https://api.deepseek.com/v1")
        XCTAssertEqual(reasoning.apiKey, "sk-main")

        // Independent Ollama endpoint for fast tier (no API key required on localhost)
        cfg.fastSlot = AIModelSlot(reusePrimaryEndpoint: false, provider: .openAICompatible, baseURL: "http://127.0.0.1:11434/v1", apiKey: "", model: "qwen2.5-coder:7b")
        let fast = cfg.resolvedEndpoint(for: .fast)
        XCTAssertEqual(fast.model, "qwen2.5-coder:7b")
        XCTAssertEqual(fast.baseURL, "http://127.0.0.1:11434/v1")
        XCTAssertTrue(fast.isConfigured)
    }

    func testFilterNoisyDiffSkipsLockfilesAndMinifiedBundles() {
        let rawDiff = """
        diff --git a/pnpm-lock.yaml b/pnpm-lock.yaml
        +huge lockfile line
        diff --git a/Sources/OrderService.swift b/Sources/OrderService.swift
        +let total = price * count
        diff --git a/dist/app.min.js b/dist/app.min.js
        +minified garbage
        """
        let filtered = AIClientService.filterNoisyDiff(rawDiff)
        XCTAssertFalse(filtered.contains("pnpm-lock.yaml"))
        XCTAssertFalse(filtered.contains("app.min.js"))
        XCTAssertTrue(filtered.contains("OrderService.swift"))
        XCTAssertTrue(filtered.contains("let total = price * count"))
    }

    func testMultiProviderResponseParsingAndReviewConflictParsers() {
        let openAI = Data(#"{"choices":[{"message":{"content":"feat: add search"}}]}"#.utf8)
        XCTAssertEqual(AIClientService.parseResponseText(data: openAI, provider: .openAICompatible), "feat: add search")

        let anthropic = Data(#"{"content":[{"type":"text","text":"fix: nil guard"}]}"#.utf8)
        XCTAssertEqual(AIClientService.parseResponseText(data: anthropic, provider: .anthropic), "fix: nil guard")

        let gemini = Data(#"{"candidates":[{"content":{"parts":[{"text":"refactor: clean parser"}]}}]}"#.utf8)
        XCTAssertEqual(AIClientService.parseResponseText(data: gemini, provider: .gemini), "refactor: clean parser")

        let reviewJSON = """
        ```json
        [{"severity":"high","file":"Sources/App.swift","line":42,"title":"Potential force unwrap","detail":"Use guard let instead."}]
        ```
        """
        let issues = AIClientService.parseReviewIssues(reviewJSON)
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues[0].severity, .high)
        XCTAssertEqual(issues[0].file, "Sources/App.swift")
        XCTAssertEqual(issues[0].line, 42)

        let conflictJSON = #"{"oursIntent":"Add timeout","theirsIntent":"Add retry","mergedCode":"let timeout = 30\nlet retries = 3"}"#
        let suggestion = AIClientService.parseConflictSuggestion(conflictJSON)
        XCTAssertEqual(suggestion.oursIntent, "Add timeout")
        XCTAssertEqual(suggestion.theirsIntent, "Add retry")
        XCTAssertFalse(GitService.containsConflictMarkers(suggestion.mergedCode))
    }

    func testSkillInstallerWritesValidSkillWithZeroSecrets() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("codeflight-skill-test-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let skillURL = dir.appendingPathComponent("SKILL.md")

        XCTAssertTrue(CodeFlightSkillInstaller.installSkill(port: 47832, to: skillURL))
        let content = try String(contentsOf: skillURL, encoding: .utf8)
        XCTAssertTrue(content.hasPrefix("---\nname: codeflight"))
        XCTAssertTrue(content.contains("get_latest_ai_findings"))
        XCTAssertTrue(content.contains("open_push_dialog"))
        XCTAssertFalse(content.contains("sk-"))
        XCTAssertFalse(content.contains("bearer_token"))
    }

    @MainActor
    func testMCPServerJSONRPCFindingsBlocklistPushDialogAndConfirmationDeny() async throws {
        let workspace = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = workspace.appendingPathComponent(".mcp-server-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let initGit = await CommandRunner.run(command: "git init -q -b main && git config user.name Test && git config user.email test@example.com", cwd: root.path)
        XCTAssertEqual(initGit.status, 0, initGit.output)

        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "mcp-demo", path: root.path)
        model.projects = [project]
        model.selectedProjectID = project.id
        model.isGitRepository = true
        model.latestAIReviewIssues = [
            AICodeReviewIssue(severity: .high, file: "main.swift", line: 12, title: "Nil crash", detail: "Guard optional.")
        ]
        model.latestAIDiagnosis = "Port 8001 already in use"

        let server = model.mcpServer
        server.attach(model: model)

        func callRPC(_ payload: [String: Any]) async throws -> [String: Any] {
            let body = try JSONSerialization.data(withJSONObject: payload)
            let data = await server.handleJSONRPC(body: body)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // 1. initialize returns confirmation instructions
        let initResp = try await callRPC(["jsonrpc": "2.0", "id": 1, "method": "initialize"])
        let initRes = try XCTUnwrap(initResp["result"] as? [String: Any])
        let instructions = try XCTUnwrap(initRes["instructions"] as? String)
        XCTAssertTrue(instructions.contains("get_latest_ai_findings"))

        // 2. get_latest_ai_findings returns cached issues & diagnosis
        let findingsResp = try await callRPC([
            "jsonrpc": "2.0", "id": 2, "method": "tools/call",
            "params": ["name": "get_latest_ai_findings", "arguments": [:]]
        ])
        let findingsRes = try XCTUnwrap(findingsResp["result"] as? [String: Any])
        XCTAssertEqual(findingsRes["isError"] as? Bool, false)
        let contentArr = try XCTUnwrap(findingsRes["content"] as? [[String: Any]])
        let findingText = try XCTUnwrap(contentArr.first?["text"] as? String)
        XCTAssertTrue(findingText.contains("Nil crash"))
        XCTAssertTrue(findingText.contains("Port 8001 already in use"))

        // 3. Hard-blocked destructive tools always return isError = true
        for forbidden in ["git_push", "git_force_push", "git_reset_hard", "git_discard", "get_api_key"] {
            let blockedResp = try await callRPC([
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": ["name": forbidden, "arguments": [:]]
            ])
            let blockedRes = try XCTUnwrap(blockedResp["result"] as? [String: Any])
            XCTAssertEqual(blockedRes["isError"] as? Bool, true, "\(forbidden) must be blocked")
        }

        // 4. open_push_dialog opens Push UI sheet without pushing
        let pushDialogResp = try await callRPC([
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": ["name": "open_push_dialog", "arguments": [:]]
        ])
        let pushDialogRes = try XCTUnwrap(pushDialogResp["result"] as? [String: Any])
        XCTAssertEqual(pushDialogRes["isError"] as? Bool, false)
        XCTAssertEqual(model.gitSyncKind, .push)

        // 5. Local Git write respects user Deny via confirmationHandler
        var promptedTitle: String?
        server.confirmationHandler = { title, _ in
            promptedTitle = title
            return false
        }
        let commitResp = try await callRPC([
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": ["name": "git_commit", "arguments": ["message": "test"]]
        ])
        let commitRes = try XCTUnwrap(commitResp["result"] as? [String: Any])
        XCTAssertNotNil(promptedTitle)
        XCTAssertEqual(commitRes["isError"] as? Bool, true)
    }
}
