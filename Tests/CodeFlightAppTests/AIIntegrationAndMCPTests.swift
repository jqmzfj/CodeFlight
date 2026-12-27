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

    func testReasoningModelsOmitTemperatureParameterInOpenAIRequests() throws {
        let reasoningEndpoint = ResolvedAIModelEndpoint(
            provider: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            apiKey: "sk-test",
            model: "o3-mini"
        )
        let req = try AIClientService.buildRequest(system: "sys", user: "hi", endpoint: reasoningEndpoint)
        let body = try XCTUnwrap(req.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["temperature"], "o3/reasoner models must not send temperature")

        let standardEndpoint = ResolvedAIModelEndpoint(
            provider: .openAICompatible,
            baseURL: "https://api.deepseek.com/v1",
            apiKey: "sk-test",
            model: "deepseek-chat"
        )
        let stdReq = try AIClientService.buildRequest(system: "sys", user: "hi", endpoint: standardEndpoint)
        let stdJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(stdReq.httpBody)) as? [String: Any])
        XCTAssertNotNil(stdJSON["temperature"])
    }

    @MainActor
    func testLiveLoopbackTCPMCPServerEnforcesBearerAuthAndServesHealthAndTools() async throws {
        let model = WorkbenchModel(restoringSession: false)
        let server = model.mcpServer
        defer { server.stop() }

        let port = Int.random(in: 49200...59200)
        var cfg = AIConfiguration()
        cfg.mcpEnabled = true
        cfg.mcpPort = port
        cfg.mcpAuthToken = "test-bearer-token-xyz"
        server.apply(config: cfg)

        // Wait for NWListener to become ready
        for _ in 0..<40 where !server.isRunning {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(server.isRunning, "MCP loopback TCP listener should start cleanly: \(server.lastError ?? "")")

        // 1. GET /health succeeds without token
        let (healthData, healthResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        XCTAssertEqual((healthResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(data: healthData, encoding: .utf8)?.contains("CodeFlight-MCP") == true)

        // 2. POST /mcp without Bearer token is rejected with 401
        var unauthReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        unauthReq.httpMethod = "POST"
        unauthReq.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
        let (_, unauthResp) = try await URLSession.shared.data(for: unauthReq)
        XCTAssertEqual((unauthResp as? HTTPURLResponse)?.statusCode, 401)

        // 3. POST /mcp with valid Bearer token returns 200 JSON-RPC tools/list
        var authReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        authReq.httpMethod = "POST"
        authReq.setValue("Bearer test-bearer-token-xyz", forHTTPHeaderField: "Authorization")
        authReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        authReq.httpBody = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        let (authData, authResp) = try await URLSession.shared.data(for: authReq)
        XCTAssertEqual((authResp as? HTTPURLResponse)?.statusCode, 200)
        let text = String(data: authData, encoding: .utf8) ?? ""
        XCTAssertTrue(text.contains("get_latest_ai_findings"))
        XCTAssertTrue(text.contains("open_push_dialog"))
    }

    func testProxyParserAndPerTierProxyOptInWithLoopbackBypass() throws {
        // 1. Proxy parser variants
        let httpProxy = AIProxyParser.parse("http://127.0.0.1:7890")
        XCTAssertEqual(httpProxy?.scheme, .http)
        XCTAssertEqual(httpProxy?.host, "127.0.0.1")
        XCTAssertEqual(httpProxy?.port, 7890)

        let socksProxy = AIProxyParser.parse("socks5://127.0.0.1:7891")
        XCTAssertEqual(socksProxy?.scheme, .socks5)
        XCTAssertEqual(socksProxy?.port, 7891)

        let hostPortOnly = AIProxyParser.parse("127.0.0.1:7890")
        XCTAssertEqual(hostPortOnly?.scheme, .http)
        XCTAssertEqual(hostPortOnly?.port, 7890)

        let barePort = AIProxyParser.parse("7890")
        XCTAssertEqual(barePort?.scheme, .http)
        XCTAssertEqual(barePort?.host, "127.0.0.1")
        XCTAssertEqual(barePort?.port, 7890)

        let authProxy = AIProxyParser.parse("http://alice:secret123@127.0.0.1:8080")
        XCTAssertEqual(authProxy?.username, "alice")
        XCTAssertEqual(authProxy?.password, "secret123")

        XCTAssertNil(AIProxyParser.parse("ftp://127.0.0.1:21"))
        XCTAssertNil(AIProxyParser.parse("not-a-proxy"))

        // 2. Per-tier opt-in: Primary direct (DeepSeek) + Reasoning proxied (Claude) + Fast local Ollama auto-bypass
        var cfg = AIConfiguration()
        cfg.proxyURL = "socks5://127.0.0.1:7891"
        cfg.provider = .openAICompatible
        cfg.baseURL = "https://api.deepseek.com/v1"
        cfg.apiKey = "sk-deepseek"
        cfg.primaryModel = "deepseek-chat"
        cfg.primaryUseProxy = false

        cfg.reasoningSlot = AIModelSlot(
            reusePrimaryEndpoint: false,
            provider: .anthropic,
            baseURL: "https://api.anthropic.com/v1",
            apiKey: "sk-ant-123",
            model: "claude-sonnet-4-20250514",
            useProxy: true
        )

        cfg.fastSlot = AIModelSlot(
            reusePrimaryEndpoint: false,
            provider: .openAICompatible,
            baseURL: "http://127.0.0.1:11434/v1",
            apiKey: "",
            model: "qwen2.5-coder:7b",
            useProxy: true // even if checked, loopback target must bypass proxy
        )

        XCTAssertNil(cfg.resolvedEndpoint(for: .primary).proxy)
        XCTAssertEqual(cfg.resolvedEndpoint(for: .reasoning).proxy?.scheme, .socks5)
        XCTAssertEqual(cfg.resolvedEndpoint(for: .reasoning).proxy?.port, 7891)
        XCTAssertNil(cfg.resolvedEndpoint(for: .fast).proxy, "Loopback target (Ollama) must always bypass proxy")

        // 3. CFNetwork proxy dictionary generation
        let httpDict = AIClientService.proxyDictionary(for: httpProxy!)
        XCTAssertEqual(httpDict[kCFNetworkProxiesHTTPEnable as String] as? Int, 1)
        XCTAssertEqual(httpDict[kCFNetworkProxiesHTTPSPort as String] as? Int, 7890)
        let socksDict = AIClientService.proxyDictionary(for: socksProxy!)
        XCTAssertEqual(socksDict[kCFNetworkProxiesSOCKSEnable as String] as? Int, 1)
        XCTAssertEqual(socksDict[kCFNetworkProxiesSOCKSPort as String] as? Int, 7891)

        // 4. Proxy URL with credentials is encrypted on disk
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-proxy-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = AIConfigurationStore(fileURL: tempDir.appendingPathComponent("ai-config.json"))
        cfg.proxyURL = "http://user:SuperSecretProxyPass@127.0.0.1:7890"
        XCTAssertTrue(store.save(cfg))
        let rawOnDisk = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(rawOnDisk.contains("SuperSecretProxyPass"))
        XCTAssertEqual(store.load().proxyURL, cfg.proxyURL)
    }

    func testConflictSuggestionConfidenceParsingAndFailSafeHumanIntervention() {
        // 1. High-confidence mechanical conflict
        let mechanicalJSON = """
        {"oursIntent":"Add OSLog import","theirsIntent":"Add CryptoKit import","conflictType":"mechanical","needsHumanDecision":false,"reason":"Two independent imports","mergedCode":"import OSLog\\nimport CryptoKit"}
        """
        let mech = AIClientService.parseConflictSuggestion(mechanicalJSON)
        XCTAssertEqual(mech.conflictType, .mechanical)
        XCTAssertFalse(mech.needsHumanDecision)
        XCTAssertTrue(mech.canAutoApply)

        // 2. Business conflict forces human decision
        let businessJSON = """
        {"oursIntent":"Discount 10%","theirsIntent":"Discount 20%","conflictType":"business","needsHumanDecision":true,"reason":"Pricing rule divergence","mergedCode":""}
        """
        let biz = AIClientService.parseConflictSuggestion(businessJSON)
        XCTAssertEqual(biz.conflictType, .business)
        XCTAssertTrue(biz.needsHumanDecision)
        XCTAssertFalse(biz.canAutoApply)

        // 3. Fail-safe: even if model claims needsHumanDecision=false, conflict markers or business type must block auto-apply
        let leakyJSON = """
        {"oursIntent":"A","theirsIntent":"B","conflictType":"mechanical","needsHumanDecision":false,"reason":"ok","mergedCode":"<<<<<<< HEAD\\nfoo\\n=======\\nbar\\n>>>>>>> main"}
        """
        let leaky = AIClientService.parseConflictSuggestion(leakyJSON)
        XCTAssertTrue(leaky.needsHumanDecision)
        XCTAssertFalse(leaky.canAutoApply)

        // 4. Unstructured fallback forces human review
        let unstructured = AIClientService.parseConflictSuggestion("just some code")
        XCTAssertTrue(unstructured.needsHumanDecision)
        XCTAssertFalse(unstructured.canAutoApply)

        // 5. External AI handoff prompt contains key context
        let handoff = AIClientService.formatConflictForExternalAI(
            projectPath: "/tmp/demo",
            file: "Pricing.swift",
            base: "let discount = 0.05",
            ours: "let discount = 0.10",
            theirs: "let discount = 0.20",
            suggestion: biz,
            language: .chinese
        )
        XCTAssertTrue(handoff.contains("Pricing.swift"))
        XCTAssertTrue(handoff.contains("Pricing rule divergence"))
        XCTAssertTrue(handoff.contains("let discount = 0.10"))
        XCTAssertTrue(handoff.contains("let discount = 0.20"))
    }

    func testGeminiUsesHeaderNotQueryKeyAndInvalidURLIsRejected() throws {
        let geminiEndpoint = ResolvedAIModelEndpoint(
            provider: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            apiKey: "AIzaSecretHeaderOnlyKey",
            model: "gemini-2.5-flash"
        )
        let req = try AIClientService.buildRequest(system: "s", user: "u", endpoint: geminiEndpoint)
        XCTAssertFalse(req.url?.absoluteString.contains("AIzaSecretHeaderOnlyKey") ?? true, "Gemini API key must never be placed in URL query string")
        XCTAssertEqual(req.value(forHTTPHeaderField: "x-goog-api-key"), "AIzaSecretHeaderOnlyKey")

        let badEndpoint = ResolvedAIModelEndpoint(
            provider: .openAICompatible,
            baseURL: "api.deepseek.com/v1",
            apiKey: "sk-test",
            model: "deepseek-chat"
        )
        XCTAssertThrowsError(try AIClientService.buildRequest(system: "s", user: "u", endpoint: badEndpoint))
    }

    @MainActor
    func testMCPHTTPParserRejectsNegativeContentLengthAndOpenFileBlocksPathTraversal() async throws {
        // Negative Content-Length must never crash Range slicing
        let malformed = Data("POST /mcp HTTP/1.1\r\nContent-Length: -10\r\n\r\n{}".utf8)
        XCTAssertNil(CodeFlightMCPServer.parseHTTPRequest(malformed))

        // open_file must block paths outside open workspaces
        let model = WorkbenchModel(restoringSession: false)
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-mcp-sandbox-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let project = Project(name: "Sandbox", path: tempDir.path)
        model.projects = [project]
        model.selectedProjectID = project.id

        let callBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 99,
            "method": "tools/call",
            "params": ["name": "open_file", "arguments": ["path": "/etc/hosts", "line": 1]]
        ])
        let respData = await model.mcpServer.handleJSONRPC(body: callBody)
        let respJSON = try JSONSerialization.jsonObject(with: respData) as? [String: Any]
        let result = respJSON?["result"] as? [String: Any]
        XCTAssertEqual(result?["isError"] as? Bool, true)
        let content = (result?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        XCTAssertTrue(content.contains("Access denied"))
    }
}
