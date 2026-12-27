import SwiftUI

enum GitSyncKind: String, Identifiable {
    case push, pull, fetch
    var id: String { rawValue }
}

enum GitPullStrategy: String, CaseIterable, Identifiable {
    case fastForward, merge, rebase
    var id: String { rawValue }
    var arguments: String { arguments(autoStash: false) }
    func arguments(autoStash: Bool) -> String {
        switch self {
        case .fastForward:
            return autoStash ? "--ff-only --no-rebase --autostash" : "--ff-only --no-rebase"
        case .merge:
            return autoStash ? "--no-rebase --no-edit --ff --autostash" : "--no-rebase --no-edit --ff"
        case .rebase:
            return autoStash ? "--rebase --autostash --ff" : "--rebase --no-autostash --ff"
        }
    }
}

struct GitPushRejectedContext: Identifiable {
    let id = UUID()
    let remote: String
    let branch: String
    let setUpstream: Bool
    let credentials: GitCredentials
    let rawOutput: String
}

struct GitSyncInfo {
    var branch = ""
    var hasHead = false
    var upstream = ""
    var remote = ""
    var remoteBranch = ""
    var ahead: Int?
    var behind: Int?
}

extension GitService {
    static func syncInfo(at path: String) async -> GitSyncInfo {
        var info = GitSyncInfo()
        let branch = await CommandRunner.run(command: "git symbolic-ref --quiet --short HEAD", cwd: path)
        info.branch = branch.status == 0 ? branch.output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        info.hasHead = await CommandRunner.run(command: "git rev-parse --verify HEAD", cwd: path).status == 0
        guard !info.branch.isEmpty else { return info }
        let metadata = await CommandRunner.run(command: "git for-each-ref --format='%(upstream:short)%00%(upstream:remotename)%00%(upstream:remoteref)' \(Shell.quote("refs/heads/" + info.branch))", cwd: path)
        let fields = metadata.output.trimmingCharacters(in: .newlines).components(separatedBy: "\0")
        if fields.count == 3 {
            info.upstream = fields[0]
            info.remote = fields[1]
            info.remoteBranch = fields[2].hasPrefix("refs/heads/") ? String(fields[2].dropFirst(11)) : fields[2]
        }
        if !info.upstream.isEmpty {
            let counts = await CommandRunner.run(command: "git rev-list --left-right --count HEAD...@{upstream}", cwd: path)
            let values = counts.output.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
            if counts.status == 0, values.count == 2 { info.ahead = values[0]; info.behind = values[1] }
        }
        return info
    }

    static func push(remote: String, branch: String, setUpstream: Bool, at path: String, credentials: GitCredentials = GitCredentials()) async -> CommandResult {
        guard await validSyncTarget(remote: remote, branch: branch, at: path) else {
            return CommandResult(output: "请选择有效的远程仓库和目标分支。 / Select a valid remote and branch.", status: 1)
        }
        return await CommandRunner.run(command: "\(credentials.git) push \(setUpstream ? "--set-upstream " : "")-- \(Shell.quote(remote)) \(Shell.quote("HEAD:refs/heads/" + branch))", cwd: path, environment: credentials.environment)
    }

    static func pull(remote: String, branch: String, strategy: GitPullStrategy, autoStash: Bool = false, at path: String, credentials: GitCredentials = GitCredentials()) async -> CommandResult {
        guard await validSyncTarget(remote: remote, branch: branch, at: path) else {
            return CommandResult(output: "请选择有效的远程仓库和来源分支。 / Select a valid remote and branch.", status: 1)
        }
        return await CommandRunner.run(command: "\(credentials.git) -c core.editor=true pull \(strategy.arguments(autoStash: autoStash)) -- \(Shell.quote(remote)) \(Shell.quote("refs/heads/" + branch))", cwd: path, environment: credentials.environment.merging(["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"]) { _, value in value })
    }

    static func isPushRejectedError(_ output: String) -> Bool {
        let lower = output.lowercased()
        let signals = [
            "non-fast-forward",
            "fetch first",
            "updates were rejected because the remote contains work",
            "updates were rejected because the tip of your current branch is behind",
            "failed to push some refs"
        ]
        guard signals.contains(where: { lower.contains($0) }) else { return false }
        // Do not treat auth/hook/permission failures as a mergeable remote-ahead rejection.
        let nonMergeable = [
            "pre-receive hook declined",
            "hook declined",
            "permission denied",
            "authentication failed",
            "could not read username",
            "returned error: 403",
            "http 403",
            "error: 403"
        ]
        return !nonMergeable.contains(where: { lower.contains($0) })
    }

    static func isAuthenticationError(_ output: String) -> Bool {
        let lower = output.lowercased()
        let signals = [
            "authentication failed",
            "could not read username",
            "could not read password",
            "terminal prompts disabled",
            "permission denied (publickey",
            "http basic: access denied",
            "invalid username or token",
            "returned error: 401",
            "http 401",
            "error: 401",
            "returned error: 403",
            "http 403",
            "error: 403"
        ]
        return signals.contains(where: { lower.contains($0) })
    }

    static func isProtectedBranch(_ branch: String) -> Bool {
        let normalized = branch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["main", "master", "prod", "production"].contains(normalized) { return true }
        return normalized.hasPrefix("release/") || normalized.hasPrefix("hotfix/") || normalized.hasPrefix("prod/")
    }

    static func fetch(remote: String, at path: String, credentials: GitCredentials = GitCredentials()) async -> CommandResult {
        guard await remotes(at: path).contains(where: { $0.name == remote }) else { return CommandResult(output: "请选择有效的远程仓库。 / Select a valid remote.", status: 1) }
        return await CommandRunner.run(command: "\(credentials.git) fetch --prune -- \(Shell.quote(remote))", cwd: path, environment: credentials.environment)
    }

    /// Lists commits that would be pushed from HEAD to `remote/branch` (like IDEA's Push dialog).
    /// When the remote tracking branch does not exist yet, returns up to `limit` commits from HEAD.
    static func outgoingCommits(remote: String, branch: String, at path: String, limit: Int = 50) async -> (commits: [GitCommit], isNewRemoteBranch: Bool) {
        let trimmedBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remote.isEmpty, !trimmedBranch.isEmpty else { return ([], false) }
        let remoteRef = "refs/remotes/\(remote)/\(trimmedBranch)"
        let refExists = await CommandRunner.run(command: "git rev-parse --verify --quiet \(Shell.quote(remoteRef))", cwd: path).status == 0
        let range = refExists ? "\(Shell.quote(remoteRef))..HEAD" : "HEAD"
        let result = await CommandRunner.run(
            command: "git log -n \(limit) --date=iso-strict --format=%H%x1f%s%x1f%an%x1f%ad \(range)",
            cwd: path
        )
        guard result.status == 0 else { return ([], !refExists) }
        let commits = result.output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .compactMap { line -> GitCommit? in
                let parts = line.split(separator: "\u{1f}", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 4 else { return nil }
                return GitCommit(hash: parts[0], subject: parts[1], author: parts[2], date: parts[3])
            }
        return (commits, !refExists)
    }

    static func undoLastCommit(at path: String) async -> (result: CommandResult, restoredMessage: String?) {
        let hasParent = await CommandRunner.run(command: "git rev-parse --verify --quiet HEAD~1", cwd: path).status == 0
        guard hasParent else {
            return (CommandResult(output: "当前提交没有父提交，无法撤回初始提交。 / Cannot undo the initial commit.", status: 1), nil)
        }
        let messageResult = await CommandRunner.run(command: "git log -1 --format=%B HEAD", cwd: path)
        let restored = messageResult.status == 0 ? messageResult.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        let reset = await CommandRunner.run(command: "git reset --soft HEAD~1", cwd: path)
        return (reset, reset.status == 0 ? restored : nil)
    }

    static func prepareIndexForCheckedPaths(_ paths: [String], allChanges: [GitChange], at path: String) async -> CommandResult {
        let checkedSet = Set(paths)
        let toUnstage = allChanges.filter { $0.isStaged && !checkedSet.contains($0.path) }.map(\.path)
        if !toUnstage.isEmpty {
            let quoted = toUnstage.map(Shell.quote).joined(separator: " ")
            let hasHead = await CommandRunner.run(command: "git rev-parse --verify --quiet HEAD", cwd: path).status == 0
            let unstageCmd = hasHead ? "git reset HEAD -- \(quoted)" : "git rm --cached -f -- \(quoted)"
            let unstage = await CommandRunner.run(command: unstageCmd, cwd: path)
            if unstage.status != 0 { return unstage }
        }
        if !paths.isEmpty {
            let quoted = paths.map(Shell.quote).joined(separator: " ")
            let stage = await CommandRunner.run(command: "git add -A -- \(quoted)", cwd: path)
            if stage.status != 0 { return stage }
        }
        return CommandResult(output: "", status: 0)
    }

    static func commitChecked(paths: [String], allChanges: [GitChange], message: String, at path: String) async -> CommandResult {
        guard !paths.isEmpty else {
            return CommandResult(output: "请至少勾选一个要提交的文件。 / Check at least one file to commit.", status: 1)
        }
        let prep = await prepareIndexForCheckedPaths(paths, allChanges: allChanges, at: path)
        if prep.status != 0 { return prep }
        return await CommandRunner.run(command: "git commit -m \(Shell.quote(message))", cwd: path)
    }

    private static func validSyncTarget(remote: String, branch: String, at path: String) async -> Bool {
        guard !remote.isEmpty, !branch.isEmpty, !remote.hasPrefix("-"), !branch.hasPrefix("-") else { return false }
        let names = await remotes(at: path).map(\.name)
        guard names.contains(remote) else { return false }
        return await CommandRunner.run(command: "git check-ref-format \(Shell.quote("refs/heads/" + branch))", cwd: path).status == 0
    }
}

struct GitSyncSheet: View {
    @ObservedObject var model: WorkbenchModel
    let kind: GitSyncKind
    @Environment(\.dismiss) private var dismiss
    @State private var remote = ""
    @State private var branch = ""
    @State private var setUpstream = true
    @AppStorage("git.pull.strategy") private var savedPullStrategy = GitPullStrategy.merge.rawValue
    @AppStorage("git.pull.autoStash") private var autoStash = true
    @State private var strategy: GitPullStrategy = .merge
    @State private var info = GitSyncInfo()
    @State private var remotes: [GitRemote] = []
    @State private var loading = true
    @State private var projectID: UUID?
    @State private var credentials = GitCredentials()
    @State private var failure: String?
    @State private var submitting = false
    @State private var isVisible = true
    @State private var forcePush = false
    @State private var forceSnapshot: GitForcePushSnapshot?
    @State private var forceLoading = false
    @State private var outgoingCommits: [GitCommit] = []
    @State private var outgoingIsNewBranch = false
    @State private var outgoingLoading = false
    @State private var expandedCommitHash: String?
    @State private var expandedCommitFiles: [String: [String]] = [:]
    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }
    private var isPush: Bool { kind == .push }
    private var canSubmit: Bool {
        !loading && !submitting && !model.isGitBusy && !remote.isEmpty && (!forcePush || (!forceLoading && forceSnapshot?.destination.remote == remote && forceSnapshot?.destination.branch == branch.trimmingCharacters(in: .whitespacesAndNewlines))) && (kind == .fetch || ((!isPush || info.hasHead) && !info.branch.isEmpty && !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label(kind == .fetch ? text("获取远程更新", "Fetch updates") : isPush ? text("推送", "Push") : text("拉取更新", "Pull updates"), systemImage: isPush ? "arrow.up.circle" : "arrow.down.circle").font(.title3.bold())
                Spacer()
                Button(text("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if loading { ProgressView().controlSize(.small) }
            else if remotes.isEmpty { Text(text("尚未配置远程仓库，请先在分支菜单中添加远程仓库。", "Add a remote repository from the branch menu first.")).foregroundStyle(.secondary) }
            else if isPush && !info.hasHead { Text(text("先创建一次提交，再进行远程同步。", "Create the first commit before syncing.")).foregroundStyle(.secondary) }
            else if kind != .fetch && info.branch.isEmpty { Text(text("当前处于分离 HEAD 状态，请先创建或切换到一个分支。", "HEAD is detached. Create or switch to a branch first.")).foregroundStyle(.secondary) }
            else {
                LabeledContent(text("当前分支", "Current branch"), value: info.branch)
                LabeledContent(text("上游分支", "Upstream"), value: info.upstream.isEmpty ? text("未设置", "Not set") : info.upstream)
                if let ahead = info.ahead, let behind = info.behind {
                    Text(text("本地领先 \(ahead) 个提交，落后 \(behind) 个提交（基于上次 Fetch）", "Ahead \(ahead), behind \(behind) commits (last fetch)"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Picker(text("远程仓库", "Remote"), selection: $remote) { ForEach(remotes) { Text($0.name).tag($0.name) } }.disabled(submitting)
                if kind != .fetch {
                LabeledContent(isPush ? text("目标分支", "Target branch") : text("来源分支", "Source branch")) {
                    TextField("", text: $branch).textFieldStyle(.roundedBorder).disabled(submitting)
                        .accessibilityLabel(isPush ? text("目标分支", "Target branch") : text("来源分支", "Source branch"))
                }
                if isPush {
                    outgoingCommitsSection
                    Toggle(text("设置为当前分支的上游", "Set as upstream for the current branch"), isOn: $setUpstream).disabled(submitting)
                    Toggle(text("强制推送（带提交校验）", "Force push with lease"), isOn: $forcePush).disabled(submitting)
                    if forcePush {
                        if forceLoading { ProgressView().controlSize(.small) }
                        else if let forceSnapshot {
                            Text(text("推送地址：", "Push URL: ") + forceSnapshot.destination.displayPushURL).font(.caption).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                            if GitService.isProtectedBranch(branch) {
                                Text(text("高危警告：\(remote)/\(branch) 属于受保护的主干/发布分支，强制推送将改写线上仓库历史！", "Danger: \(remote)/\(branch) is a protected main/release branch. Force pushing rewrites remote history!"))
                                    .font(.caption.weight(.semibold)).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                            }
                            Text(text("将用本地 \(forceSnapshot.sourceHash.prefix(8)) 改写 \(remote)/\(branch) 的历史，预期远程提交为 \(forceSnapshot.destination.hash.prefix(8))。这会影响其他协作者；远程有更新时会拒绝推送。", "Rewrites \(remote)/\(branch) with local \(forceSnapshot.sourceHash.prefix(8)), expecting remote \(forceSnapshot.destination.hash.prefix(8)). This affects collaborators. Refused if the remote changed."))
                                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text(text("无法读取目标分支快照。请先 Fetch；首次推送请关闭强制推送。多个推送地址需分别处理。", "Cannot read the target snapshot. Fetch first; use a normal push for new branches. Multiple push URLs must be handled separately."))
                                .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } else {
                    Picker(text("更新方式", "Update strategy"), selection: $strategy) {
                        Text(text("合并", "Merge")).tag(GitPullStrategy.merge)
                        Text(text("变基", "Rebase")).tag(GitPullStrategy.rebase)
                        Text(text("仅快进", "Fast-forward only")).tag(GitPullStrategy.fastForward)
                    }.pickerStyle(.segmented).disabled(submitting)
                    .onChange(of: strategy) { newValue in savedPullStrategy = newValue.rawValue }
                    Text(strategy == .fastForward ? text("有分叉时停止，由你选择合并或变基。", "Stops on diverged history so you can choose merge or rebase.") : strategy == .merge ? text("保留本地提交，必要时创建合并提交（IDEA 默认策略）。", "Preserves local commits and creates a merge commit when needed (IDEA default).") : text("将本地提交重放在远程提交之后，提交哈希会改变。", "Replays local commits on the remote history; commit hashes change."))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Toggle(text("自动暂存本地修改并在拉取后恢复（Smart Stash）", "Auto-stash local changes before pull and restore after"), isOn: $autoStash)
                        .font(.system(size: 12))
                        .disabled(submitting)
                }
                }
                GitCredentialsFields(language: model.language, credentials: $credentials).disabled(submitting)
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.orange).lineLimit(6).textSelection(.enabled) }
            HStack {
                if submitting { ProgressView().controlSize(.small) }
                Spacer()
                Button(text("取消", "Cancel")) { dismiss() }
                Button(kind == .fetch ? "Fetch" : isPush ? (forcePush ? text("强制推送", "Force push") : text("推送", "Push")) : text("拉取", "Pull")) {
                    guard model.selectedProjectID == projectID else { return }
                    let targetBranch = branch.trimmingCharacters(in: .whitespacesAndNewlines)
                    if isPush && forcePush {
                        let alert = NSAlert()
                        alert.alertStyle = .critical
                        alert.messageText = GitService.isProtectedBranch(targetBranch)
                            ? text("高危确认：强制推送到受保护分支 \(remote)/\(targetBranch)？", "Danger: Force push to protected branch \(remote)/\(targetBranch)?")
                            : text("确认强制推送到 \(remote)/\(targetBranch)？", "Confirm force push to \(remote)/\(targetBranch)?")
                        alert.informativeText = text(
                            "强制推送将使用 --force-with-lease 改写线上分支历史，可能影响其他协作者。确定继续吗？",
                            "Force push (--force-with-lease) will rewrite remote branch history and may affect collaborators. Continue?"
                        )
                        alert.addButton(withTitle: text("取消", "Cancel"))
                        alert.addButton(withTitle: text("确认强制推送", "Force Push"))
                        guard alert.runModal() == .alertSecondButtonReturn else { return }
                    }
                    let activeCredentials = credentials
                    submitting = true; failure = nil
                    model.syncGit(kind, remote: remote, branch: targetBranch, setUpstream: setUpstream, strategy: strategy, autoStash: autoStash, credentials: activeCredentials, forceSnapshot: forcePush ? forceSnapshot : nil) { result in
                        guard isVisible else { return }
                        submitting = false
                        credentials.secret = ""
                        if result.status == 0 {
                            dismiss()
                        } else if kind == .pull, model.gitChanges.contains(where: \.isConflicted) {
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 180_000_000)
                                model.showConflictListSheet = true
                            }
                        } else if isPush, !forcePush, GitService.isPushRejectedError(result.output) {
                            let rejected = GitPushRejectedContext(
                                remote: remote,
                                branch: targetBranch,
                                setUpstream: setUpstream,
                                credentials: activeCredentials,
                                rawOutput: result.output
                            )
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 180_000_000)
                                model.pushRejectedContext = rejected
                            }
                        } else {
                            failure = result.output
                        }
                    }
                }.buttonStyle(.borderedProminent).disabled(!canSubmit).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(minWidth: 520, idealWidth: 600, maxWidth: .infinity,
               minHeight: 360, idealHeight: 520, maxHeight: .infinity,
               alignment: .topLeading)
        .resizableSheet(minimumWidth: 520, minimumHeight: 360, language: model.language)
        .task(id: "\(isPush)-\(remote)-\(branch)") {
            guard isPush, !remote.isEmpty, !branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let project = model.selectedProject else {
                outgoingCommits = []; outgoingIsNewBranch = false; outgoingLoading = false
                return
            }
            outgoingLoading = true
            let result = await GitService.outgoingCommits(remote: remote, branch: branch, at: project.path)
            guard !Task.isCancelled else { return }
            outgoingCommits = result.commits
            outgoingIsNewBranch = result.isNewRemoteBranch
            outgoingLoading = false
        }
        .task(id: "\(forcePush)-\(remote)-\(branch)") {
            forceSnapshot = nil; forceLoading = false
            guard forcePush, isPush, let project = model.selectedProject else { return }
            forceLoading = true
            let value = await GitService.forcePushSnapshot(remote: remote, branch: branch.trimmingCharacters(in: .whitespacesAndNewlines), at: project.path)
            guard !Task.isCancelled else { return }
            forceSnapshot = value; forceLoading = false
        }
        .task {
            if let restored = GitPullStrategy(rawValue: savedPullStrategy) {
                strategy = restored
            }
            guard let project = model.selectedProject else { return }
            projectID = project.id
            info = await GitService.syncInfo(at: project.path)
            remotes = await GitService.remotes(at: project.path)
            remote = remotes.contains(where: { $0.name == info.remote }) ? info.remote : remotes.first?.name ?? ""
            branch = info.remoteBranch.isEmpty ? info.branch : info.remoteBranch
            setUpstream = info.upstream.isEmpty
            loading = false
        }
        .onDisappear { isVisible = false; credentials = GitCredentials() }
        .onChange(of: forcePush) { _ in failure = nil }
        .onChange(of: remote) { _ in failure = nil }
        .onChange(of: branch) { _ in failure = nil }
        .onChange(of: model.selectedProjectID) { _ in dismiss() }
    }

    @ViewBuilder
    private var outgoingCommitsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(text("待推送提交", "Outgoing commits"))
                    .font(.system(size: 11, weight: .semibold))
                if outgoingLoading {
                    ProgressView().controlSize(.mini)
                } else {
                    Text("\(outgoingCommits.count)")
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06), in: Capsule())
                }
                if outgoingIsNewBranch {
                    Text(text("新远程分支", "New remote branch"))
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor)
                }
                Spacer()
            }

            if !outgoingLoading && outgoingCommits.isEmpty {
                Text(text("本地没有领先于 \(remote)/\(branch) 的新提交。", "No outgoing commits ahead of \(remote)/\(branch)."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else if !outgoingCommits.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(outgoingCommits) { commit in
                            let expanded = expandedCommitHash == commit.hash
                            VStack(alignment: .leading, spacing: 4) {
                                Button {
                                    toggleExpandedCommit(commit.hash)
                                } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 10)
                                        Text(String(commit.hash.prefix(7)))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                        Text(commit.subject)
                                            .font(.system(size: 11, weight: .medium))
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Spacer(minLength: 6)
                                        Text(commit.author)
                                            .font(.system(size: 10))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Text(GitDateFormatter.compact(commit.date, language: model.language))
                                            .font(.system(size: 10))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                            .help(GitDateFormatter.full(commit.date))
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .workbenchRowHover(selected: expanded)
                                }
                                .buttonStyle(.plain)

                                if expanded {
                                    let files = expandedCommitFiles[commit.hash] ?? []
                                    VStack(alignment: .leading, spacing: 2) {
                                        if files.isEmpty {
                                            Text(text("正在读取变更文件…", "Loading changed files…"))
                                                .font(.system(size: 10))
                                                .foregroundStyle(.tertiary)
                                        } else {
                                            ForEach(files, id: \.self) { file in
                                                HStack(spacing: 6) {
                                                    Image(systemName: "doc.text")
                                                        .font(.system(size: 9.5))
                                                        .foregroundStyle(.secondary)
                                                    Text(file)
                                                        .font(.system(size: 10.5, design: .monospaced))
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                        .truncationMode(.middle)
                                                }
                                            }
                                        }
                                    }
                                    .padding(.leading, 26)
                                    .padding(.trailing, 8)
                                    .padding(.bottom, 6)
                                }
                            }
                        }
                    }
                    .padding(4)
                }
                .frame(minHeight: 96, maxHeight: 170)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
                )
            }
        }
    }

    private func toggleExpandedCommit(_ hash: String) {
        if expandedCommitHash == hash {
            expandedCommitHash = nil
            return
        }
        expandedCommitHash = hash
        guard expandedCommitFiles[hash] == nil, let project = model.selectedProject else { return }
        Task {
            let files = await GitService.commitFiles(hash, at: project.path)
            guard !Task.isCancelled else { return }
            expandedCommitFiles[hash] = files
        }
    }
}

/// IDEA-style "Push Rejected" dialog: offers one-click Merge or Rebase
/// followed by an automatic retry of the push, or opens the Conflicts dialog
/// if the merge/rebase hits conflicts.
struct GitPushRejectedSheet: View {
    @ObservedObject var model: WorkbenchModel
    let context: GitPushRejectedContext
    @Environment(\.dismiss) private var dismiss
    @State private var busy = false
    @State private var statusText: String?
    @State private var failure: String?
    @State private var showDetails = false

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(text("推送被拒绝", "Push Rejected"))
                        .font(.system(size: 15, weight: .semibold))
                    Text("\(context.remote)/\(context.branch)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Text(text(
                "远程分支 \(context.remote)/\(context.branch) 包含本地尚未拉取的提交。请先合并或变基远程更新；若无冲突将自动继续推送，若有冲突将自动弹出冲突解决列表。",
                "Push to \(context.remote)/\(context.branch) was rejected because the remote contains new commits. Merge or rebase first; if clean, CodeFlight will push automatically, or open the Conflicts dialog."
            ))
            .font(.system(size: 12))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)

            FullRowDisclosure(isExpanded: $showDetails, title: text("查看 Git 原始输出", "Show Git output")) {
                ScrollView {
                    Text(context.rawOutput)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(maxHeight: 110)
                .background(WorkbenchChrome.editor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(WorkbenchChrome.paneBorder, lineWidth: 0.5)
                )
                .padding(.top, 4)
            }
            .foregroundStyle(.secondary)

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(5)
                    .textSelection(.enabled)
            }

            Divider()

            HStack(spacing: 10) {
                if busy {
                    ProgressView().controlSize(.small)
                    if let statusText {
                        Text(statusText).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(text("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(busy)
                Button(text("变基并推送", "Rebase")) {
                    performUpdateAndPush(strategy: .rebase)
                }
                .disabled(busy || model.isGitBusy)
                Button(text("合并并推送", "Merge")) {
                    performUpdateAndPush(strategy: .merge)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(busy || model.isGitBusy)
            }
        }
        .padding(20)
        .frame(width: 500)
        .onChange(of: model.selectedProjectID) { _ in dismiss() }
    }

    private func performUpdateAndPush(strategy: GitPullStrategy) {
        busy = true
        failure = nil
        statusText = strategy == .merge
            ? text("正在合并远程更新…", "Merging remote changes…")
            : text("正在变基远程更新…", "Rebasing onto remote changes…")
        model.syncGit(
            .pull,
            remote: context.remote,
            branch: context.branch,
            setUpstream: context.setUpstream,
            strategy: strategy,
            autoStash: true,
            credentials: context.credentials
        ) { pullResult in
            if pullResult.status != 0 {
                busy = false
                statusText = nil
                if model.gitChanges.contains(where: \.isConflicted) {
                    model.pendingPushAfterConflict = context
                    dismiss()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 180_000_000)
                        model.showConflictListSheet = true
                    }
                } else {
                    failure = pullResult.output
                }
                return
            }
            statusText = text("更新完成，正在重新推送…", "Updated; retrying push…")
            model.syncGit(
                .push,
                remote: context.remote,
                branch: context.branch,
                setUpstream: context.setUpstream,
                strategy: strategy,
                autoStash: false,
                credentials: context.credentials
            ) { pushResult in
                busy = false
                statusText = nil
                if pushResult.status == 0 {
                    dismiss()
                } else {
                    failure = pushResult.output
                }
            }
        }
    }
}
