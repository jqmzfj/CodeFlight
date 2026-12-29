import SwiftUI
import AppKit

struct AICodeReviewRequest: Identifiable {
    let id = UUID()
    let projectPath: String
    let paths: [String]
    let diff: String
}

struct AIRunDiagnosisRequest: Identifiable {
    let id = UUID()
    let command: String
    let output: String
}

struct AIGitSummaryRequest: Identifiable {
    let id = UUID()
    let title: String
    let commitsText: String
}

// MARK: - 1. Settings: AI 3-Tier Models + Local MCP Server + Skill Installer

struct AISettingsSection: View {
    @ObservedObject var model: WorkbenchModel
    @State private var testingTier: AIModelTier?
    @State private var tierTestStatus: [AIModelTier: (ok: Bool, message: String)] = [:]
    @State private var copiedFeedback: String?
    @State private var showFastSlot = false
    @State private var showReasoningSlot = false
    @State private var portText = ""
    @State private var saveDebounceTask: Task<Void, Never>?
    @State private var testConnectionTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Built-in AI 3-Tier Models
            sectionBox(text("内置 AI 模型（三档自动派发）", "Built-in AI Models (3-Tier Routing)")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text(text("快捷预设：", "Presets:")).font(.system(size: 11)).foregroundStyle(.secondary)
                        presetButton("DeepSeek") {
                            applyPreset(provider: .openAICompatible, baseURL: "https://api.deepseek.com/v1", primaryModel: "deepseek-flash", fastModel: "", reasoningModel: "deepseek-v4-pro")
                        }
                        presetButton("OpenAI") {
                            applyPreset(provider: .openAICompatible, baseURL: "https://api.openai.com/v1", primaryModel: "gpt-4.1", fastModel: "gpt-4o-mini", reasoningModel: "")
                        }
                        presetButton("Claude") {
                            applyPreset(provider: .anthropic, baseURL: AIProviderKind.anthropic.defaultBaseURL, primaryModel: AIProviderKind.anthropic.defaultModel, fastModel: "", reasoningModel: "")
                        }
                        presetButton("Gemini") {
                            applyPreset(provider: .gemini, baseURL: AIProviderKind.gemini.defaultBaseURL, primaryModel: AIProviderKind.gemini.defaultModel, fastModel: "", reasoningModel: "")
                        }
                        presetButton("Ollama") {
                            applyPreset(provider: .openAICompatible, baseURL: "http://127.0.0.1:11434/v1", primaryModel: "qwen2.5-coder:7b", fastModel: "", reasoningModel: "")
                        }
                    }

                    LabeledContent(text("协议类型", "Provider")) {
                        Picker("", selection: $model.aiConfig.provider) {
                            ForEach(AIProviderKind.allCases) { p in Text(p.displayName).tag(p) }
                        }.labelsHidden().frame(maxWidth: 280)
                    }

                    LabeledContent(text("接口地址 (Base URL)", "Base URL")) {
                        TextField("https://api.deepseek.com/v1", text: $model.aiConfig.baseURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }

                    LabeledContent("API Key") {
                        SecureField(text("输入 API Key（本地 AES-GCM 加密存储）", "Enter API Key (encrypted locally via AES-GCM)"), text: $model.aiConfig.apiKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }

                    LabeledContent(text("主力模型（必填）", "Primary Model")) {
                        TextField("deepseek-chat / gpt-4.1 / claude-sonnet", text: $model.aiConfig.primaryModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                    }

                    LabeledContent(text("本地代理（可选）", "Local Proxy (Optional)")) {
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("http://127.0.0.1:7890 / socks5://127.0.0.1:7891 / 7890", text: $model.aiConfig.proxyURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                            if !model.aiConfig.proxyURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if let parsed = AIProxyParser.parse(model.aiConfig.proxyURL) {
                                    Text(text("已识别：\(parsed.scheme.rawValue.uppercased()) · \(parsed.host):\(parsed.port)（仅作用于勾选了代理的模型）", "Parsed: \(parsed.scheme.rawValue.uppercased()) · \(parsed.host):\(parsed.port) (only models with proxy checked)"))
                                        .font(.caption2).foregroundStyle(.secondary)
                                } else {
                                    Text(text("代理格式无效，示例：http://127.0.0.1:7890、socks5://127.0.0.1:7891 或直接填端口号 7890", "Invalid proxy format. Examples: http://127.0.0.1:7890, socks5://127.0.0.1:7891, or 7890"))
                                        .font(.caption2).foregroundStyle(.orange)
                                }
                            }
                        }
                    }

                    Toggle(text("主力模型通过本地代理访问（国外模型如 OpenAI / Claude / Gemini 可勾选）", "Route Primary model through local proxy"), isOn: $model.aiConfig.primaryUseProxy)
                        .font(.system(size: 11.5))

                    LabeledContent(text("Commit 说明风格", "Commit Style")) {
                        Picker("", selection: $model.aiConfig.commitStyle) {
                            ForEach(AICommitStyle.allCases) { s in Text(s.title(model.language)).tag(s) }
                        }.labelsHidden().frame(maxWidth: 260)
                    }

                    if model.aiConfig.commitStyle == .custom {
                        TextField(text("自定义 Commit 提示词模板…", "Custom commit prompt template…"), text: $model.aiConfig.customCommitPrompt)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5))
                    }

                    LabeledContent(text("冲突合并 AI 偏好", "Conflict Merge AI Policy")) {
                        Picker("", selection: $model.aiConfig.conflictMergePolicy) {
                            ForEach(AIConflictMergePolicy.allCases) { policy in
                                Text(policy.title(model.language)).tag(policy)
                            }
                        }.labelsHidden().frame(maxWidth: 340)
                    }

                    FullRowDisclosure(
                        isExpanded: $showFastSlot,
                        title: text("🟢 轻量模型（选填，用于 Commit / 总结）", "Fast Model (optional, Commit / Summary)"),
                        badge: effectiveSlotBadge(slot: model.aiConfig.fastSlot)
                    ) {
                        slotEditor(tier: .fast, slot: $model.aiConfig.fastSlot, placeholder: "gpt-4o-mini / gemini-2.5-flash")
                            .padding(.top, 6)
                    }

                    FullRowDisclosure(
                        isExpanded: $showReasoningSlot,
                        title: text("🟣 强推理模型（选填，用于冲突分析 / 深度复审）", "Reasoning Model (optional, Conflict / Deep Review)"),
                        badge: effectiveSlotBadge(slot: model.aiConfig.reasoningSlot)
                    ) {
                        slotEditor(tier: .reasoning, slot: $model.aiConfig.reasoningSlot, placeholder: "deepseek-v4-pro / o3 / claude-opus")
                            .padding(.top, 6)
                    }

                    HStack(spacing: 10) {
                        Button {
                            testAIConnection(tier: .primary)
                        } label: {
                            if testingTier == .primary {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(text("测试主力模型连接", "Test Primary Connection"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(testingTier != nil || !model.aiConfig.isConfigured)

                        if let status = tierTestStatus[.primary] {
                            Text(status.message)
                                .font(.caption)
                                .foregroundStyle(status.ok ? .green : .orange)
                                .lineLimit(2)
                        }
                        Spacer()
                    }

                    Text(text("API Key 经 CryptoKit AES-GCM 加密存入 ~/Library/Application Support/CodeFlight/ai-config.json（0600 权限），磁盘无明文特征，升级不弹钥匙串密码。", "API keys are AES-GCM encrypted in ~/Library/Application Support/CodeFlight/ai-config.json (0600). No plaintext keys on disk and no Keychain prompts."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            // Mode 2: Local MCP Server + Skill Installer
            sectionBox(text("外部 AI 工具联动（本地 MCP · Codex / Claude / Antigravity）", "External AI Tools (Local MCP)")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle(text("启用本地 MCP 服务（默认关闭）", "Enable local MCP server (default off)"), isOn: $model.aiConfig.mcpEnabled)
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        if model.aiConfig.mcpEnabled {
                            MCPStatusBadge(mcpServer: model.mcpServer, language: model.language)
                        }
                    }

                    if model.aiConfig.mcpEnabled {
                        HStack(spacing: 10) {
                            Text(text("本地端口", "Port")).font(.system(size: 11.5)).foregroundStyle(.secondary)
                            TextField("47832", text: $portText)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 11.5, design: .monospaced))
                                .frame(width: 80)
                                .onSubmit { applyPortText() }
                            Spacer()
                            Button(text("重置鉴权 Token", "Regenerate Token")) {
                                model.aiConfig.mcpAuthToken = AIConfiguration.generateToken()
                                model.saveAIConfiguration()
                                flashCopied(text("已生成新 Token", "Token regenerated"))
                            }
                            .controlSize(.small)
                        }

                        Toggle(text("允许外部 AI 执行本地可逆 Git 操作（fetch/commit/checkout/pull/stash）", "Allow reversible local Git tools via MCP"), isOn: $model.aiConfig.mcpAllowLocalGit)
                            .font(.system(size: 11.5))

                        if model.aiConfig.mcpAllowLocalGit {
                            Toggle(text("本地 Git 写入操作前弹窗请我点击确认（推荐）", "Prompt for user confirmation before MCP Git write actions"), isOn: $model.aiConfig.mcpConfirmLocalGitWrites)
                                .font(.system(size: 11.5))
                                .padding(.leading, 18)
                        }

                        Toggle(text("允许读取终端会话列表", "Allow reading terminal session list"), isOn: $model.aiConfig.mcpAllowTerminalRead)
                            .font(.system(size: 11.5))

                        Divider()

                        HStack(spacing: 8) {
                            Button(text("复制 AI 自动接入提示词", "Copy Auto-Connect Prompt")) {
                                copyString(CodeFlightSkillInstaller.autoConnectPrompt(port: model.aiConfig.mcpPort, token: model.aiConfig.mcpAuthToken, language: model.language))
                                flashCopied(text("已复制提示词，粘贴发给 Codex / Antigravity 即可自动配好", "Prompt copied for Codex / Antigravity"))
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)

                            Button(text("复制 Codex TOML", "Copy Codex TOML")) {
                                copyString(CodeFlightMCPServer.codexConfigSnippet(port: model.aiConfig.mcpPort, token: model.aiConfig.mcpAuthToken))
                                flashCopied(text("已复制 Codex config.toml 片段", "Codex TOML copied"))
                            }
                            .controlSize(.small)

                            Button(text("复制 JSON", "Copy JSON")) {
                                copyString(CodeFlightMCPServer.claudeConfigSnippet(port: model.aiConfig.mcpPort, token: model.aiConfig.mcpAuthToken))
                                flashCopied(text("已复制 Claude/Antigravity JSON", "JSON copied"))
                            }
                            .controlSize(.small)
                        }

                        HStack(spacing: 8) {
                            Button(text("重新同步 ~/.agents/skills/codeflight/SKILL.md", "Sync SKILL.md")) {
                                let ok = CodeFlightSkillInstaller.installSkill(port: model.aiConfig.mcpPort)
                                flashCopied(ok ? text("已同步 Skill 文件（不含任何密钥）", "SKILL.md synced (zero secrets)") : text("同步失败", "Sync failed"))
                            }
                            .controlSize(.small)

                            Button(text("打开 Skill 目录", "Open Skill Folder")) {
                                let dir = CodeFlightSkillInstaller.defaultSkillURL.deletingLastPathComponent()
                                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                                NSWorkspace.shared.open(dir)
                            }
                            .controlSize(.small)
                        }

                        if let copiedFeedback {
                            Text(copiedFeedback)
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }

                    Text(text("推送与强推永远只弹确认窗口由你点击；静默推、强推、reset --hard、回滚丢弃与读取 API Key 永久禁止。", "Silent push, force push, reset --hard, discard, and reading API keys are permanently blocked. Push only opens the confirmation dialog."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .onAppear { portText = String(model.aiConfig.mcpPort) }
        .onChange(of: model.aiConfig.mcpEnabled) { _ in
            saveDebounceTask?.cancel()
            model.saveAIConfiguration()
        }
        .onChange(of: model.aiConfig) { _ in
            saveDebounceTask?.cancel()
            saveDebounceTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 350_000_000)
                guard !Task.isCancelled else { return }
                model.saveAIConfiguration()
            }
        }
        .onDisappear {
            saveDebounceTask?.cancel()
            testConnectionTask?.cancel()
            applyPortText()
            model.saveAIConfiguration()
        }
    }

    private func slotEditor(tier: AIModelTier, slot: Binding<AIModelSlot>, placeholder: String) -> some View {
        let resolved = model.aiConfig.resolvedEndpoint(for: tier)
        return VStack(alignment: .leading, spacing: 8) {
            LabeledContent(text("模型名称", "Model Name")) {
                TextField(placeholder, text: slot.model)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))
            }
            Toggle(text("复用主力模型的接口地址与 API Key", "Reuse Primary Base URL & API Key"), isOn: slot.reusePrimaryEndpoint)
                .font(.system(size: 11))
            if !slot.wrappedValue.reusePrimaryEndpoint {
                LabeledContent(text("协议", "Provider")) {
                    Picker("", selection: slot.provider) {
                        ForEach(AIProviderKind.allCases) { p in Text(p.displayName).tag(p) }
                    }.labelsHidden().frame(maxWidth: 260)
                }
                LabeledContent("Base URL") {
                    TextField("https://...", text: slot.baseURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
                LabeledContent("API Key") {
                    SecureField("API Key", text: slot.apiKey)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                }
            }
            Toggle(text("此模型通过本地代理访问", "Route this model through local proxy"), isOn: slot.useProxy)
                .font(.system(size: 11))
            HStack(spacing: 8) {
                Button {
                    testAIConnection(tier: tier)
                } label: {
                    if testingTier == tier {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(text("测试此模型连接", "Test This Model"))
                    }
                }
                .controlSize(.small)
                .disabled(testingTier != nil || !resolved.isConfigured)
                if let status = tierTestStatus[tier] {
                    Text(status.message)
                        .font(.caption)
                        .foregroundStyle(status.ok ? .green : .orange)
                        .lineLimit(2)
                }
                Spacer()
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func presetButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.bordered)
            .controlSize(.mini)
    }

    private func applyPreset(
        provider: AIProviderKind,
        baseURL: String,
        primaryModel: String,
        fastModel: String,
        reasoningModel: String
    ) {
        model.aiConfig.provider = provider
        model.aiConfig.baseURL = baseURL
        model.aiConfig.primaryModel = primaryModel
        // Always reset slots that reuse the primary endpoint so stale models from
        // a previously clicked preset (e.g. gpt-4o-mini under DeepSeek) never leak across providers.
        if model.aiConfig.fastSlot.reusePrimaryEndpoint {
            model.aiConfig.fastSlot.model = fastModel
        }
        if model.aiConfig.reasoningSlot.reusePrimaryEndpoint {
            model.aiConfig.reasoningSlot.model = reasoningModel
        }
        model.saveAIConfiguration()
    }

    private func effectiveSlotBadge(slot: AIModelSlot) -> String {
        let trimmed = slot.model.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return text("跟随主力", "Fallback: Primary")
        }
        return trimmed
    }

    private func applyPortText() {
        if let port = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(port) {
            model.aiConfig.mcpPort = port
            model.saveAIConfiguration()
        } else {
            portText = String(model.aiConfig.mcpPort)
        }
    }

    private func testAIConnection(tier: AIModelTier) {
        testConnectionTask?.cancel()
        testingTier = tier
        tierTestStatus[tier] = nil
        let cfg = model.aiConfig
        let viaProxy = cfg.resolvedEndpoint(for: tier).proxy != nil
        testConnectionTask = Task {
            do {
                let reply = try await AIClientService.complete(
                    system: "Reply with OK only.",
                    user: "Ping",
                    tier: tier,
                    config: cfg
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    testingTier = nil
                    let proxySuffix = viaProxy ? text("（已走代理）", " (via proxy)") : ""
                    tierTestStatus[tier] = (true, text("连接成功\(proxySuffix)：\(reply.prefix(32))", "Connected\(proxySuffix): \(reply.prefix(32))"))
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    testingTier = nil
                    tierTestStatus[tier] = (false, error.localizedDescription)
                }
            }
        }
    }

    private func copyString(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }

    private func flashCopied(_ message: String) {
        copiedFeedback = message
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if copiedFeedback == message { copiedFeedback = nil }
        }
    }

    private func sectionBox<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12, content: content)
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.07)))
        }
    }
}

private struct MCPStatusBadge: View {
    @ObservedObject var mcpServer: CodeFlightMCPServer
    let language: AppLanguage

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(mcpServer.isRunning ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(mcpServer.isRunning
                 ? "127.0.0.1:\(mcpServer.activePort)"
                 : (mcpServer.lastError ?? Copy.t("启动中…", "Starting…", language: language)))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }
}

/// Full-row clickable disclosure header (keeps chevron icon size unchanged while
/// expanding the hit target across the entire row width with subtle hover feedback).
struct FullRowDisclosure<Content: View>: View {
    @Binding var isExpanded: Bool
    let title: String
    var badge: String? = nil
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, alignment: .center)
                    Text(title)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                .padding(.vertical, 5)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(hovered ? Color.primary.opacity(0.05) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered = $0 }

            if isExpanded {
                content()
            }
        }
    }
}

// MARK: - 2. Pre-Commit AI Code Review Sheet (Audit + Handoff to External AI + Fresh Re-Review)

struct AICodeReviewSheet: View {
    @ObservedObject var model: WorkbenchModel
    let projectPath: String
    let paths: [String]
    let initialDiff: String
    @Environment(\.dismiss) private var dismiss

    @State private var currentDiff: String = ""
    @State private var loading = true
    @State private var error: String?
    @State private var issues: [AICodeReviewIssue] = []
    @State private var selectedIDs = Set<UUID>()
    @State private var copiedNotice = false
    @State private var reviewTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("提交前 AI 代码风险快审", "Pre-Commit AI Risk Review"), systemImage: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(text("拉取最新改动复审", "Re-Review Latest Diff")) {
                    refreshDiffAndReview(tier: .primary)
                }
                .controlSize(.small)
                .disabled(loading)
                Button(text("用强推理深度复审", "Deep Review (Reasoning)")) {
                    refreshDiffAndReview(tier: .reasoning)
                }
                .controlSize(.small)
                .disabled(loading)
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }

            if loading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(text("正在审查本次代码改动风险…", "Reviewing your changes for risks…")).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 240)
            } else if let error {
                VStack(alignment: .leading, spacing: 10) {
                    Text(error).font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled)
                    Button(text("打开 AI 设置…", "Open AI Settings…")) { dismiss(); model.showSettings = true }
                }
                .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
            } else if issues.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.seal.fill").font(.system(size: 28)).foregroundStyle(.green)
                    Text(text("未发现明显风险隐患，可以放心提交", "No significant risks found. Safe to commit.")).font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(issues) { issue in
                            issueCard(issue)
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 240, maxHeight: 380)
            }

            Divider()

            HStack(spacing: 10) {
                Text(text("结果已同步到 MCP (get_latest_ai_findings)，改完后可点「拉取最新改动复审」确认清零", "Synced to MCP (get_latest_ai_findings). Click Re-Review Latest Diff after fixes."))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                if !issues.isEmpty {
                    Button(copiedNotice ? text("已复制修复指令", "Copied") : text("复制选中问题给外部 AI 去修改", "Copy Selected for External AI")) {
                        let unresolved = issues.filter { !model.resolvedAIReviewIssueIDs.contains($0.id) }
                        let chosen = unresolved.filter { selectedIDs.contains($0.id) }
                        let targets = chosen.isEmpty ? (unresolved.isEmpty ? issues : unresolved) : chosen
                        let prompt = AIClientService.formatFindingsPrompt(
                            projectPath: projectPath,
                            issues: targets,
                            language: model.language
                        )
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(prompt, forType: .string)
                        copiedNotice = true
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 2_500_000_000)
                            copiedNotice = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 660, idealWidth: 740, minHeight: 380, idealHeight: 500)
        .resizableSheet(minimumWidth: 620, minimumHeight: 360, language: model.language)
        .task {
            currentDiff = initialDiff
            runReview(diff: initialDiff, tier: .primary)
        }
        .onDisappear {
            reviewTask?.cancel()
        }
    }

    private func issueCard(_ issue: AICodeReviewIssue) -> some View {
        let checked = selectedIDs.contains(issue.id)
        let resolved = model.resolvedAIReviewIssueIDs.contains(issue.id)
        let color: Color = resolved ? .secondary : (issue.severity == .high ? .red : issue.severity == .medium ? .orange : .blue)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if checked { selectedIDs.remove(issue.id) } else { selectedIDs.insert(issue.id) }
                } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Color.accentColor : .secondary)
                }.buttonStyle(.plain)

                Text(resolved ? text("已处理", "Resolved") : issue.severity.badge(model.language))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(resolved ? .green : color)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background((resolved ? Color.green : color).opacity(0.12), in: Capsule())

                Text(issue.title)
                    .font(.system(size: 12, weight: .semibold))
                    .strikethrough(resolved, color: .secondary)
                    .foregroundStyle(resolved ? .secondary : .primary)
                    .lineLimit(2)
                Spacer()

                Button {
                    model.toggleAIReviewIssueResolved(issue.id)
                    if model.resolvedAIReviewIssueIDs.contains(issue.id) {
                        selectedIDs.remove(issue.id)
                    }
                } label: {
                    Label(resolved ? text("恢复", "Reopen") : text("标记已处理", "Resolve"),
                          systemImage: resolved ? "arrow.uturn.backward.circle" : "checkmark.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(resolved ? Color.secondary : Color.green)
                }
                .buttonStyle(.plain)
                .help(text("标记为已处理/忽略后，MCP 不会再重复推送给外部 AI", "Resolved issues are excluded from MCP get_latest_ai_findings"))

                if !issue.file.isEmpty {
                    Button(issue.line.map { "\(URL(fileURLWithPath: issue.file).lastPathComponent):\($0)" } ?? URL(fileURLWithPath: issue.file).lastPathComponent) {
                        jumpTo(issue)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11, design: .monospaced))
                }
            }
            if !issue.detail.isEmpty {
                Text(issue.detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 24)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .opacity(resolved ? 0.62 : 1.0)
        .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
    }

    private func refreshDiffAndReview(tier: AIModelTier) {
        reviewTask?.cancel()
        loading = true; error = nil
        reviewTask = Task {
            let fresh = await model.collectDiffForAI(paths: paths, projectPathOverride: projectPath)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                currentDiff = fresh
                if fresh.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    issues = []
                    selectedIDs = []
                    if model.selectedProject?.path == projectPath {
                        model.latestAIReviewIssues = []
                    }
                    loading = false
                } else {
                    runReview(diff: fresh, tier: tier)
                }
            }
        }
    }

    private func runReview(diff: String, tier: AIModelTier) {
        reviewTask?.cancel()
        loading = true; error = nil
        let cfg = model.aiConfig
        let lang = model.language
        reviewTask = Task {
            do {
                let found = try await AIClientService.reviewPreCommitDiff(diff: diff, tier: tier, config: cfg, language: lang)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    issues = found
                    selectedIDs = Set(found.filter { $0.severity != .low }.map(\.id))
                    if model.selectedProject?.path == projectPath {
                        model.latestAIReviewIssues = found
                        model.resolvedAIReviewIssueIDs.removeAll()
                    }
                    loading = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.error = error.localizedDescription
                    loading = false
                }
            }
        }
    }

    private func jumpTo(_ issue: AICodeReviewIssue) {
        guard !issue.file.isEmpty else { return }
        let full = issue.file.hasPrefix("/") ? issue.file : URL(fileURLWithPath: projectPath).appendingPathComponent(issue.file).path
        guard FileManager.default.fileExists(atPath: full) else { return }
        dismiss()
        model.openFileAtLine(full, line: issue.line ?? 1)
    }
}

// MARK: - 3. Run Log AI Diagnosis Sheet

struct AIRunLogDiagnosisSheet: View {
    @ObservedObject var model: WorkbenchModel
    let command: String
    let output: String
    @Environment(\.dismiss) private var dismiss

    @State private var loading = true
    @State private var diagnosis = ""
    @State private var error: String?
    @State private var copied = false
    @State private var diagnosisTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("运行日志 AI 诊断", "AI Run Log Diagnosis"), systemImage: "stethoscope")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(text("用强推理重跑", "Rerun with Reasoning")) { runDiagnosis(tier: .reasoning) }
                    .controlSize(.small)
                    .disabled(loading)
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text(command).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1)
            Divider()
            if loading {
                VStack(spacing: 8) { ProgressView(); Text(text("正在分析报错堆栈…", "Analyzing logs…")).font(.caption).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if let error {
                VStack(alignment: .leading, spacing: 10) {
                    Text(error).font(.system(size: 12)).foregroundStyle(.orange)
                    Button(text("打开 AI 设置…", "Open AI Settings…")) { dismiss(); model.showSettings = true }
                }.frame(maxWidth: .infinity, minHeight: 180, alignment: .topLeading)
            } else {
                MarkdownPreviewView(markdown: diagnosis, fontSize: 12.5, language: model.language)
                    .frame(minHeight: 240, maxHeight: 380)
                    .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
            }
            Divider()
            HStack {
                Text(text("诊断结论已同步到 MCP (get_latest_ai_findings)", "Synced to MCP (get_latest_ai_findings)")).font(.system(size: 10.5)).foregroundStyle(.tertiary)
                Spacer()
                Button(copied ? text("已复制", "Copied") : text("复制诊断与日志给外部 AI", "Copy Diagnosis for External AI")) {
                    let payload = "运行命令：\(command)\n\nAI 诊断结论：\n\(diagnosis)\n\n相关日志末尾：\n\(String(output.suffix(3000)))"
                    let pb = NSPasteboard.general; pb.clearContents(); pb.setString(payload, forType: .string)
                    copied = true
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 2_500_000_000); copied = false }
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(diagnosis.isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 580, idealWidth: 660, minHeight: 360, idealHeight: 460)
        .resizableSheet(minimumWidth: 540, minimumHeight: 340, language: model.language)
        .task { runDiagnosis(tier: .primary) }
        .onDisappear { diagnosisTask?.cancel() }
    }

    private func runDiagnosis(tier: AIModelTier) {
        diagnosisTask?.cancel()
        loading = true; error = nil
        let cfg = model.aiConfig
        let lang = model.language
        diagnosisTask = Task {
            do {
                let res = try await AIClientService.diagnoseRunLog(command: command, output: output, tier: tier, config: cfg, language: lang)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    diagnosis = res
                    model.latestAIDiagnosis = "[\(command)]\n\(res)"
                    loading = false
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run { self.error = error.localizedDescription; loading = false }
            }
        }
    }
}

// MARK: - 4. Git Commits AI Summary Sheet (Per-Tab Cached Changelog / Plain-Text PR & Daily Report)

struct AIGitSummarySheet: View {
    @ObservedObject var model: WorkbenchModel
    let title: String
    let commitsText: String
    @Environment(\.dismiss) private var dismiss

    @State private var kind: AISummaryKind = .changelog
    @State private var loadingKind: AISummaryKind?
    @State private var summaries: [AISummaryKind: String] = [:]
    @State private var errors: [AISummaryKind: String] = [:]
    @State private var copiedTag: String?
    @State private var summaryTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var activeSummary: String { summaries[kind] ?? "" }
    private var activeError: String? { errors[kind] }
    private var isLoadingCurrent: Bool { loadingKind == kind }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("Git 提交 AI 总结", "AI Commit Summary"), systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack(spacing: 8) {
                Picker("", selection: $kind) {
                    ForEach(AISummaryKind.allCases) { k in Text(k.title(model.language)).tag(k) }
                }.pickerStyle(.segmented).labelsHidden()
                Button(activeSummary.isEmpty ? text("生成", "Generate") : text("重新生成", "Regenerate")) {
                    runSummary(for: kind, force: true)
                }
                .buttonStyle(.borderedProminent).controlSize(.small).disabled(isLoadingCurrent)
            }
            if isLoadingCurrent {
                VStack(spacing: 8) { ProgressView(); Text(text("正在汇总提交记录…", "Summarizing commits…")).font(.caption).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 240)
            } else if let error = activeError {
                Text(error).font(.system(size: 12)).foregroundStyle(.orange).textSelection(.enabled)
                    .frame(maxWidth: .infinity, minHeight: 200, alignment: .topLeading)
            } else if !activeSummary.isEmpty {
                if kind == .changelog {
                    MarkdownPreviewView(markdown: activeSummary, fontSize: 12.5, language: model.language)
                        .frame(minHeight: 240, maxHeight: 380)
                        .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
                } else {
                    ScrollView {
                        Text(activeSummary)
                            .font(.system(size: 12.5))
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(12)
                    }
                    .frame(minHeight: 240, maxHeight: 380)
                    .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
                }
            } else {
                Spacer(minLength: 200)
            }
            Divider()
            HStack(spacing: 8) {
                Text(kind == .changelog
                     ? text("已按标准 Markdown 渲染，支持按需复制纯文本或 Markdown", "Rendered as Markdown; copy as Plain Text or Markdown")
                     : text("已约束为干净纯文本，可直接粘贴至钉钉 / 飞书 / 微信 / PR", "Clean plain text ready to paste into chat or PRs"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                if kind == .changelog {
                    Button(copiedTag == "plain" ? text("已复制纯文本", "Copied Plain Text") : text("复制纯文本", "Copy Plain Text")) {
                        copyText(AIClientService.stripMarkdownToPlainText(activeSummary), tag: "plain")
                    }
                    .controlSize(.small).disabled(activeSummary.isEmpty)

                    Button(copiedTag == "md" ? text("已复制 Markdown", "Copied Markdown") : text("复制 Markdown", "Copy Markdown")) {
                        copyText(activeSummary, tag: "md")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small).disabled(activeSummary.isEmpty)
                } else {
                    Button(copiedTag == "plain" ? text("已复制", "Copied") : text("复制纯文本", "Copy Plain Text")) {
                        copyText(activeSummary, tag: "plain")
                    }
                    .buttonStyle(.borderedProminent).controlSize(.small).disabled(activeSummary.isEmpty)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 600, idealWidth: 680, minHeight: 380, idealHeight: 480)
        .resizableSheet(minimumWidth: 560, minimumHeight: 350, language: model.language)
        .task { runSummary(for: kind, force: false) }
        .onChange(of: kind) { newKind in
            if summaries[newKind] == nil && errors[newKind] == nil {
                runSummary(for: newKind, force: false)
            }
        }
        .onDisappear { summaryTask?.cancel() }
    }

    private func copyText(_ value: String, tag: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
        copiedTag = tag
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if copiedTag == tag { copiedTag = nil }
        }
    }

    private func runSummary(for targetKind: AISummaryKind, force: Bool) {
        if !force, summaries[targetKind] != nil { return }
        summaryTask?.cancel()
        loadingKind = targetKind
        errors[targetKind] = nil
        let cfg = model.aiConfig
        let lang = model.language
        summaryTask = Task {
            do {
                let res = try await AIClientService.summarizeCommits(title: title, commitsText: commitsText, kind: targetKind, config: cfg, language: lang)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    summaries[targetKind] = res
                    if loadingKind == targetKind { loadingKind = nil }
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    errors[targetKind] = error.localizedDescription
                    if loadingKind == targetKind { loadingKind = nil }
                }
            }
        }
    }
}
