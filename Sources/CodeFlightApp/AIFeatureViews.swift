import SwiftUI
import AppKit

struct AICodeReviewRequest: Identifiable {
    let id = UUID()
    let projectPath: String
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
    @State private var testing = false
    @State private var testStatus: (ok: Bool, message: String)?
    @State private var copiedFeedback: String?
    @State private var showFastSlot = false
    @State private var showReasoningSlot = false
    @State private var portText = ""
    @State private var saveDebounceTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Built-in AI 3-Tier Models
            sectionBox(text("内置 AI 模型（三档自动派发）", "Built-in AI Models (3-Tier Routing)")) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 6) {
                        Text(text("快捷预设：", "Presets:")).font(.system(size: 11)).foregroundStyle(.secondary)
                        presetButton("DeepSeek") {
                            model.aiConfig.provider = .openAICompatible
                            model.aiConfig.baseURL = "https://api.deepseek.com/v1"
                            model.aiConfig.primaryModel = "deepseek-chat"
                            model.aiConfig.reasoningSlot.model = "deepseek-reasoner"
                            model.aiConfig.reasoningSlot.reusePrimaryEndpoint = true
                            model.saveAIConfiguration()
                        }
                        presetButton("OpenAI") {
                            model.aiConfig.provider = .openAICompatible
                            model.aiConfig.baseURL = "https://api.openai.com/v1"
                            model.aiConfig.primaryModel = "gpt-4.1"
                            model.aiConfig.fastSlot.model = "gpt-4o-mini"
                            model.aiConfig.fastSlot.reusePrimaryEndpoint = true
                            model.saveAIConfiguration()
                        }
                        presetButton("Claude") {
                            model.aiConfig.provider = .anthropic
                            model.aiConfig.baseURL = AIProviderKind.anthropic.defaultBaseURL
                            model.aiConfig.primaryModel = AIProviderKind.anthropic.defaultModel
                            model.saveAIConfiguration()
                        }
                        presetButton("Gemini") {
                            model.aiConfig.provider = .gemini
                            model.aiConfig.baseURL = AIProviderKind.gemini.defaultBaseURL
                            model.aiConfig.primaryModel = AIProviderKind.gemini.defaultModel
                            model.saveAIConfiguration()
                        }
                        presetButton("Ollama") {
                            model.aiConfig.provider = .openAICompatible
                            model.aiConfig.baseURL = "http://127.0.0.1:11434/v1"
                            model.aiConfig.primaryModel = "qwen2.5-coder:7b"
                            model.saveAIConfiguration()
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

                    DisclosureGroup(text("🟢 轻量模型（选填，用于 Commit / 总结 / 解释，留空回退主力）", "Fast Model (optional, fallback to Primary)"), isExpanded: $showFastSlot) {
                        slotEditor(slot: $model.aiConfig.fastSlot, placeholder: "gpt-4o-mini / gemini-2.5-flash")
                            .padding(.top, 6)
                    }
                    .font(.system(size: 11.5))

                    DisclosureGroup(text("🟣 强推理模型（选填，用于冲突合并 / 疑难修复，留空回退主力）", "Reasoning Model (optional, fallback to Primary)"), isExpanded: $showReasoningSlot) {
                        slotEditor(slot: $model.aiConfig.reasoningSlot, placeholder: "deepseek-reasoner / o3 / claude-opus")
                            .padding(.top, 6)
                    }
                    .font(.system(size: 11.5))

                    HStack(spacing: 10) {
                        Button {
                            testAIConnection()
                        } label: {
                            if testing {
                                ProgressView().controlSize(.small)
                            } else {
                                Text(text("测试主力模型连接", "Test Connection"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(testing || !model.aiConfig.isConfigured)

                        if let testStatus {
                            Text(testStatus.message)
                                .font(.caption)
                                .foregroundStyle(testStatus.ok ? .green : .orange)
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
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(model.mcpServer.isRunning ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(model.mcpServer.isRunning
                                     ? "127.0.0.1:\(model.mcpServer.activePort)"
                                     : (model.mcpServer.lastError ?? text("启动中…", "Starting…")))
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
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
            applyPortText()
            model.saveAIConfiguration()
        }
    }

    private func slotEditor(slot: Binding<AIModelSlot>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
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
        }
        .padding(10)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    private func presetButton(_ label: String, action: @escaping () -> Void) -> some View {
        Button(label, action: action)
            .buttonStyle(.bordered)
            .controlSize(.mini)
    }

    private func applyPortText() {
        if let port = Int(portText.trimmingCharacters(in: .whitespaces)), (1024...65535).contains(port) {
            model.aiConfig.mcpPort = port
            model.saveAIConfiguration()
        } else {
            portText = String(model.aiConfig.mcpPort)
        }
    }

    private func testAIConnection() {
        testing = true
        testStatus = nil
        let cfg = model.aiConfig
        Task {
            do {
                let reply = try await AIClientService.complete(
                    system: "Reply with OK only.",
                    user: "Ping",
                    tier: .primary,
                    config: cfg
                )
                await MainActor.run {
                    testing = false
                    testStatus = (true, text("连接成功：\(reply.prefix(40))", "Connected: \(reply.prefix(40))"))
                }
            } catch {
                await MainActor.run {
                    testing = false
                    testStatus = (false, error.localizedDescription)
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

// MARK: - 2. Pre-Commit AI Code Review Sheet (3 Repair Modes)

struct AICodeReviewSheet: View {
    @ObservedObject var model: WorkbenchModel
    let projectPath: String
    let diff: String
    @Environment(\.dismiss) private var dismiss

    @State private var loading = true
    @State private var error: String?
    @State private var issues: [AICodeReviewIssue] = []
    @State private var selectedIDs = Set<UUID>()
    @State private var copiedNotice = false
    @State private var fixingIssueID: UUID?
    @State private var fixProposal: AIFixProposal?
    @State private var fixError: String?
    @State private var reviewTask: Task<Void, Never>?
    @State private var fixTask: Task<Void, Never>?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("提交前 AI 代码快审", "Pre-Commit AI Code Review"), systemImage: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button(text("用强推理重跑", "Rerun with Reasoning")) { runReview(tier: .reasoning) }
                    .controlSize(.small)
                    .disabled(loading)
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }

            if let fixProposal {
                fixPreviewPanel(fixProposal)
            } else if loading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(text("正在审查本次代码改动…", "Reviewing your changes…")).font(.caption).foregroundStyle(.secondary)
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
                    Text(text("未发现明显隐患，可以放心提交", "No significant issues found. Safe to commit.")).font(.system(size: 13, weight: .medium))
                }
                .frame(maxWidth: .infinity, minHeight: 220)
            } else {
                if let fixError {
                    Text(fixError).font(.caption).foregroundStyle(.orange)
                }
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
                Text(text("结果已同步到 MCP (get_latest_ai_findings)，Codex 可直接拉取修复", "Synced to MCP (get_latest_ai_findings) for Codex / Antigravity"))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                Spacer()
                if !issues.isEmpty && fixProposal == nil {
                    Button(copiedNotice ? text("已复制修复指令", "Copied") : text("复制选中问题给外部 AI", "Copy Selected for External AI")) {
                        let chosen = issues.filter { selectedIDs.contains($0.id) }
                        let targets = chosen.isEmpty ? issues : chosen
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
        .frame(minWidth: 640, idealWidth: 720, minHeight: 380, idealHeight: 500)
        .resizableSheet(minimumWidth: 600, minimumHeight: 360, language: model.language)
        .task { runReview(tier: .primary) }
        .onDisappear {
            reviewTask?.cancel()
            fixTask?.cancel()
        }
    }

    private func issueCard(_ issue: AICodeReviewIssue) -> some View {
        let checked = selectedIDs.contains(issue.id)
        let color: Color = issue.severity == .high ? .red : issue.severity == .medium ? .orange : .blue
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    if checked { selectedIDs.remove(issue.id) } else { selectedIDs.insert(issue.id) }
                } label: {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? Color.accentColor : .secondary)
                }.buttonStyle(.plain)

                Text(issue.severity.badge(model.language))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(color.opacity(0.12), in: Capsule())

                Text(issue.title).font(.system(size: 12, weight: .semibold)).lineLimit(2)
                Spacer()

                if !issue.file.isEmpty {
                    Button(issue.line.map { "\(URL(fileURLWithPath: issue.file).lastPathComponent):\($0)" } ?? URL(fileURLWithPath: issue.file).lastPathComponent) {
                        jumpTo(issue)
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11, design: .monospaced))

                    Button {
                        generateBuiltinFix(for: issue)
                    } label: {
                        if fixingIssueID == issue.id {
                            ProgressView().controlSize(.mini)
                        } else {
                            Label(text("内置 AI 修复", "Fix with AI"), systemImage: "wand.and.stars")
                        }
                    }
                    .controlSize(.small)
                    .disabled(fixingIssueID != nil)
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
        .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
    }

    private func fixPreviewPanel(_ proposal: AIFixProposal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(text("内置强推理模型修复预览", "AI Fix Preview") + " · \(proposal.relativePath)", systemImage: "wand.and.stars")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button(text("返回问题列表", "Back")) { fixProposal = nil }
                    .controlSize(.small)
                Button(text("确认应用修复（⌘Z 可撤回）", "Apply Fix (Undoable)")) {
                    applyFixProposal(proposal)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            Text(proposal.explanation).font(.system(size: 11.5)).foregroundStyle(.secondary)
            CodePreview(file: proposal.filePath, content: proposal.fixedContent, search: "", appLanguage: model.language)
                .frame(minHeight: 240, maxHeight: 360)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
        }
    }

    private func runReview(tier: AIModelTier) {
        reviewTask?.cancel()
        loading = true; error = nil; fixError = nil; fixProposal = nil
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

    private func generateBuiltinFix(for issue: AICodeReviewIssue) {
        guard !issue.file.isEmpty else { return }
        let fullPath = issue.file.hasPrefix("/") ? issue.file : URL(fileURLWithPath: projectPath).appendingPathComponent(issue.file).path
        // If this file is currently open with unsaved edits, feed the live buffer so we never clobber unsaved work.
        let content: String
        if model.selectedFile == fullPath && model.shouldUseInlineEditor && model.hasUnsavedEdits {
            content = model.editorDraft
        } else if let disk = try? String(contentsOfFile: fullPath, encoding: .utf8) {
            content = disk
        } else {
            fixError = text("无法读取目标文件：\(issue.file)", "Cannot read file: \(issue.file)")
            return
        }
        let revision = FileRevision.read(fullPath)
        fixingIssueID = issue.id
        fixError = nil
        fixTask?.cancel()
        let cfg = model.aiConfig
        fixTask = Task {
            do {
                let res = try await AIClientService.generateFixForIssue(issue: issue, fileContent: content, config: cfg)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    fixingIssueID = nil
                    fixProposal = AIFixProposal(
                        filePath: fullPath,
                        relativePath: issue.file,
                        originalContent: content,
                        fixedContent: res.fixedContent,
                        explanation: res.explanation,
                        originalRevision: revision
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    fixingIssueID = nil
                    fixError = error.localizedDescription
                }
            }
        }
    }

    private func applyFixProposal(_ proposal: AIFixProposal) {
        // Safety guard: check disk revision before writing so we never clobber concurrent edits.
        let currentRevision = FileRevision.read(proposal.filePath)
        guard currentRevision == proposal.originalRevision else {
            fixError = text("磁盘文件已被外部修改，已取消覆盖。请重新生成修复。", "File changed on disk; aborted overwrite. Please regenerate the fix.")
            fixProposal = nil
            return
        }
        if model.selectedFile == proposal.filePath && model.shouldUseInlineEditor {
            model.pendingExternalReplace = EditorUndoableReplace(file: proposal.filePath, newText: proposal.fixedContent)
        } else {
            do {
                try FileManagementService.writeText(proposal.fixedContent, to: proposal.filePath)
            } catch {
                fixError = error.localizedDescription
                return
            }
            Task { await PreviewCache.shared.invalidate(path: proposal.filePath) }
            model.openFilePath(proposal.filePath)
        }
        fixProposal = nil
        dismiss()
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
                ScrollView {
                    Text(diagnosis)
                        .font(.system(size: 12.5))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(minHeight: 220, maxHeight: 360)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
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
    }

    private func runDiagnosis(tier: AIModelTier) {
        loading = true; error = nil
        let cfg = model.aiConfig
        Task {
            do {
                let res = try await AIClientService.diagnoseRunLog(command: command, output: output, tier: tier, config: cfg)
                await MainActor.run {
                    diagnosis = res
                    model.latestAIDiagnosis = "[\(command)]\n\(res)"
                    loading = false
                }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; loading = false }
            }
        }
    }
}

// MARK: - 4. Editor Selection AI Assistant Sheet (Explain / Find Bugs / Undoable Refactor)

struct AISelectionAssistSheet: View {
    @ObservedObject var model: WorkbenchModel
    let filePath: String
    let fullContent: String
    @Environment(\.dismiss) private var dismiss

    @State private var task: AISelectionTask = .explain
    @State private var customInstruction = ""
    @State private var useReasoning = false
    @State private var loading = false
    @State private var result = ""
    @State private var error: String?

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("AI 代码助手", "AI Code Assistant"), systemImage: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                Text(URL(fileURLWithPath: filePath).lastPathComponent)
                    .font(.system(size: 11.5, design: .monospaced)).foregroundStyle(.secondary)
                Spacer()
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }

            HStack(spacing: 8) {
                Picker("", selection: $task) {
                    ForEach(AISelectionTask.allCases) { t in Text(t.title(model.language)).tag(t) }
                }.pickerStyle(.segmented).labelsHidden().frame(width: 270)
                Toggle(text("使用强推理模型", "Reasoning"), isOn: $useReasoning).font(.system(size: 11.5))
                Spacer()
                Button(text("运行", "Run")) { runAssist() }
                    .buttonStyle(.borderedProminent).controlSize(.small).disabled(loading)
            }

            if task == .refactor {
                TextField(text("输入改写要求（如：提取公共函数、补全错误处理）…", "Refactor instruction…"), text: $customInstruction)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .onSubmit { runAssist() }
            }

            if loading {
                VStack(spacing: 8) { ProgressView(); Text(text("AI 思考中…", "Thinking…")).font(.caption).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(.orange)
            } else if !result.isEmpty {
                ScrollView {
                    Text(result)
                        .font(.system(size: 12, design: task == .refactor ? .monospaced : .default))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(minHeight: 220, maxHeight: 360)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
            } else {
                Text(text("选择模式后点击「运行」，将针对当前文件内容进行分析或轻量改写。", "Choose a mode and click Run.")).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 160, alignment: .center)
            }

            if task == .refactor && !result.isEmpty && model.shouldUseInlineEditor && model.selectedFile == filePath {
                Divider()
                HStack {
                    Spacer()
                    Button(text("应用改写到编辑器（⌘Z 可撤回）", "Apply to Editor (Undoable)")) {
                        model.pendingExternalReplace = EditorUndoableReplace(file: filePath, newText: result)
                        dismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
        }
        .padding(18)
        .frame(minWidth: 600, idealWidth: 680, minHeight: 380, idealHeight: 480)
        .resizableSheet(minimumWidth: 560, minimumHeight: 340, language: model.language)
    }

    private func runAssist() {
        loading = true; error = nil
        let cfg = model.aiConfig
        let tier: AIModelTier? = useReasoning ? .reasoning : nil
        Task {
            do {
                let res = try await AIClientService.assistSelection(
                    file: URL(fileURLWithPath: filePath).lastPathComponent,
                    code: fullContent,
                    task: task,
                    customInstruction: customInstruction,
                    tier: tier,
                    config: cfg
                )
                await MainActor.run { result = res; loading = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; loading = false }
            }
        }
    }
}

// MARK: - 5. Git Commits AI Summary Sheet (Changelog / PR / Daily Report)

struct AIGitSummarySheet: View {
    @ObservedObject var model: WorkbenchModel
    let title: String
    let commitsText: String
    @Environment(\.dismiss) private var dismiss

    @State private var kind: AISummaryKind = .changelog
    @State private var loading = false
    @State private var summary = ""
    @State private var error: String?
    @State private var copied = false

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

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
                Button(text("生成", "Generate")) { runSummary() }
                    .buttonStyle(.borderedProminent).controlSize(.small).disabled(loading)
            }
            if loading {
                VStack(spacing: 8) { ProgressView(); Text(text("正在汇总提交记录…", "Summarizing commits…")).font(.caption).foregroundStyle(.secondary) }
                    .frame(maxWidth: .infinity, minHeight: 220)
            } else if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(.orange)
            } else if !summary.isEmpty {
                ScrollView {
                    Text(summary).font(.system(size: 12.5)).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(10)
                }
                .frame(minHeight: 220, maxHeight: 360)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5))
            }
            Divider()
            HStack {
                Spacer()
                Button(copied ? text("已复制", "Copied") : text("复制结果", "Copy Summary")) {
                    let pb = NSPasteboard.general; pb.clearContents(); pb.setString(summary, forType: .string)
                    copied = true
                    Task { @MainActor in try? await Task.sleep(nanoseconds: 2_500_000_000); copied = false }
                }
                .controlSize(.small).disabled(summary.isEmpty)
            }
        }
        .padding(18)
        .frame(minWidth: 580, idealWidth: 660, minHeight: 360, idealHeight: 460)
        .resizableSheet(minimumWidth: 540, minimumHeight: 340, language: model.language)
        .task { runSummary() }
    }

    private func runSummary() {
        loading = true; error = nil
        let cfg = model.aiConfig
        Task {
            do {
                let res = try await AIClientService.summarizeCommits(title: title, commitsText: commitsText, kind: kind, config: cfg)
                await MainActor.run { summary = res; loading = false }
            } catch {
                await MainActor.run { self.error = error.localizedDescription; loading = false }
            }
        }
    }
}
