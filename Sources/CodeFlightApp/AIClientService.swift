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
            styleInstruction = "请输出一条简洁准确的中文 Git 提交说明（不超过 60 字），不加引号、不加 Markdown 代码块、不加多余解释。"
        case .conventional:
            styleInstruction = "Output a concise Conventional Commit message (e.g. feat(scope): summary or fix: summary). Return ONLY the commit message without markdown fences or quotes."
        case .custom:
            let custom = config.customCommitPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            styleInstruction = custom.isEmpty ? "输出简洁准确的 Git 提交说明，仅返回提交说明正文。" : custom
        }
        let system = "你是一位资深软件工程师，负责根据 Git diff 生成精准的提交说明。\(styleInstruction)"
        let raw = try await complete(system: system, user: "以下是本次待提交的代码变更 Diff：\n\n\(clipped)", tier: .fast, config: config)
        return stripCodeFence(raw)
    }

    static func reviewPreCommitDiff(diff: String, tier: AIModelTier = .primary, config: AIConfiguration, language: AppLanguage) async throws -> [AICodeReviewIssue] {
        let filtered = filterNoisyDiff(diff)
        let clipped = String((filtered.isEmpty ? diff : filtered).prefix(24_000))
        let system = """
        你是一位严谨的高级代码审查专家。请审查用户提供的 Git Diff，只报告真正值得关注的隐患：
        1. 明显 Bug、空指针/越界、竞态、资源泄漏
        2. 安全风险（硬编码密钥、SQL/命令注入、权限绕过）
        3. 遗留调试代码（console.log / dd / print / 测试地址）或误删重要逻辑
        请严格输出 JSON 数组（不要输出 JSON 之外的多余说明），每项格式：
        [{"severity":"high|medium|low","file":"相对路径","line":行号或null,"title":"一句话问题标题","detail":"简明原因与修改建议"}]
        如果没有发现问题，返回 []。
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
        config: AIConfiguration
    ) async throws -> AIConflictSuggestion {
        let system = """
        你是一位极其谨慎的资深 Git 冲突分析专家。请分析本地版本（Ours）、远程版本（Theirs）与共同祖先（Base，如有），并判断冲突性质：
        - 只有纯粹的机械/非业务冲突（如双方各自新增互不干扰的 import、独立函数、注释/格式调整，且合并结果 100% 确定无业务语义矛盾）才能标记 conflictType="mechanical" 且 needsHumanDecision=false。
        - 只要涉及业务逻辑分歧（如同一公式/条件/权限/配置值/文案被双方改成不同含义，或缺乏其他文件上下文无法确定取舍），必须标记 conflictType="business" 且 needsHumanDecision=true，绝不允许擅自猜测。
        严格返回 JSON 对象（不要多余说明）：
        {"oursIntent":"一句话说明本地修改意图","theirsIntent":"一句话说明远程修改意图","conflictType":"mechanical|business","needsHumanDecision":true或false,"reason":"简明说明为何可安全合并或为何必须人工拍板","mergedCode":"建议合并代码（若必须人工拍板可留空字符串，绝不能包含 <<<<<<< ======= >>>>>>> 冲突标记）"}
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

    static func diagnoseRunLog(command: String, output: String, tier: AIModelTier = .primary, config: AIConfiguration) async throws -> String {
        let tail = String(output.suffix(10_000))
        let system = "你是一位全栈排障专家（熟悉 React/Vue/Node/Go/PHP/Java）。请根据运行命令和日志输出，用简洁中文给出：1) 核心报错原因；2) 具体排查与修复步骤。"
        let user = "运行命令：\(command)\n\n运行日志末尾：\n\(tail)"
        return try await complete(system: system, user: user, tier: tier, config: config)
    }

    static func summarizeCommits(title: String, commitsText: String, kind: AISummaryKind, config: AIConfiguration) async throws -> String {
        let clipped = String(commitsText.prefix(16_000))
        let role: String
        switch kind {
        case .changelog:
            role = "请根据以下 Git 提交记录整理一份清晰、面向发版的中文 Changelog（按「新增 / 优化 / 修复」分类）。"
        case .prDescription:
            role = "请根据以下 Git 提交记录生成一份规范的 PR / 合并请求说明（包含：变更背景、主要改动点、测试建议）。"
        case .dailyReport:
            role = "请根据以下 Git 提交记录总结一份精炼的中文工作汇报/日报条目，突出产出与业务价值。"
        }
        return try await complete(system: role, user: "范围：\(title)\n\n\(clipped)", tier: .fast, config: config)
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
