import Foundation

struct AICodeReviewIssue: Identifiable, Equatable, Sendable {
    enum Severity: String, Sendable {
        case high, medium, low

        func badge(_ language: AppLanguage) -> String {
            switch self {
            case .high: return Copy.t("高危", "High", language: language)
            case .medium: return Copy.t("建议", "Medium", language: language)
            case .low: return Copy.t("提示", "Low", language: language)
            }
        }
    }
    let id = UUID()
    let severity: Severity
    let file: String
    let line: Int?
    let title: String
    let detail: String
}

struct AIConflictSuggestion: Equatable, Sendable {
    enum ConflictKind: String, Equatable, Sendable {
        case mechanical
        case business
    }
    let oursIntent: String
    let theirsIntent: String
    let conflictType: ConflictKind
    let needsHumanDecision: Bool
    let reason: String
    let mergedCode: String

    /// Safe to auto-apply in Smart Assist mode ONLY when high-confidence mechanical,
    /// non-empty, and guaranteed free of conflict markers.
    var canAutoApply: Bool {
        conflictType == .mechanical
            && !needsHumanDecision
            && !mergedCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !GitService.containsConflictMarkers(mergedCode)
    }
}

enum AISummaryKind: String, CaseIterable, Identifiable, Sendable {
    case changelog
    case prDescription
    case dailyReport

    var id: String { rawValue }
    func title(_ language: AppLanguage) -> String {
        switch self {
        case .changelog: return Copy.t("发版说明 (Changelog)", "Release Changelog", language: language)
        case .prDescription: return Copy.t("PR / 合并描述", "PR Description", language: language)
        case .dailyReport: return Copy.t("工作汇报 / 日报", "Work Summary", language: language)
        }
    }
}

enum AIClientError: LocalizedError {
    case notConfigured
    case invalidURL
    case httpError(Int, String)
    case emptyResponse
    case fileTooLarge(Int)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "请先在「设置 → AI」中配置主力模型接口地址与 API Key。"
        case .invalidURL:
            return "AI 接口地址格式无效，请检查 Base URL（需以 http:// 或 https:// 开头）。"
        case .httpError(let status, let body):
            return "AI 接口请求失败（HTTP \(status)）：\(body.prefix(300))"
        case .emptyResponse:
            return "AI 返回内容为空，请稍后重试。"
        case .fileTooLarge(let limit):
            return "当前文件超过安全全量改写上限（\(limit) 字符），为防止截断丢失代码已阻止直接覆写。请使用「复制给外部 AI」或 MCP 让 Codex 局部修改。"
        }
    }
}

/// Zero-dependency native Swift `URLSession` AI client supporting 3-tier routing
/// (Fast / Primary / Reasoning), OpenAI-compatible / Anthropic Claude / Gemini APIs,
/// lockfile diff filtering, and outbound secret redaction.
enum AIClientService {
    private static let ignoredDiffBasenames: Set<String> = [
        "pnpm-lock.yaml", "package-lock.json", "yarn.lock", "go.sum",
        "composer.lock", "Cargo.lock", "Podfile.lock", "Package.resolved"
    ]

    /// Strips lockfiles and minified bundles from unified Git diffs to save tokens
    /// and prevent real business logic changes from being truncated.
    static func filterNoisyDiff(_ diff: String) -> String {
        guard diff.contains("diff --git ") else { return diff }
        var kept: [String] = []
        var current: [String] = []
        var skipCurrent = false

        func flush() {
            if !skipCurrent && !current.isEmpty {
                kept.append(current.joined(separator: "\n"))
            }
            current.removeAll(keepingCapacity: true)
        }

        for rawLine in diff.components(separatedBy: "\n") {
            if rawLine.hasPrefix("diff --git ") {
                flush()
                let bPath: String
                if let range = rawLine.range(of: " b/", options: .backwards) {
                    bPath = String(rawLine[range.upperBound...])
                } else {
                    let parts = rawLine.split(separator: " ")
                    bPath = parts.count >= 4 ? String(parts[3].dropFirst(2)) : rawLine
                }
                let filename = URL(fileURLWithPath: bPath).lastPathComponent
                skipCurrent = ignoredDiffBasenames.contains(filename)
                    || filename.hasSuffix(".min.js")
                    || filename.hasSuffix(".min.css")
                    || filename.hasSuffix(".map")
            }
            if !skipCurrent {
                current.append(rawLine)
            }
        }
        flush()
        return kept.joined(separator: "\n")
    }

    /// Reuses URLSession connection pools per proxy configuration so we never leak
    /// sessions while supporting per-model HTTP / SOCKS5 proxy opt-in with zero dependencies.
    private final class SessionPool: @unchecked Sendable {
        private let lock = NSLock()
        private let directSession: URLSession
        private var cachedProxyKey: AIProxyConfig?
        private var cachedProxySession: URLSession?

        init() {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 75
            cfg.timeoutIntervalForResource = 150
            self.directSession = URLSession(configuration: cfg)
        }

        func session(for proxy: AIProxyConfig?) -> URLSession {
            guard let proxy else { return directSession }
            lock.lock()
            defer { lock.unlock() }
            if cachedProxyKey == proxy, let existing = cachedProxySession {
                return existing
            }
            cachedProxySession?.finishTasksAndInvalidate()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.timeoutIntervalForRequest = 75
            cfg.timeoutIntervalForResource = 150
            cfg.connectionProxyDictionary = AIClientService.proxyDictionary(for: proxy)
            let created = URLSession(configuration: cfg)
            cachedProxyKey = proxy
            cachedProxySession = created
            return created
        }
    }

    private static let sessionPool = SessionPool()

    static func proxyDictionary(for proxy: AIProxyConfig) -> [AnyHashable: Any] {
        var dict: [AnyHashable: Any] = [
            kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
            kCFNetworkProxiesExceptionsList as String: ["127.0.0.1", "localhost", "::1"]
        ]
        switch proxy.scheme {
        case .http:
            dict[kCFNetworkProxiesHTTPEnable as String] = 1
            dict[kCFNetworkProxiesHTTPProxy as String] = proxy.host
            dict[kCFNetworkProxiesHTTPPort as String] = proxy.port
            dict[kCFNetworkProxiesHTTPSEnable as String] = 1
            dict[kCFNetworkProxiesHTTPSProxy as String] = proxy.host
            dict[kCFNetworkProxiesHTTPSPort as String] = proxy.port
        case .socks5:
            dict[kCFNetworkProxiesSOCKSEnable as String] = 1
            dict[kCFNetworkProxiesSOCKSProxy as String] = proxy.host
            dict[kCFNetworkProxiesSOCKSPort as String] = proxy.port
        }
        return dict
    }

    static func complete(
        system: String,
        user: String,
        tier: AIModelTier,
        config: AIConfiguration
    ) async throws -> String {
        let endpoint = config.resolvedEndpoint(for: tier)
        guard endpoint.isConfigured else { throw AIClientError.notConfigured }
        let safeUser = GitDiagnosticRedactor.redact(user)
        let request = try buildRequest(system: system, user: safeUser, endpoint: endpoint)
        let session = sessionPool.session(for: endpoint.proxy)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AIClientError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            let body = GitDiagnosticRedactor.redact(String(data: data, encoding: .utf8) ?? "")
            throw AIClientError.httpError(http.statusCode, body)
        }
        guard let text = parseResponseText(data: data, provider: endpoint.provider),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIClientError.emptyResponse
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func buildRequest(system: String, user: String, endpoint: ResolvedAIModelEndpoint) throws -> URLRequest {
        let base = endpoint.baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let apiKey = endpoint.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = endpoint.model

        func validatedURL(_ string: String) throws -> URL {
            guard let url = URL(string: string),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = url.host, !host.isEmpty else {
                throw AIClientError.invalidURL
            }
            return url
        }

        switch endpoint.provider {
        case .openAICompatible:
            let urlStr = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
            let url = try validatedURL(urlStr)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
            var payload: [String: Any] = [
                "model": model,
                "messages": [
                    ["role": "system", "content": system],
                    ["role": "user", "content": user]
                ]
            ]
            // OpenAI o1/o3/o4 and reasoner models reject explicit temperature parameters.
            let lowerModel = model.lowercased()
            let isReasoningModel = lowerModel.hasPrefix("o1") || lowerModel.hasPrefix("o3") || lowerModel.hasPrefix("o4") || lowerModel.contains("reasoner")
            if !isReasoningModel {
                payload["temperature"] = 0.2
            }
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return req

        case .anthropic:
            let urlStr = base.hasSuffix("/messages") ? base : "\(base)/messages"
            let url = try validatedURL(urlStr)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            let payload: [String: Any] = [
                "model": model,
                "max_tokens": 4096,
                "temperature": 0.2,
                "system": system,
                "messages": [
                    ["role": "user", "content": user]
                ]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return req

        case .gemini:
            let encodedModel = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
            let urlStr = "\(base)/models/\(encodedModel):generateContent"
            let url = try validatedURL(urlStr)
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !apiKey.isEmpty {
                req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            }
            let payload: [String: Any] = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": [["role": "user", "parts": [["text": user]]]],
                "generationConfig": ["temperature": 0.2]
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            return req
        }
    }

    static func parseResponseText(data: Data, provider: AIProviderKind) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        switch provider {
        case .openAICompatible:
            guard let choices = json["choices"] as? [[String: Any]],
                  let first = choices.first,
                  let message = first["message"] as? [String: Any] else { return nil }
            if let content = message["content"] as? String {
                return content
            }
            if let parts = message["content"] as? [[String: Any]] {
                let texts = parts.compactMap { $0["text"] as? String }
                return texts.isEmpty ? nil : texts.joined(separator: "\n")
            }
            return nil
        case .anthropic:
            guard let content = json["content"] as? [[String: Any]] else { return nil }
            let parts = content.compactMap { $0["text"] as? String }
            return parts.isEmpty ? nil : parts.joined(separator: "\n")
        case .gemini:
            guard let candidates = json["candidates"] as? [[String: Any]],
                  let first = candidates.first,
                  let content = first["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { return nil }
            let texts = parts.compactMap { $0["text"] as? String }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
    }

    // MARK: - Domain Prompts & Parsers (Auto-routed across Fast / Primary / Reasoning)

    static func generateCommitMessage(diff: String, config: AIConfiguration, language: AppLanguage) async throws -> String {
        let filtered = filterNoisyDiff(diff)
        let clipped = String((filtered.isEmpty ? diff : filtered).prefix(18_000))
        let styleInstruction: String
        switch config.commitStyle {
        case .chineseConcise:
            styleInstruction = """
            严格遵循以下格式要求（必须极简、禁止长篇大论）：
            1. 必须且只能输出**单行**提交说明，格式为 `<type>: <简明中文摘要>`，**绝对禁止在 type 后加 `(scope)` 括号**。
            2. `<type>` 仅限以下之一：`feat`、`fix`、`refactor`、`perf`、`style`、`docs`、`test`、`build`、`chore`。
            3. 中文摘要控制在 **15~35 字以内**，一句话精准概括核心更新点，末尾不加句号。
            4. 示例：`chore: 忽略 .codeflight/ 目录`、`feat: 新增按模型独立代理配置`、`fix: 修复分栏拖动光标未生效问题`。
            5. 严禁换行、严禁输出多条 `- ` 列表、严禁包含 `git commit -m`、引号、Markdown 符号或任何多余解释。
            """
        case .conventional:
            styleInstruction = """
            Follow these rules strictly:
            1. Output ONLY ONE single line: `<type>: <concise imperative summary>` WITHOUT `(scope)` parentheses.
            2. `<type>` must be one of: feat, fix, refactor, perf, style, docs, test, build, chore.
            3. Keep the entire line <= 55 characters without a trailing period.
            4. NEVER output bullet points, multiple lines, `git commit -m`, quotes, or markdown fences.
            """
        case .custom:
            let custom = config.customCommitPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            styleInstruction = custom.isEmpty
                ? "仅输出单行纯文本 `<type>: <简明中文摘要>`（不加括号、不超过 35 字、无列表和 Markdown）。"
                : custom
        }
        let system = "你是一位严谨的资深软件工程师，负责根据 Git diff 生成极其简明规范的单行提交说明。\n\(styleInstruction)"
        let raw = try await complete(system: system, user: "以下是本次待提交的代码变更 Diff：\n\n\(clipped)", tier: .fast, config: config)
        return sanitizeCommitMessage(raw, enforceSingleLine: config.commitStyle != .custom)
    }

    private static let scopeParenRegex = try? NSRegularExpression(
        pattern: #"^(feat|fix|refactor|perf|style|docs|test|build|chore)\([^)]*\)\s*:\s*"#,
        options: [.caseInsensitive]
    )
    private static let headingHashRegex = try? NSRegularExpression(pattern: #"^\s{0,3}#{1,6}\s+"#)
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]+\)"#)

    static func sanitizeCommitMessage(_ raw: String, enforceSingleLine: Bool = true) -> String {
        var text = stripCodeFence(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("git commit -m ") {
            text = String(text.dropFirst("git commit -m ".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if (text.hasPrefix("\"") && text.hasSuffix("\"")) || (text.hasPrefix("'") && text.hasSuffix("'")) {
            text = String(text.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if enforceSingleLine {
            // Take only the first non-empty line so the model can never slip in multi-line Markdown lists.
            if let firstLine = text.components(separatedBy: .newlines)
                .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
                .first(where: { !$0.isEmpty }) {
                text = firstLine
            }
            // Strip accidental markdown heading/bullet prefixes and bold/code markers
            text = stripMarkdownToPlainText(text)
            // Normalize accidental `(scope)` parentheses right after known conventional types: `feat(ui): foo` -> `feat: foo`
            if let regex = scopeParenRegex {
                let nsRange = NSRange(location: 0, length: (text as NSString).length)
                text = regex.stringByReplacingMatches(in: text, options: [], range: nsRange, withTemplate: "$1: ")
            }
            // Strip trailing Chinese/English sentence periods
            while text.hasSuffix("。") || text.hasSuffix(".") {
                text.removeLast()
            }
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Strips raw Markdown syntax (`###`, `**`, `__`, inline backticks, code fences) into clean plain text
    /// for paste-ready reports, PR text, and single-line commit messages.
    static func stripMarkdownToPlainText(_ raw: String) -> String {
        var lines = stripCodeFence(raw).components(separatedBy: .newlines)
        lines = lines.compactMap { line -> String? in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { return nil }
            var cleaned = line
            if let regex = headingHashRegex {
                let range = NSRange(location: 0, length: (cleaned as NSString).length)
                cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
            }
            cleaned = cleaned.replacingOccurrences(of: "**", with: "")
            cleaned = cleaned.replacingOccurrences(of: "__", with: "")
            cleaned = cleaned.replacingOccurrences(of: "`", with: "")
            if let linkRegex = markdownLinkRegex {
                let range = NSRange(location: 0, length: (cleaned as NSString).length)
                cleaned = linkRegex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "$1")
            }
            return cleaned
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func reviewPreCommitDiff(diff: String, tier: AIModelTier = .primary, config: AIConfiguration, language: AppLanguage) async throws -> [AICodeReviewIssue] {
        let filtered = filterNoisyDiff(diff)
        let clipped = String((filtered.isEmpty ? diff : filtered).prefix(24_000))
        let langRule = language == .english ? "Write title and detail in concise English." : "title 和 detail 必须使用简明中文。"
        let system = """
        你是一位严谨的高级代码风险审查专家。请审查用户提供的 Git Diff，**只报告真正有风险的问题**：
        1. 明显 Bug、空指针/越界、竞态、资源/内存泄漏
        2. 安全风险（硬编码密钥、SQL/命令注入、越权、路径穿越）
        3. 遗留调试代码（console.log / dd / print / 测试硬编码地址）或误删重要业务逻辑
        降噪红线（严格遵守）：
        - 不要报告代码风格、命名偏好、缺少注释等琐碎建议。
        - 你只能看到局部 Diff，缺少其他文件上下文时不要凭空臆测报错，宁缺毋滥。
        输出格式（严格 JSON 数组，不要输出 JSON 之外的任何说明）：
        [{"severity":"high|medium|low","file":"Diff 中的精确相对路径","line":改动后新文件的行号或null,"title":"一句话问题标题（纯文本，严禁使用 **、`、### 等 Markdown 符号）","detail":"简明原因与修改建议（纯文本，严禁使用 **、### 等 Markdown 符号）"}]
        \(langRule)
        如果没有发现真正值得关注的风险，严格返回 []。
        """
        let raw = try await complete(system: system, user: clipped, tier: tier, config: config)
        return parseReviewIssues(raw)
    }

    static func parseReviewIssues(_ raw: String) -> [AICodeReviewIssue] {
        let cleaned = extractJSONArray(from: raw)
        guard let data = cleaned.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            let fallback = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if fallback.isEmpty || fallback == "[]" { return [] }
            return [AICodeReviewIssue(severity: .low, file: "", line: nil, title: "AI 审查意见", detail: fallback)]
        }
        return array.compactMap { item in
            guard let title = item["title"] as? String, !title.isEmpty else { return nil }
            let sevRaw = (item["severity"] as? String)?.lowercased() ?? "low"
            let severity = AICodeReviewIssue.Severity(rawValue: sevRaw) ?? .low
            let file = (item["file"] as? String) ?? ""
            let line = item["line"] as? Int
            let detail = (item["detail"] as? String) ?? ""
            return AICodeReviewIssue(severity: severity, file: file, line: line, title: title, detail: detail)
        }
    }

    static func suggestConflictMerge(
        file: String,
        base: String?,
        ours: String,
        theirs: String,
        config: AIConfiguration,
        language: AppLanguage = .chinese
    ) async throws -> AIConflictSuggestion {
        let langRule = language == .english ? "Write oursIntent, theirsIntent, and reason in concise plain English (<= 30 words each, no markdown)." : "oursIntent、theirsIntent、reason 必须使用简明中文纯文本（每项不超过 40 字，严禁使用 **、### 等 Markdown 符号）。"
        let system = """
        你是一位极其谨慎的资深 Git 冲突分析专家。请分析本地版本（Ours）、远程版本（Theirs）与共同祖先（Base，如有），并判断冲突性质：
        - 只有纯粹的机械/非业务冲突（如双方各自新增互不干扰的 import、独立函数、注释/格式调整，且合并结果 100% 确定无业务语义矛盾）才能标记 conflictType="mechanical" 且 needsHumanDecision=false。
        - 只要涉及业务逻辑分歧（如同一公式/条件/权限/配置值/文案被双方改成不同含义，或缺乏其他文件上下文无法确定取舍），必须标记 conflictType="business" 且 needsHumanDecision=true，且 mergedCode 必须为空字符串 ""，绝不允许擅自猜测。
        - 若为机械冲突给出 mergedCode，必须严格保留原有缩进与换行风格，且绝不能包含 <<<<<<< ======= >>>>>>> 冲突标记。
        \(langRule)
        严格返回 JSON 对象（不要多余说明）：
        {"oursIntent":"本地修改意图","theirsIntent":"远程修改意图","conflictType":"mechanical|business","needsHumanDecision":true或false,"reason":"可安全合并或必须人工拍板的依据","mergedCode":"机械合并后的代码，业务冲突时必须为空字符串"}
        """
        var prompt = "文件：\(file)\n"
        if let base, !base.isEmpty { prompt += "\n--- 共同祖先 (Base) ---\n\(String(base.prefix(6000)))\n" }
        prompt += "\n--- 本地版本 (Ours) ---\n\(String(ours.prefix(8000)))\n"
        prompt += "\n--- 远程版本 (Theirs) ---\n\(String(theirs.prefix(8000)))\n"
        let raw = try await complete(system: system, user: prompt, tier: .reasoning, config: config)
        return parseConflictSuggestion(raw)
    }

    static func parseConflictSuggestion(_ raw: String) -> AIConflictSuggestion {
        let cleaned = extractJSONObject(from: raw)
        if let data = cleaned.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let oursIntent = (obj["oursIntent"] as? String) ?? ""
            let theirsIntent = (obj["theirsIntent"] as? String) ?? ""
            let typeRaw = ((obj["conflictType"] as? String) ?? "business").lowercased()
            let conflictType: AIConflictSuggestion.ConflictKind = typeRaw == "mechanical" ? .mechanical : .business
            let merged = (obj["mergedCode"] as? String) ?? ""
            let explicitNeedsHuman = obj["needsHumanDecision"] as? Bool
            // Fail-safe: require human decision whenever uncertain, business conflict, empty, or contains markers.
            let needsHuman = explicitNeedsHuman ?? (conflictType != .mechanical)
                || conflictType != .mechanical
                || merged.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || GitService.containsConflictMarkers(merged)
            let reason = (obj["reason"] as? String) ?? ""
            return AIConflictSuggestion(
                oursIntent: oursIntent,
                theirsIntent: theirsIntent,
                conflictType: conflictType,
                needsHumanDecision: needsHuman,
                reason: reason,
                mergedCode: merged
            )
        }
        // Unstructured fallback: NEVER auto-apply; force human review.
        return AIConflictSuggestion(
            oursIntent: "",
            theirsIntent: "",
            conflictType: .business,
            needsHumanDecision: true,
            reason: "AI 返回非结构化结果，请人工确认合并内容。",
            mergedCode: stripCodeFence(raw)
        )
    }

    static func formatConflictForExternalAI(
        projectPath: String,
        file: String,
        base: String?,
        ours: String,
        theirs: String,
        suggestion: AIConflictSuggestion?,
        language: AppLanguage
    ) -> String {
        var parts: [String] = []
        parts.append(Copy.t("请结合仓库上下文帮我判断并解决以下 Git 合并冲突（项目：\(projectPath)，文件：`\(file)`）：", "Please resolve this Git merge conflict using full repo context (project: \(projectPath), file: `\(file)`):", language: language))
        if let s = suggestion {
            if !s.oursIntent.isEmpty { parts.append("- 本地意图：\(s.oursIntent)") }
            if !s.theirsIntent.isEmpty { parts.append("- 远程意图：\(s.theirsIntent)") }
            if !s.reason.isEmpty { parts.append("- 分歧说明：\(s.reason)") }
        }
        if let base, !base.isEmpty {
            parts.append("\n### Base (共同祖先)\n```\n\(base)\n```")
        }
        parts.append("\n### Ours (本地版本)\n```\n\(ours)\n```")
        parts.append("\n### Theirs (远程版本)\n```\n\(theirs)\n```")
        return parts.joined(separator: "\n")
    }

    static func diagnoseRunLog(command: String, output: String, tier: AIModelTier = .primary, config: AIConfiguration, language: AppLanguage = .chinese) async throws -> String {
        let tail = String(output.suffix(10_000))
        let system: String
        if language == .english {
            system = """
            You are a senior full-stack troubleshooting expert (React/Vue/Node/Go/PHP/Java).
            Analyze the run command and trailing logs and respond in clean Markdown with these exact sections:
            ### Root Cause
            ### Key Clues
            ### Fix Steps
            If the logs show the service started or ran normally with no errors, explicitly state that no error was found—never fabricate problems.
            """
        } else {
            system = """
            你是一位全栈排障专家（熟悉 React/Vue/Node/Go/PHP/Java）。请根据运行命令和日志输出，使用清晰简洁的 Markdown 格式按以下固定小节回答：
            ### 核心原因
            ### 定位线索
            ### 修复步骤
            注意：如果日志显示服务已正常启动且没有报错或异常堆栈，请直接明确说明「当前日志未发现报错，服务运行正常」，严禁硬编故障。
            """
        }
        let user = "运行命令：\(command)\n\n运行日志末尾：\n\(tail)"
        return try await complete(system: system, user: user, tier: tier, config: config)
    }

    static func summarizeCommits(title: String, commitsText: String, kind: AISummaryKind, config: AIConfiguration, language: AppLanguage = .chinese) async throws -> String {
        let clipped = String(commitsText.prefix(16_000))
        let role: String
        switch kind {
        case .changelog:
            role = language == .english
                ? "Summarize the following Git commits into a clean release Changelog in standard Markdown grouped by `### Added`, `### Improved`, `### Fixed`. Merge duplicate/trivial commits, ignore pure merge commits, and omit empty sections."
                : "请根据以下 Git 提交记录整理一份清晰的发版说明（标准 Markdown 格式，按 `### 新增` / `### 优化` / `### 修复` 分类）。要求：合并同类零碎提交、忽略无意义的 Merge/WIP 记录、没有内容的分类不要输出空标题。"
        case .prDescription:
            role = language == .english
                ? "Generate a concise Pull Request description in strictly PLAIN TEXT (NO Markdown #, **, or backticks) using section labels `[Background]`, `[Key Changes]`, `[Verification]`. Keep each bullet concise and never fabricate unexecuted test results."
                : "请根据以下 Git 提交记录生成一份简洁规范的 PR / 合并请求说明。**严格纯文本输出**（严禁使用 `#`、`**`、反引号等 Markdown 符号），使用【变更背景】、【主要改动】、【验证建议】三段标题和 `1. ` 编号条目，禁止编造未执行的测试结论。"
        case .dailyReport:
            role = language == .english
                ? "Summarize the following Git commits into concise plain-text work report bullet points grouped by feature/outcome. Strictly plain text ONLY: NEVER use Markdown syntax such as #, ##, **, backticks, or raw commit hashes."
                : "请根据以下 Git 提交记录总结一份精炼的中文工作汇报/日报条目，按业务模块合并去重，突出实际产出。**严格纯文本输出**：绝对禁止使用 `#`、`##`、`###`、`**`、反引号（`）等任何 Markdown 符号，不要照抄 commit hash，直接使用 `1. ` 编号条目，方便直接粘贴到钉钉/飞书/微信。"
        }
        let raw = try await complete(system: role, user: "范围：\(title)\n\n\(clipped)", tier: .fast, config: config)
        return kind == .changelog ? raw : stripMarkdownToPlainText(raw)
    }

    /// Formats selected findings into a crisp, structured repair prompt for Mode 2 (Copy to Codex / Antigravity).
    static func formatFindingsPrompt(projectPath: String, issues: [AICodeReviewIssue], language: AppLanguage) -> String {
        var lines: [String] = []
        lines.append(Copy.t("请帮我修复以下在 CodeFlight 代码审查中发现的问题（项目路径：\(projectPath)）：", "Please fix the following issues found by CodeFlight code review (project: \(projectPath)):", language: language))
        lines.append("")
        for (idx, issue) in issues.enumerated() {
            let loc = issue.file.isEmpty ? "" : (issue.line.map { "\(issue.file):\($0)" } ?? issue.file)
            lines.append("\(idx + 1). [\(issue.severity.badge(language))] \(loc.isEmpty ? "" : "`\(loc)` — ")\(issue.title)")
            if !issue.detail.isEmpty {
                lines.append("   - 详情与建议：\(issue.detail)")
            }
        }
        lines.append("")
        lines.append(Copy.t("修复完成后，如需验证服务启动或日志，可直接调用 CodeFlight MCP 的 `restart_running_task` / `get_run_logs` 或 `open_diff` 展示改动。", "After fixing, you may call CodeFlight MCP's `restart_running_task` / `get_run_logs` or `open_diff` to verify.", language: language))
        return lines.joined(separator: "\n")
    }

    static func stripCodeFence(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("```") else { return trimmed }
        var lines = trimmed.components(separatedBy: "\n")
        if lines.first?.hasPrefix("```") == true { lines.removeFirst() }
        if lines.last?.trimmingCharacters(in: .whitespaces) == "```" { lines.removeLast() }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractJSONArray(from raw: String) -> String {
        let stripped = stripCodeFence(raw)
        if let start = stripped.firstIndex(of: "["), let end = stripped.lastIndex(of: "]"), start <= end {
            return String(stripped[start...end])
        }
        return stripped
    }

    private static func extractJSONObject(from raw: String) -> String {
        let stripped = stripCodeFence(raw)
        if let start = stripped.firstIndex(of: "{"), let end = stripped.lastIndex(of: "}"), start <= end {
            return String(stripped[start...end])
        }
        return stripped
    }
}
