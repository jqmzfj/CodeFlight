import Foundation
import CryptoKit
import IOKit

enum AIProviderKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case openAICompatible = "openai_compatible"
    case anthropic = "anthropic"
    case gemini = "gemini"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAICompatible: return "OpenAI 兼容 (DeepSeek / Qwen / Ollama / 网关)"
        case .anthropic: return "Anthropic Claude"
        case .gemini: return "Google Gemini"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAICompatible: return "https://api.deepseek.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        }
    }

    var defaultModel: String {
        switch self {
        case .openAICompatible: return "deepseek-chat"
        case .anthropic: return "claude-sonnet-4-20250514"
        case .gemini: return "gemini-2.5-flash"
        }
    }
}

enum AIModelTier: String, CaseIterable, Identifiable, Sendable {
    case fast
    case primary
    case reasoning

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .fast: return Copy.t("轻量模型", "Fast", language: language)
        case .primary: return Copy.t("主力模型", "Primary", language: language)
        case .reasoning: return Copy.t("强推理模型", "Reasoning", language: language)
        }
    }
}

struct AIModelSlot: Codable, Equatable, Sendable {
    var reusePrimaryEndpoint: Bool = true
    var provider: AIProviderKind = .openAICompatible
    var baseURL: String = ""
    var apiKey: String = ""
    var model: String = ""
    var useProxy: Bool = false

    init(
        reusePrimaryEndpoint: Bool = true,
        provider: AIProviderKind = .openAICompatible,
        baseURL: String = "",
        apiKey: String = "",
        model: String = "",
        useProxy: Bool = false
    ) {
        self.reusePrimaryEndpoint = reusePrimaryEndpoint
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.useProxy = useProxy
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reusePrimaryEndpoint = try c.decodeIfPresent(Bool.self, forKey: .reusePrimaryEndpoint) ?? true
        provider = try c.decodeIfPresent(AIProviderKind.self, forKey: .provider) ?? .openAICompatible
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? ""
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        useProxy = try c.decodeIfPresent(Bool.self, forKey: .useProxy) ?? false
    }
}

struct AIProxyConfig: Equatable, Hashable, Sendable {
    enum Scheme: String, Equatable, Hashable, Sendable {
        case http
        case socks5
    }
    let scheme: Scheme
    let host: String
    let port: Int
    let username: String?
    let password: String?

    var canonicalString: String {
        let auth: String
        if let u = username, !u.isEmpty {
            auth = password.map { "\(u):\($0)@" } ?? "\(u)@"
        } else {
            auth = ""
        }
        return "\(scheme.rawValue)://\(auth)\(host):\(port)"
    }
}

enum AIProxyParser {
    /// Parses `http://127.0.0.1:7890`, `socks5://127.0.0.1:7891`, `127.0.0.1:7890`, or bare port `7890`.
    static func parse(_ raw: String) -> AIProxyConfig? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // Bare port shorthand, e.g. "7890" -> "http://127.0.0.1:7890"
        if let barePort = Int(trimmed), (1...65535).contains(barePort) {
            return AIProxyConfig(scheme: .http, host: "127.0.0.1", port: barePort, username: nil, password: nil)
        }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let components = URLComponents(string: normalized),
              let host = components.host, !host.isEmpty,
              let port = components.port, (1...65535).contains(port) else {
            return nil
        }
        let rawScheme = (components.scheme ?? "http").lowercased()
        let scheme: AIProxyConfig.Scheme
        switch rawScheme {
        case "http", "https":
            scheme = .http
        case "socks5", "socks5h", "socks":
            scheme = .socks5
        default:
            return nil
        }
        return AIProxyConfig(
            scheme: scheme,
            host: host,
            port: port,
            username: components.user,
            password: components.password
        )
    }

    static func isLoopbackURL(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL), let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }
}

enum AIConflictMergePolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case conservative = "conservative"
    case smartAssist = "smart_assist"

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .conservative:
            return Copy.t("保守确认（每次手动点击采纳）", "Conservative (always confirm manually)", language: language)
        case .smartAssist:
            return Copy.t("智能辅助（高把握自动，业务冲突强制人工拍板）", "Smart Assist (auto on mechanical, ask on business conflicts)", language: language)
        }
    }
}

struct ResolvedAIModelEndpoint: Equatable, Sendable {
    let provider: AIProviderKind
    let baseURL: String
    let apiKey: String
    let model: String
    let proxy: AIProxyConfig?

    init(
        provider: AIProviderKind,
        baseURL: String,
        apiKey: String,
        model: String,
        proxy: AIProxyConfig? = nil
    ) {
        self.provider = provider
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.model = model
        self.proxy = proxy
    }

    var isConfigured: Bool {
        let u = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, !m.isEmpty else { return false }
        if AIProxyParser.isLoopbackURL(u) { return true }
        return !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum AICommitStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case chineseConcise = "chinese_concise"
    case conventional = "conventional"
    case custom = "custom"

    var id: String { rawValue }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .chineseConcise: return Copy.t("中文规范 (feat: 摘要)", "Standard (feat: summary)", language: language)
        case .conventional: return "English Conventional (feat: summary)"
        case .custom: return Copy.t("自定义模板", "Custom Prompt", language: language)
        }
    }
}

struct AIConfiguration: Codable, Equatable, Sendable {
    // Primary (required) model
    var provider: AIProviderKind = .openAICompatible
    var baseURL: String = AIProviderKind.openAICompatible.defaultBaseURL
    var apiKey: String = ""
    var primaryModel: String = AIProviderKind.openAICompatible.defaultModel
    var primaryUseProxy: Bool = false

    // Shared optional local proxy (each model tier opts in independently via checkbox)
    var proxyURL: String = ""

    // Optional Fast (Lite) & Reasoning (Pro) tiers — fall back to Primary when empty
    var fastSlot: AIModelSlot = AIModelSlot(reusePrimaryEndpoint: true)
    var reasoningSlot: AIModelSlot = AIModelSlot(reusePrimaryEndpoint: true)

    var commitStyle: AICommitStyle = .chineseConcise
    var customCommitPrompt: String = ""
    var conflictMergePolicy: AIConflictMergePolicy = .conservative

    // Mode 2: Local MCP bridge (default OFF until user explicitly enables it)
    var mcpEnabled: Bool = false
    var mcpPort: Int = 47832
    var mcpAuthToken: String = Self.generateToken()
    var mcpAllowLocalGit: Bool = true
    var mcpConfirmLocalGitWrites: Bool = true
    var mcpAllowTerminalRead: Bool = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(AIProviderKind.self, forKey: .provider) ?? .openAICompatible
        baseURL = try c.decodeIfPresent(String.self, forKey: .baseURL) ?? AIProviderKind.openAICompatible.defaultBaseURL
        apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        primaryModel = try c.decodeIfPresent(String.self, forKey: .primaryModel) ?? AIProviderKind.openAICompatible.defaultModel
        primaryUseProxy = try c.decodeIfPresent(Bool.self, forKey: .primaryUseProxy) ?? false
        proxyURL = try c.decodeIfPresent(String.self, forKey: .proxyURL) ?? ""
        fastSlot = try c.decodeIfPresent(AIModelSlot.self, forKey: .fastSlot) ?? AIModelSlot(reusePrimaryEndpoint: true)
        reasoningSlot = try c.decodeIfPresent(AIModelSlot.self, forKey: .reasoningSlot) ?? AIModelSlot(reusePrimaryEndpoint: true)
        commitStyle = try c.decodeIfPresent(AICommitStyle.self, forKey: .commitStyle) ?? .chineseConcise
        customCommitPrompt = try c.decodeIfPresent(String.self, forKey: .customCommitPrompt) ?? ""
        conflictMergePolicy = try c.decodeIfPresent(AIConflictMergePolicy.self, forKey: .conflictMergePolicy) ?? .conservative
        mcpEnabled = try c.decodeIfPresent(Bool.self, forKey: .mcpEnabled) ?? false
        mcpPort = try c.decodeIfPresent(Int.self, forKey: .mcpPort) ?? 47832
        mcpAuthToken = try c.decodeIfPresent(String.self, forKey: .mcpAuthToken) ?? Self.generateToken()
        mcpAllowLocalGit = try c.decodeIfPresent(Bool.self, forKey: .mcpAllowLocalGit) ?? true
        mcpConfirmLocalGitWrites = try c.decodeIfPresent(Bool.self, forKey: .mcpConfirmLocalGitWrites) ?? true
        mcpAllowTerminalRead = try c.decodeIfPresent(Bool.self, forKey: .mcpAllowTerminalRead) ?? false
    }

    func resolvedEndpoint(for tier: AIModelTier) -> ResolvedAIModelEndpoint {
        let parsedProxy = AIProxyParser.parse(proxyURL)
        func effectiveProxy(useProxy: Bool, targetURL: String) -> AIProxyConfig? {
            guard useProxy, let parsedProxy, !AIProxyParser.isLoopbackURL(targetURL) else { return nil }
            return parsedProxy
        }

        let primaryBase = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let primary = ResolvedAIModelEndpoint(
            provider: provider,
            baseURL: primaryBase,
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: primaryModel.trimmingCharacters(in: .whitespacesAndNewlines),
            proxy: effectiveProxy(useProxy: primaryUseProxy, targetURL: primaryBase)
        )
        let slot: AIModelSlot
        switch tier {
        case .primary:
            return primary
        case .fast:
            slot = fastSlot
        case .reasoning:
            slot = reasoningSlot
        }
        let slotModel = slot.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !slotModel.isEmpty else { return primary }
        if slot.reusePrimaryEndpoint {
            return ResolvedAIModelEndpoint(
                provider: primary.provider,
                baseURL: primary.baseURL,
                apiKey: primary.apiKey,
                model: slotModel,
                proxy: effectiveProxy(useProxy: slot.useProxy || primaryUseProxy, targetURL: primary.baseURL)
            )
        }
        let slotBase = slot.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = ResolvedAIModelEndpoint(
            provider: slot.provider,
            baseURL: slotBase,
            apiKey: slot.apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            model: slotModel,
            proxy: effectiveProxy(useProxy: slot.useProxy, targetURL: slotBase)
        )
        return candidate.isConfigured ? candidate : primary
    }

    var isConfigured: Bool {
        resolvedEndpoint(for: .primary).isConfigured
    }

    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Local AES-GCM secret obfuscation using macOS native CryptoKit so API keys are
/// NEVER stored as plaintext `sk-`/`AIza` strings on disk (preventing secret scanners
/// from flagging them) while avoiding macOS Keychain password prompts on ad-hoc updates.
enum LocalSecretCipher {
    private static let prefix = "enc:v1:"

    private static var symmetricKey: SymmetricKey {
        let seed = "CodeFlight.LocalSecret.v1::" + machineIdentifier()
        let hash = SHA256.hash(data: Data(seed.utf8))
        return SymmetricKey(data: hash)
    }

    private static func machineIdentifier() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            if let uuidProp = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !uuidProp.isEmpty {
                return uuidProp
            }
        }
        return ProcessInfo.processInfo.hostName + "::" + NSUserName()
    }

    static func encrypt(_ plaintext: String) -> String {
        let trimmed = plaintext.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix(prefix) { return trimmed }
        guard let sealed = try? AES.GCM.seal(Data(trimmed.utf8), using: symmetricKey),
              let combined = sealed.combined else {
            return trimmed
        }
        return prefix + combined.base64EncodedString()
    }

    static func decrypt(_ stored: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard trimmed.hasPrefix(prefix) else { return trimmed }
        let b64 = String(trimmed.dropFirst(prefix.count))
        guard let combined = Data(base64Encoded: b64),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let data = try? AES.GCM.open(box, using: symmetricKey),
              let plaintext = String(data: data, encoding: .utf8) else {
            return ""
        }
        return plaintext
    }
}

/// Persists AI & MCP settings inside `~/Library/Application Support/CodeFlight/ai-config.json`
/// with `0600` permissions and AES-GCM encrypted API keys.
final class AIConfigurationStore: @unchecked Sendable {
    static let shared = AIConfigurationStore()

    let fileURL: URL

    init(fileURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/CodeFlight/ai-config.json")) {
        self.fileURL = fileURL
    }

    func load() -> AIConfiguration {
        guard let data = try? Data(contentsOf: fileURL),
              var decoded = try? JSONDecoder().decode(AIConfiguration.self, from: data) else {
            return AIConfiguration()
        }
        decoded.apiKey = LocalSecretCipher.decrypt(decoded.apiKey)
        decoded.fastSlot.apiKey = LocalSecretCipher.decrypt(decoded.fastSlot.apiKey)
        decoded.reasoningSlot.apiKey = LocalSecretCipher.decrypt(decoded.reasoningSlot.apiKey)
        decoded.proxyURL = LocalSecretCipher.decrypt(decoded.proxyURL)
        decoded.mcpAuthToken = LocalSecretCipher.decrypt(decoded.mcpAuthToken)
        if decoded.mcpAuthToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            decoded.mcpAuthToken = AIConfiguration.generateToken()
        }
        if decoded.mcpPort < 1024 || decoded.mcpPort > 65535 {
            decoded.mcpPort = 47832
        }
        return decoded
    }

    @discardableResult
    func save(_ config: AIConfiguration) -> Bool {
        var persisted = config
        persisted.apiKey = LocalSecretCipher.encrypt(config.apiKey)
        persisted.fastSlot.apiKey = LocalSecretCipher.encrypt(config.fastSlot.apiKey)
        persisted.reasoningSlot.apiKey = LocalSecretCipher.encrypt(config.reasoningSlot.apiKey)
        persisted.proxyURL = LocalSecretCipher.encrypt(config.proxyURL)
        persisted.mcpAuthToken = LocalSecretCipher.encrypt(config.mcpAuthToken)

        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(persisted)
            try data.write(to: fileURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            return true
        } catch {
            DiagnosticLogger.shared.logError(category: "ai.config", message: "Failed to save AI config: \(error.localizedDescription)")
            return false
        }
    }
}

/// Auto-installs and syncs `~/.agents/skills/codeflight/SKILL.md` (with zero secrets!)
/// and generates copy-paste auto-connect prompts for Codex, Claude Code, and Antigravity.
enum CodeFlightSkillInstaller {
    static var defaultSkillURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agents/skills/codeflight/SKILL.md")
    }

    static func renderSkillMarkdown(port: Int) -> String {
        """
        ---
        name: codeflight
        description: Connect to the running CodeFlight native macOS IDE via its local MCP server to inspect already-running dev server logs (Vite/Node/Go/Java/PHP), restart run configurations, fetch AI code-review findings (`get_latest_ai_findings`), navigate files/diffs at exact lines, and trigger user-confirmed Git push dialogs. Use whenever CodeFlight is open on the user's Mac so you don't spawn duplicate port-conflicting dev servers or ask the user to manually copy logs.
        ---

        # CodeFlight Local MCP Skill

        CodeFlight exposes a local JSON-RPC 2.0 MCP HTTP endpoint on `http://127.0.0.1:\(port)/mcp` (when the user enables MCP in `CodeFlight → 设置 → 外部 AI 工具`).

        ## Health Check & Troubleshooting
        - Check `GET http://127.0.0.1:\(port)/health` (no auth required).
        - If unreachable, ask the user to open **CodeFlight → 设置 (⌘,) → 外部 AI 工具 (MCP)** and enable the MCP switch, then copy the Bearer Token configuration.

        ## Recommended Workflows
        1. **Inspect Live Dev Server & Terminal Logs (avoid spawning duplicate servers)**:
           - All project-scoped tools accept optional `project_name` or `project_path` and work across detached windows too.
           - Call `list_running_tasks` (includes auto-detected `detectedPorts` / `primaryURL`) → `get_run_logs(tailLines: 120, filter?)`.
           - If the user ran commands manually in CodeFlight's interactive terminal, call `get_terminal_sessions` → `get_terminal_output(tailLines: 100)`.
           - After editing backend/config files, call `restart_running_task` and re-read `get_run_logs` to verify startup.
        2. **Fix Issues Scanned by CodeFlight's Built-In AI**:
           - Call `get_latest_ai_findings` (returns unresolved issues by default; pass `include_resolved: true` if needed) to pull the structured list of `file:line`, severity, and details.
           - Apply fixes in the workspace, restart the server if needed, and call `open_diff(path)` or `open_file(path, line)` so the user can visually review the change.
        3. **User-Confirmed Git Push**:
           - Never attempt silent `git push` or force-push through CodeFlight MCP.
           - Call `open_push_dialog` to bring CodeFlight to the foreground with the outgoing commits review sheet so the user clicks Push themselves.

        ## Safety & Confirmation Rules
        - Sensitive or state-changing operations invoked through CodeFlight MCP (such as `open_push_dialog` and local Git write tools when confirmation is enabled) pop up a native confirmation dialog in CodeFlight waiting for the user to click **Allow** or **Deny**.
        - If the user clicks **Deny** (or the prompt times out), respect the decision immediately and do NOT repeatedly retry the same tool call.
        - Destructive operations (silent push, force push, `git reset --hard`, discarding uncommitted changes, deleting remote branches/tags, or reading API keys) are permanently blocked.
        """
    }

    @discardableResult
    static func installSkill(port: Int, to targetURL: URL = defaultSkillURL) -> Bool {
        let fm = FileManager.default
        let dir = targetURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let content = renderSkillMarkdown(port: port)
            try Data(content.utf8).write(to: targetURL, options: .atomic)
            return true
        } catch {
            DiagnosticLogger.shared.logError(category: "mcp.skill", message: "Failed to write SKILL.md: \(error.localizedDescription)")
            return false
        }
    }

    /// Writes `SKILL.md` only when missing or outdated compared to the current version template,
    /// combining auto-upgrade with self-healing while avoiding redundant disk writes.
    @discardableResult
    static func syncSkillIfNeeded(port: Int, to targetURL: URL = defaultSkillURL) -> Bool {
        let expected = renderSkillMarkdown(port: port)
        if let existing = try? String(contentsOf: targetURL, encoding: .utf8), existing == expected {
            return true
        }
        return installSkill(port: port, to: targetURL)
    }

    static func autoConnectPrompt(port: Int, token: String, language: AppLanguage) -> String {
        let codex = CodeFlightMCPServer.codexConfigSnippet(port: port, token: token)
        let claude = CodeFlightMCPServer.claudeConfigSnippet(port: port, token: token)
        if language == .chinese {
            return """
            请帮我把本机正在运行的 CodeFlight 本地 MCP 服务接入你的 MCP 配置中，并在配置完成后调用 `list_projects` 工具验证连通性。

            - MCP 地址：`http://127.0.0.1:\(port)/mcp`
            - 鉴权方式：`Authorization: Bearer \(token)`
            - 健康检查：`GET http://127.0.0.1:\(port)/health`

            如果你是 **Codex CLI**（`~/.codex/config.toml`），请加入：
            ```toml
            \(codex)
            ```

            如果你是 **Claude Code / Antigravity / Cursor**（JSON `mcpServers`），请加入：
            ```json
            \(claude)
            ```

            协作约定：
            1. 排查运行报错时优先调用 `list_running_tasks` 和 `get_run_logs`，需要重启服务时调 `restart_running_task`。
            2. 我让你修复 CodeFlight 扫出的问题时，调用 `get_latest_ai_findings` 获取精确的 `文件:行号` 列表。
            3. 需要推送或执行敏感 Git 操作时，通过 CodeFlight MCP 调用会弹出确认窗口等待我点击同意，如我拒绝请不要重复重试。
            """
        }
        return """
        Please add my local running CodeFlight MCP server to your MCP configuration and call `list_projects` to verify connectivity.

        - MCP Endpoint: `http://127.0.0.1:\(port)/mcp`
        - Auth Header: `Authorization: Bearer \(token)`
        - Health Check: `GET http://127.0.0.1:\(port)/health`

        For **Codex CLI** (`~/.codex/config.toml`):
        ```toml
        \(codex)
        ```

        For **Claude Code / Antigravity / Cursor** (`mcpServers` JSON):
        ```json
        \(claude)
        ```

        Workflow notes:
        1. Prefer `list_running_tasks`, `get_run_logs`, and `restart_running_task` to inspect and verify running services.
        2. Call `get_latest_ai_findings` when asked to fix issues scanned by CodeFlight.
        3. Sensitive MCP actions (like `open_push_dialog`) show a confirmation dialog in CodeFlight; respect user refusal without retrying.
        """
    }
}
