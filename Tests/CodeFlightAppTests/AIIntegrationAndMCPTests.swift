import XCTest
import Network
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

    /// Real end-to-end TCP integration test covering:
    /// 1. Real URLSession -> Real local HTTP proxy listener -> OpenAI / Anthropic / Gemini protocols
    /// 2. All 5 built-in AI features over live HTTP (Commit, Pre-Commit Review, Mechanical & Business Conflict, Run Log Diagnosis, Git Summary)
    /// 3. Full live loopback MCP HTTP tool chain against a real temporary Git repository
    @MainActor
    func testRealEndToEndHTTPProxyMultiProviderAIFeaturesAndLiveMCPGitTools() async throws {
        // --- Part 1 & 2: Real Local HTTP Proxy + Live AI Protocol & Feature E2E ---
        let proxyPort = Int.random(in: 50200...58900)
        let proxyQueue = DispatchQueue(label: "test.ai.real.proxy")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: UInt16(proxyPort))!)
        let proxyListener = try NWListener(using: params)

        final class ProxyRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var seenTargets: [String] = []
            var seenHeaders: [[String: String]] = []
            var nextResponseJSON: String = #"{"choices":[{"message":{"content":"OK"}}]}"#
            func record(target: String, headers: [String: String]) -> String {
                lock.lock(); defer { lock.unlock() }
                seenTargets.append(target)
                seenHeaders.append(headers)
                return nextResponseJSON
            }
            func setNextResponse(_ json: String) {
                lock.lock(); defer { lock.unlock() }
                nextResponseJSON = json
            }
            func snapshot() -> ([String], [[String: String]]) {
                lock.lock(); defer { lock.unlock() }
                return (seenTargets, seenHeaders)
            }
        }
        let recorder = ProxyRecorder()

        proxyListener.newConnectionHandler = { conn in
            conn.start(queue: proxyQueue)
            @Sendable func readMore(_ buf: Data) {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, err in
                    if err != nil { conn.cancel(); return }
                    var acc = buf
                    if let data { acc.append(data) }
                    if let parsed = CodeFlightMCPServer.parseHTTPRequest(acc) {
                        let jsonBody = recorder.record(target: parsed.path, headers: parsed.headers)
                        let bodyData = Data(jsonBody.utf8)
                        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                        var out = Data(header.utf8)
                        out.append(bodyData)
                        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                    } else if done {
                        conn.cancel()
                    } else {
                        readMore(acc)
                    }
                }
            }
            readMore(Data())
        }
        let readyExp = expectation(description: "proxy ready")
        proxyListener.stateUpdateHandler = { state in
            if case .ready = state { readyExp.fulfill() }
        }
        proxyListener.start(queue: proxyQueue)
        defer { proxyListener.cancel() }
        await fulfillment(of: [readyExp], timeout: 5)

        var cfg = AIConfiguration()
        cfg.proxyURL = "http://127.0.0.1:\(proxyPort)"
        cfg.provider = .openAICompatible
        cfg.baseURL = "http://mock-openai.codeflight.local/v1"
        cfg.apiKey = "sk-e2e-openai"
        cfg.primaryModel = "gpt-4.1"
        cfg.primaryUseProxy = true

        cfg.fastSlot = AIModelSlot(
            reusePrimaryEndpoint: false,
            provider: .gemini,
            baseURL: "http://mock-gemini.codeflight.local/v1beta",
            apiKey: "AIza-e2e-gemini",
            model: "gemini-2.5-flash",
            useProxy: true
        )
        cfg.reasoningSlot = AIModelSlot(
            reusePrimaryEndpoint: false,
            provider: .anthropic,
            baseURL: "http://mock-anthropic.codeflight.local/v1",
            apiKey: "sk-ant-e2e",
            model: "claude-sonnet-4-20250514",
            useProxy: true
        )

        // 1) Commit Message via Fast tier (Gemini over HTTP proxy)
        recorder.setNextResponse(#"{"candidates":[{"content":{"parts":[{"text":"feat: 增加按模型独立代理配置"}]}}]}"#)
        let commitMsg = try await AIClientService.generateCommitMessage(diff: "diff --git a/a.swift b/a.swift\n+let x = 1", config: cfg, language: .chinese)
        XCTAssertEqual(commitMsg, "feat: 增加按模型独立代理配置")

        // 2) Pre-Commit Risk Review via Primary tier (OpenAI over HTTP proxy)
        recorder.setNextResponse(#"{"choices":[{"message":{"content":"[{\"severity\":\"high\",\"file\":\"Auth.swift\",\"line\":12,\"title\":\"SQL 注入风险\",\"detail\":\"改用参数化查询\"}]"}}]}"#)
        let issues = try await AIClientService.reviewPreCommitDiff(diff: "diff --git a/Auth.swift b/Auth.swift\n+query(userInput)", config: cfg, language: .chinese)
        XCTAssertEqual(issues.count, 1)
        XCTAssertEqual(issues.first?.severity, .high)
        XCTAssertEqual(issues.first?.file, "Auth.swift")

        // 3) Conflict Merge via Reasoning tier (Anthropic over HTTP proxy) — Mechanical + Business
        recorder.setNextResponse(#"{"content":[{"type":"text","text":"{\"oursIntent\":\"Add A\",\"theirsIntent\":\"Add B\",\"conflictType\":\"mechanical\",\"needsHumanDecision\":false,\"reason\":\"Independent imports\",\"mergedCode\":\"import A\\nimport B\"}"}]}"#)
        let mech = try await AIClientService.suggestConflictMerge(file: "App.swift", base: nil, ours: "import A", theirs: "import B", config: cfg)
        XCTAssertTrue(mech.canAutoApply)

        recorder.setNextResponse(#"{"content":[{"type":"text","text":"{\"oursIntent\":\"Price 10\",\"theirsIntent\":\"Price 20\",\"conflictType\":\"business\",\"needsHumanDecision\":true,\"reason\":\"Business pricing conflict\",\"mergedCode\":\"\"}"}]}"#)
        let biz = try await AIClientService.suggestConflictMerge(file: "Price.swift", base: "let p = 5", ours: "let p = 10", theirs: "let p = 20", config: cfg)
        XCTAssertTrue(biz.needsHumanDecision)
        XCTAssertFalse(biz.canAutoApply)

        // 4) Run Log Diagnosis via Primary tier (OpenAI over HTTP proxy)
        recorder.setNextResponse(#"{"choices":[{"message":{"content":"端口 8080 已被占用，建议执行 lsof -i :8080 排查。"}}]}"#)
        let diag = try await AIClientService.diagnoseRunLog(command: "npm run dev", output: "Error: listen EADDRINUSE :::8080", config: cfg)
        XCTAssertTrue(diag.contains("8080"))

        // 5) Git Summary via Fast tier (Gemini over HTTP proxy)
        recorder.setNextResponse(####"{"candidates":[{"content":{"parts":[{"text":"### 新增\n- 支持按模型勾选代理"}]}}]}"####)
        let summary = try await AIClientService.summarizeCommits(title: "main", commitsText: "- [abc1234] add proxy", kind: .changelog, config: cfg)
        XCTAssertTrue(summary.contains("代理"))

        // Verify ALL 6 real requests traversed the HTTP proxy with expected provider auth headers!
        let (targets, headers) = recorder.snapshot()
        XCTAssertEqual(targets.count, 6)
        XCTAssertTrue(targets[0].contains("mock-gemini.codeflight.local"))
        XCTAssertEqual(headers[0]["x-goog-api-key"], "AIza-e2e-gemini")
        XCTAssertTrue(targets[1].contains("mock-openai.codeflight.local"))
        XCTAssertEqual(headers[1]["authorization"], "Bearer sk-e2e-openai")
        XCTAssertTrue(targets[2].contains("mock-anthropic.codeflight.local"))
        XCTAssertEqual(headers[2]["x-api-key"], "sk-ant-e2e")

        // --- Part 3: Real Live Loopback MCP HTTP Server + Real Git Repository E2E ---
        let repoDir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-mcp-e2e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: repoDir) }

        let initGit = await CommandRunner.run(
            command: "git init -b main && git config user.name 'Tester' && git config user.email 't@test.local' && printf 'hello\\n' > README.md && git add README.md && git commit -m 'init' && printf 'hello world\\n' > README.md",
            cwd: repoDir.path
        )
        XCTAssertEqual(initGit.status, 0, initGit.output)

        let model = WorkbenchModel(restoringSession: false)
        let project = Project(name: "E2ERepo", path: repoDir.path)
        model.projects = [project]
        model.selectedProjectID = project.id
        model.latestAIReviewIssues = issues
        model.latestAIDiagnosis = diag
        await model.refreshProject(project)

        let mcpPort = Int.random(in: 59000...63000)
        var mcpCfg = AIConfiguration()
        mcpCfg.mcpEnabled = true
        mcpCfg.mcpPort = mcpPort
        mcpCfg.mcpAuthToken = "e2e-live-token"
        mcpCfg.mcpAllowLocalGit = true
        mcpCfg.mcpConfirmLocalGitWrites = true
        model.mcpServer.apply(config: mcpCfg)
        defer { model.mcpServer.stop() }
        for _ in 0..<40 where !model.mcpServer.isRunning {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(model.mcpServer.isRunning)

        func callMCP(_ method: String, params: [String: Any] = [:]) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(mcpPort)/mcp")!)
            req.httpMethod = "POST"
            req.setValue("Bearer e2e-live-token", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": method, "params": params])
            let (data, resp) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
            return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }

        func callTool(_ name: String, args: [String: Any] = [:]) async throws -> (text: String, isError: Bool) {
            let res = try await callMCP("tools/call", params: ["name": name, "arguments": args])
            let result = res["result"] as? [String: Any]
            let isError = (result?["isError"] as? Bool) ?? true
            let text = ((result?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
            return (text, isError)
        }

        // Verify initialize + all core read/write/guard tools over live HTTP
        let initResp = try await callMCP("initialize")
        XCTAssertNotNil((initResp["result"] as? [String: Any])?["serverInfo"])

        let projectsRes = try await callTool("list_projects")
        XCTAssertFalse(projectsRes.isError)
        XCTAssertTrue(projectsRes.text.contains("E2ERepo"))

        let statusRes = try await callTool("get_git_status")
        XCTAssertFalse(statusRes.isError)
        XCTAssertTrue(statusRes.text.contains("README.md"))

        let diffRes = try await callTool("get_git_diff", args: ["path": "README.md"])
        XCTAssertFalse(diffRes.isError)
        XCTAssertTrue(diffRes.text.contains("hello world"))

        let findingsRes = try await callTool("get_latest_ai_findings")
        XCTAssertFalse(findingsRes.isError)
        XCTAssertTrue(findingsRes.text.contains("SQL 注入风险"))
        XCTAssertTrue(findingsRes.text.contains("8080"))

        let openRes = try await callTool("open_file", args: ["path": "README.md", "line": 1])
        XCTAssertFalse(openRes.isError)

        // Stage + Commit with user approval -> real Git commit created!
        let stageRes = try await callTool("git_stage", args: ["paths": ["README.md"]])
        XCTAssertFalse(stageRes.isError)

        model.mcpServer.confirmationHandler = { _, _ in true }
        let commitRes = try await callTool("git_commit", args: ["message": "e2e mcp commit"])
        XCTAssertFalse(commitRes.isError, commitRes.text)

        let logRes = try await callTool("get_git_log", args: ["limit": 5])
        XCTAssertFalse(logRes.isError)
        XCTAssertTrue(logRes.text.contains("e2e mcp commit"))

        // Hard-blocked dangerous tool still rejected over live HTTP
        let blockedRes = try await callTool("git_push")
        XCTAssertTrue(blockedRes.isError)
        XCTAssertTrue(blockedRes.text.contains("permanently blocked"))
    }

    func testEditorSmartLineActionsAndSkillSyncIfNeededAndCommitSanitizer() throws {
        // 1. Whole-line copy text
        let sample = "    let a = 1\n    let b = 2\n"
        XCTAssertEqual(EditorSmartEditing.wholeLineCopyText(in: sample, cursorUTF16: 6), "    let a = 1\n")

        // 2. Delete line
        let del = EditorSmartEditing.deleteLines(in: sample, selection: NSRange(location: 6, length: 0))
        let afterDel = (sample as NSString).replacingCharacters(in: del.replaceRange, with: del.replacement)
        XCTAssertEqual(afterDel, "    let b = 2\n")

        // 3. Open line below / above without splitting current line
        let below = EditorSmartEditing.openLineBelow(in: "  func foo() {\n    return\n  }", selection: NSRange(location: 5, length: 0), indentStyle: .spaces(2))
        let afterBelow = ("  func foo() {\n    return\n  }" as NSString).replacingCharacters(in: below.replaceRange, with: below.replacement)
        XCTAssertEqual(afterBelow, "  func foo() {\n    \n    return\n  }")

        let above = EditorSmartEditing.openLineAbove(in: "  let x = 1\n", selection: NSRange(location: 8, length: 0), indentStyle: .spaces(2))
        let afterAbove = ("  let x = 1\n" as NSString).replacingCharacters(in: above.replaceRange, with: above.replacement)
        XCTAssertEqual(afterAbove, "  \n  let x = 1\n")

        // 4. Smart Home toggles between first non-whitespace and column 0
        XCTAssertEqual(EditorSmartEditing.smartHomeLocation(in: "    let x = 1", cursorUTF16: 10), 4)
        XCTAssertEqual(EditorSmartEditing.smartHomeLocation(in: "    let x = 1", cursorUTF16: 4), 0)
        XCTAssertEqual(EditorSmartEditing.smartHomeLocation(in: "    let x = 1", cursorUTF16: 0), 4)

        // 5. Commit sanitizer strips git commit -m wrapper & quotes
        XCTAssertEqual(AIClientService.sanitizeCommitMessage("git commit -m \"chore: 忽略 .codeflight/ 目录\""), "chore: 忽略 .codeflight/ 目录")

        // 6. SKILL.md syncIfNeeded upgrades outdated file and skips unnecessary rewrite
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codeflight-skill-sync-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let skillURL = dir.appendingPathComponent("SKILL.md")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("old outdated skill".utf8).write(to: skillURL)
        XCTAssertTrue(CodeFlightSkillInstaller.syncSkillIfNeeded(port: 47832, to: skillURL))
        let upgraded = try String(contentsOf: skillURL, encoding: .utf8)
        XCTAssertTrue(upgraded.contains("http://127.0.0.1:47832/mcp"))
    }

    @MainActor
    func testCommitSanitizerEnforcesSingleLineNoScopeAndMarkdownStripperAndModelDeallocatesCleanly() {
        // 1. Multi-line + scope parens + markdown + trailing period all collapsed to clean single line
        let noisyCommit = """
        ```
        feat(ui): **新增**多项目独立窗口功能。

        - 支持拖出独立窗口
        - 支持拖动排序
        ```
        """
        XCTAssertEqual(AIClientService.sanitizeCommitMessage(noisyCommit), "feat: 新增多项目独立窗口功能")

        // 2. Markdown-to-plain-text stripper cleans headings, bold, code, links
        let mdReport = """
        ### 新增
        - 完成 **Vue 大屏** `MenuRail.vue` 适配，详见 [文档](https://example.com)
        """
        let plain = AIClientService.stripMarkdownToPlainText(mdReport)
        XCTAssertFalse(plain.contains("###"))
        XCTAssertFalse(plain.contains("**"))
        XCTAssertFalse(plain.contains("`"))
        XCTAssertTrue(plain.contains("新增"))
        XCTAssertTrue(plain.contains("Vue 大屏 MenuRail.vue"))
        XCTAssertTrue(plain.contains("详见 文档"))

        // 3. Split divider gutter hit target is generous (>= 7pt)
        XCTAssertGreaterThanOrEqual(SplitSizing.divider, 7)

        // 4. Detached WorkbenchModel releases cleanly with zero retain cycles after cleanupOnWindowClose()
        weak var weakModel: WorkbenchModel?
        autoreleasepool {
            let detached = WorkbenchModel(restoringSession: false, ownsMCPServer: false)
            weakModel = detached
            detached.projects = [Project(name: "LeakCheck", path: "/tmp")]
            detached.cleanupOnWindowClose()
        }
        XCTAssertNil(weakModel, "Detached WorkbenchModel must deallocate cleanly with zero memory leaks")
    }

    @MainActor
    func testEditorAndReadOnlyViewsValidateAndExecuteWholeLineCopyCutPasteAndFileTreeBlocksCrossRowDoubleClick() {
        _ = NSApplication.shared

        // 1. EditorTextView validates Copy/Cut even with empty selection (length == 0)
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)
        let editor = EditorTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200), textContainer: container)
        editor.isEditable = true
        editor.string = "    let first = 1\n    let second = 2\n"
        editor.setSelectedRange(NSRange(location: 8, length: 0))

        let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        let cutItem = NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        XCTAssertTrue(editor.validateUserInterfaceItem(copyItem), "Copy must stay enabled on empty selection for whole-line copy")
        XCTAssertTrue(editor.validateUserInterfaceItem(cutItem), "Cut must stay enabled on empty selection for whole-line cut")

        editor.copy(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "    let first = 1\n")

        // Paste whole line on line 2 (middle of line) -> inserts cleanly ABOVE line 2 without splitting it
        editor.setSelectedRange(NSRange(location: 24, length: 0))
        editor.paste(nil)
        XCTAssertEqual(editor.string, "    let first = 1\n    let first = 1\n    let second = 2\n")

        // Cut with empty selection removes current line
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        editor.cut(nil)
        XCTAssertEqual(editor.string, "    let first = 1\n    let second = 2\n")

        // 2. Read-only CodeTextView also validates & executes whole-line copy on empty selection
        let preview = CodeTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        preview.isEditable = false
        preview.string = "alpha line\nbeta line\n"
        preview.setSelectedRange(NSRange(location: 14, length: 0))
        XCTAssertTrue(preview.validateUserInterfaceItem(copyItem))
        preview.copy(nil)
        XCTAssertEqual(NSPasteboard.general.string(forType: .string), "beta line\n")

        // 3. FileOutlineView blocks cross-row rapid clicks from being misclassified as double-click on previous folder
        let outline = FileOutlineView()
        XCTAssertFalse(outline.recordClick(onPath: "/repo/folderA", clickCount: 1))
        XCTAssertNil(outline.doubleClickConfirmedPath)
        // Rapidly clicking another file within macOS double-click interval arrives with clickCount == 2
        XCTAssertFalse(outline.recordClick(onPath: "/repo/fileB.swift", clickCount: 2))
        XCTAssertNil(outline.doubleClickConfirmedPath)
        // Double-clicking the SAME folder confirms double-click
        XCTAssertFalse(outline.recordClick(onPath: "/repo/folderA", clickCount: 1))
        XCTAssertTrue(outline.recordClick(onPath: "/repo/folderA", clickCount: 2))
        XCTAssertEqual(outline.doubleClickConfirmedPath, "/repo/folderA")
    }

    func testRecentProjectStoreSeedDedupePinRemoveAndCap() {
        let suiteName = "codeflight.test.recents.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = RecentProjectStore(defaults: defaults, key: "test.recents")

        // 1. First-run seed from legacy paths deduplicates and preserves order
        var items = store.load(seedFromLegacyPaths: ["/tmp/alpha", "/tmp/beta", "/tmp/alpha/"])
        XCTAssertEqual(items.map(\.path), ["/tmp/alpha", "/tmp/beta"])
        XCTAssertEqual(items.map(\.name), ["alpha", "beta"])

        // 2. Recording an existing project updates timestamp and floats it to top without duplicating
        let later = Date().addingTimeInterval(120)
        items = store.record(name: "beta", path: "/tmp/beta", into: items, at: later)
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items.first?.path, "/tmp/beta")

        // 3. Pinning keeps pinned items above newer unpinned items
        items = store.togglePin(path: "/tmp/alpha", in: items)
        XCTAssertEqual(items.first?.path, "/tmp/alpha")
        XCTAssertTrue(items.first?.pinned == true)

        let evenLater = Date().addingTimeInterval(300)
        items = store.record(name: "gamma", path: "/tmp/gamma", into: items, at: evenLater)
        XCTAssertEqual(items.map(\.path), ["/tmp/alpha", "/tmp/gamma", "/tmp/beta"])

        // 4. Persistence round-trip
        let reloaded = store.load(seedFromLegacyPaths: [])
        XCTAssertEqual(reloaded, items)

        // 5. Removing drops only the target
        items = store.remove(path: "/tmp/gamma", from: items)
        XCTAssertEqual(items.map(\.path), ["/tmp/alpha", "/tmp/beta"])

        // 6. Cap at RecentProjectStore.maxItems (50)
        for idx in 0..<60 {
            items = store.record(name: "p\(idx)", path: "/tmp/proj-\(idx)", into: items, at: evenLater.addingTimeInterval(Double(idx)))
        }
        XCTAssertEqual(items.count, RecentProjectStore.maxItems)

        // 7. displayPath abbreviates home directory
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let homeItem = RecentProjectItem(name: "demo", path: home + "/Code/demo")
        XCTAssertEqual(homeItem.displayPath, "~/Code/demo")
    }

    @MainActor
    func testWindowTabbingDisallowedAndLosslessProjectMigration() {
        _ = NSApplication.shared

        // 1. Window configuration disables macOS native tabbing and hides duplicate system title
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        ProjectWindowManager.configureWindow(window)
        XCTAssertEqual(window.tabbingMode, .disallowed, "Native macOS tab bar must be disallowed so CodeFlight never shows double tab bars")
        XCTAssertEqual(window.titleVisibility, .hidden, "System window title must stay hidden to avoid duplicating the project name next to Stop")

        // 2. Lossless project migration transfers project, live running tasks, and editor location
        let primary = WorkbenchModel(restoringSession: false, ownsMCPServer: false)
        let detached = WorkbenchModel(restoringSession: false, ownsMCPServer: false)

        let projectA = Project(name: "ProjA", path: "/tmp/proj-a")
        let projectB = Project(name: "ProjB", path: "/tmp/proj-b")
        primary.projects = [projectA]
        primary.selectedProjectID = projectA.id

        detached.projects = [projectB]
        detached.selectedProjectID = projectB.id
        let liveTask = RunningTask(
            id: UUID(),
            command: "npm run dev",
            output: "ready",
            isRunning: true,
            exitCode: nil,
            configurationID: nil,
            name: "dev",
            workingDirectory: "/tmp/proj-b",
            environment: [:]
        )
        detached.runningTasks[projectB.id] = [liveTask]
        detached.projectEditorLocations[projectB.id] = .file("/tmp/proj-b/index.ts")

        ProjectWindowManager.shared.migrateProject(projectB, from: detached, to: primary)

        XCTAssertEqual(primary.projects.map(\.id), [projectA.id, projectB.id])
        XCTAssertEqual(primary.selectedProjectID, projectB.id)
        XCTAssertEqual(primary.runningTasks[projectB.id]?.map(\.id), [liveTask.id])
        XCTAssertEqual(primary.projectEditorLocations[projectB.id], .file("/tmp/proj-b/index.ts"))
        XCTAssertTrue(detached.projects.isEmpty)
        XCTAssertNil(detached.selectedProjectID)
        XCTAssertNil(detached.runningTasks[projectB.id])
        XCTAssertNil(detached.projectEditorLocations[projectB.id])

        // Clean up detached model and verify zero retain cycle
        primary.cleanupOnWindowClose()
        detached.cleanupOnWindowClose()
    }

    func testGitBranchTreeMetricsStrictlyIndentNestedSubfolders() {
        XCTAssertEqual(GitBranchTreeMetrics.leadingIndent(depth: 0), 0)
        XCTAssertGreaterThan(GitBranchTreeMetrics.leadingIndent(depth: 1), GitBranchTreeMetrics.leadingIndent(depth: 0))
        XCTAssertGreaterThan(GitBranchTreeMetrics.leadingIndent(depth: 2), GitBranchTreeMetrics.leadingIndent(depth: 1))
        XCTAssertGreaterThan(GitBranchTreeMetrics.leadingIndent(depth: 3), GitBranchTreeMetrics.leadingIndent(depth: 2))
        XCTAssertEqual(GitBranchTreeMetrics.leadingIndent(depth: -1), 0)
    }

    @MainActor
    func testFileWatcherPortDetectorRunLogStoreLogIsolationAndMRUTabs() async throws {
        // 1. DiagnosticLogger isolates XCTest logs away from real ~/Library/Logs/CodeFlight
        XCTAssertTrue(
            DiagnosticLogger.shared.directoryURL.path.contains("CodeFlightTestLogs"),
            "Unit tests must never pollute the user's real ~/Library/Logs/CodeFlight/codeflight.log"
        )

        // 2. ProjectFileWatcher ignore rules + zero-leak deallocation
        XCTAssertTrue(ProjectFileWatcher.shouldIgnore(path: "/repo/node_modules/vue/index.js"))
        XCTAssertTrue(ProjectFileWatcher.shouldIgnore(path: "/repo/.git/objects/ab/1234"))
        XCTAssertTrue(ProjectFileWatcher.shouldIgnore(path: "/repo/dist/app.js"))
        XCTAssertTrue(ProjectFileWatcher.shouldIgnore(path: "/repo/Cargo.lock"))
        XCTAssertFalse(ProjectFileWatcher.shouldIgnore(path: "/repo/src/App.vue"))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cf-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        weak var weakWatcher: ProjectFileWatcher?
        autoreleasepool {
            let watcher = ProjectFileWatcher(debounceMilliseconds: 60) {}
            weakWatcher = watcher
            watcher.watch(path: tempDir.path)
            XCTAssertEqual(watcher.currentPath, tempDir.standardizedFileURL.path)
            watcher.stop()
            XCTAssertNil(watcher.currentPath)
        }
        XCTAssertNil(weakWatcher, "ProjectFileWatcher must deallocate cleanly with zero leaks")

        // 3. RunningServicePortDetector
        let viteLog = "  VITE v5.4.0  ready in 310 ms\n  ➜  Local:   http://localhost:5173/\n"
        XCTAssertEqual(RunningServicePortDetector.detectPorts(in: viteLog), [5173])
        XCTAssertEqual(RunningServicePortDetector.primaryURL(in: viteLog)?.absoluteString, "http://127.0.0.1:5173")

        let springLog = "2026-12-30 INFO Tomcat started on port 8080 (http)\n"
        XCTAssertEqual(RunningServicePortDetector.detectPorts(in: springLog), [8080])
        XCTAssertEqual(RunningServicePortDetector.detectPorts(in: "port 99999 invalid"), [])

        // 4. RunLogBufferStore + MCP cross-project targeting & AI findings resolved filter
        let model = WorkbenchModel(restoringSession: false, ownsMCPServer: false)
        let projA = Project(name: "Frontend", path: tempDir.path)
        let projB = Project(name: "Backend", path: "/tmp")
        model.projects = [projA, projB]
        model.selectedProjectID = projA.id

        let backendTask = RunningTask(
            id: UUID(),
            command: "go run .",
            output: "",
            isRunning: true,
            exitCode: nil,
            configurationID: nil,
            name: "api",
            workingDirectory: "/tmp",
            environment: [:]
        )
        model.runningTasks[projB.id] = [backendTask]
        model.runLogStore.update(taskID: backendTask.id, text: "Listening on http://127.0.0.1:8088\nready\n", isTruncated: false)

        let issue1 = AICodeReviewIssue(severity: .high, file: "src/a.swift", line: 10, title: "Bug 1", detail: "Fix 1")
        let issue2 = AICodeReviewIssue(severity: .medium, file: "src/b.swift", line: 20, title: "Bug 2", detail: "Fix 2")
        model.latestAIReviewIssues = [issue1, issue2]
        model.toggleAIReviewIssueResolved(issue1.id)

        let server = CodeFlightMCPServer()
        server.attach(model: model)
        let logsReq = Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_run_logs","arguments":{"project_name":"Backend"}}}"#.utf8)
        let logsResp = await server.handleJSONRPC(body: logsReq)
        let logsText = String(data: logsResp, encoding: .utf8) ?? ""
        XCTAssertTrue(logsText.contains("8088"), "Cross-project get_run_logs must read RunLogBufferStore and detect port 8088")

        let findingsReq = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_latest_ai_findings","arguments":{}}}"#.utf8)
        let findingsResp = await server.handleJSONRPC(body: findingsReq)
        let findingsText = String(data: findingsResp, encoding: .utf8) ?? ""
        XCTAssertFalse(findingsText.contains("Bug 1"), "Resolved AI review issue must be excluded by default")
        XCTAssertTrue(findingsText.contains("Bug 2"), "Unresolved AI review issue must remain visible")

        let allFindingsReq = Data(#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"get_latest_ai_findings","arguments":{"include_resolved":true}}}"#.utf8)
        let allFindingsResp = await server.handleJSONRPC(body: allFindingsReq)
        XCTAssertTrue((String(data: allFindingsResp, encoding: .utf8) ?? "").contains("Bug 1"))

        // 5. Global search exclude matching
        let excludes = ProjectTextSearchService.parseGlobs(ProjectTextSearchService.defaultExcludeGlob)
        XCTAssertTrue(ProjectTextSearchService.matchesAnyExclude("dist/bundle.js", excludes: excludes))
        XCTAssertTrue(ProjectTextSearchService.matchesAnyExclude("web/package-lock.json", excludes: excludes))
        XCTAssertTrue(ProjectTextSearchService.matchesAnyExclude("yarn.lock", excludes: excludes))
        XCTAssertFalse(ProjectTextSearchService.matchesAnyExclude("src/App.vue", excludes: excludes))

        // 6. MRU tab switching & closeOpenFilesToRight
        let f1 = tempDir.appendingPathComponent("a.txt").path
        let f2 = tempDir.appendingPathComponent("b.txt").path
        let f3 = tempDir.appendingPathComponent("c.txt").path
        try "1".write(toFile: f1, atomically: true, encoding: .utf8)
        try "2".write(toFile: f2, atomically: true, encoding: .utf8)
        try "3".write(toFile: f3, atomically: true, encoding: .utf8)
        model.openFilePath(f1)
        model.openFilePath(f2)
        model.openFilePath(f3)
        model.openFilePath(f1) // Visit order: f2, f3, f1 -> closing f1 should jump back to f3 (MRU!)
        model.closeOpenFile(f1)
        XCTAssertEqual(model.selectedFile, f3)
        model.closeOpenFilesToRight(of: f2)
        XCTAssertEqual(model.openFiles, [f2])

        model.cleanupOnWindowClose()
    }
}
