import Foundation
import Network
import AppKit

/// Ultra-lightweight local MCP (Model Context Protocol) JSON-RPC 2.0 HTTP server
/// bound strictly to `127.0.0.1` loopback with Bearer token authentication.
/// Lets Codex, Claude Code, Antigravity, and other MCP clients read live run logs,
/// inspect workspace/Git state, restart dev servers, navigate files, and trigger
/// user-confirmed Push dialogs — while permanently blocking silent pushes, force pushes,
/// hard resets, rollbacks, and credential reads.
@MainActor
final class CodeFlightMCPServer: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var activePort: Int = 47832
    @Published private(set) var lastError: String?

    private weak var model: WorkbenchModel?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "com.codeflight.mcp.server", qos: .userInitiated)
    private var authToken: String = ""
    private var allowLocalGit: Bool = true
    private var confirmLocalGitWrites: Bool = true
    private var allowTerminalRead: Bool = false
    /// Injectable in tests to verify Allow/Deny confirmation behavior without UI modal blocking.
    var confirmationHandler: (@MainActor (String, String) async -> Bool)?

    func attach(model: WorkbenchModel) {
        self.model = model
    }

    private var lastSyncedSkillPort: Int?

    func apply(config: AIConfiguration) {
        authToken = config.mcpAuthToken
        allowLocalGit = config.mcpAllowLocalGit
        confirmLocalGitWrites = config.mcpConfirmLocalGitWrites
        allowTerminalRead = config.mcpAllowTerminalRead
        if !config.mcpEnabled {
            stop()
            return
        }
        // Sync ~/.agents/skills/codeflight/SKILL.md when MCP starts, port changes,
        // or the on-disk file is missing/outdated compared to this version's template.
        if lastSyncedSkillPort != config.mcpPort || !FileManager.default.fileExists(atPath: CodeFlightSkillInstaller.defaultSkillURL.path) {
            if CodeFlightSkillInstaller.syncSkillIfNeeded(port: config.mcpPort) {
                lastSyncedSkillPort = config.mcpPort
            }
        }
        if isRunning && activePort == config.mcpPort {
            return
        }
        stop()
        start(port: config.mcpPort)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    private func start(port: Int) {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            lastError = "Invalid MCP port: \(port)"
            return
        }
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        do {
            let newListener = try NWListener(using: params)
            newListener.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.isRunning = true
                        self.activePort = port
                        self.lastError = nil
                    case .failed(let error):
                        self.isRunning = false
                        self.lastError = error.localizedDescription
                        DiagnosticLogger.shared.logError(category: "mcp", message: "MCP listener failed: \(error.localizedDescription)")
                    case .cancelled:
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            newListener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            newListener.start(queue: queue)
            listener = newListener
        } catch {
            lastError = error.localizedDescription
            isRunning = false
        }
    }

    nonisolated private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        let idleTask = Task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
        receiveHTTPRequest(on: connection, buffer: Data(), idleTask: idleTask)
    }

    nonisolated private func receiveHTTPRequest(on connection: NWConnection, buffer: Data, idleTask: Task<Void, Never>) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { idleTask.cancel(); connection.cancel(); return }
            if error != nil { idleTask.cancel(); connection.cancel(); return }
            var accumulated = buffer
            if let data { accumulated.append(data) }
            if accumulated.count > 2 * 1024 * 1024 {
                idleTask.cancel()
                self.sendHTTPResponse(connection: connection, status: "413 Payload Too Large", body: Data("{\"error\":\"Payload too large\"}".utf8))
                return
            }
            if let parsed = Self.parseHTTPRequest(accumulated) {
                idleTask.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { connection.cancel(); return }
                    let response = await self.processHTTPRequest(parsed)
                    self.sendHTTPResponse(connection: connection, status: response.status, body: response.body)
                }
            } else if isComplete {
                idleTask.cancel()
                connection.cancel()
            } else {
                self.receiveHTTPRequest(on: connection, buffer: accumulated, idleTask: idleTask)
            }
        }
    }

    nonisolated private func sendHTTPResponse(connection: NWConnection, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        connection.send(content: payload, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    struct ParsedHTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    nonisolated static func parseHTTPRequest(_ data: Data) -> ParsedHTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: separator) else { return nil }
        guard let headerText = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }
        let bodyStart = headerEnd.upperBound
        let rawContentLength = headers["content-length"] ?? "0"
        guard let contentLength = Int(rawContentLength), contentLength >= 0, contentLength <= 2 * 1024 * 1024 else {
            return nil
        }
        guard data.count - bodyStart >= contentLength else { return nil }
        let body = data[bodyStart..<(bodyStart + contentLength)]
        return ParsedHTTPRequest(method: method, path: path, headers: headers, body: Data(body))
    }

    // MARK: - JSON-RPC 2.0 / MCP Dispatch

    private func processHTTPRequest(_ request: ParsedHTTPRequest) async -> (status: String, body: Data) {
        let normalizedPath = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        if request.method == "GET" && normalizedPath == "/health" {
            let body = Data("{\"status\":\"ok\",\"server\":\"CodeFlight-MCP\"}".utf8)
            return ("200 OK", body)
        }
        guard request.method == "POST" else {
            return ("405 Method Not Allowed", Data("{\"error\":\"Use POST /mcp\"}".utf8))
        }
        guard normalizedPath == "/mcp" || normalizedPath == "/" else {
            return ("404 Not Found", Data("{\"error\":\"Endpoint not found; use POST /mcp\"}".utf8))
        }
        let expectedAuth = "Bearer \(authToken)"
        guard !authToken.isEmpty, request.headers["authorization"] == expectedAuth else {
            return ("401 Unauthorized", Data("{\"error\":\"Invalid or missing Bearer token\"}".utf8))
        }
        let rpcResponse = await handleJSONRPC(body: request.body)
        return ("200 OK", rpcResponse)
    }

    /// Directly testable JSON-RPC handler (bypasses socket layer in unit tests).
    func handleJSONRPC(body: Data) async -> Data {
        guard let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let method = obj["method"] as? String else {
            return encodeJSON(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Invalid JSON-RPC request"]])
        }
        let id: Any = obj["id"] ?? NSNull()
        let params = obj["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "protocolVersion": "2024-11-05",
                    "capabilities": ["tools": ["listChanged": false]],
                    "serverInfo": ["name": "CodeFlight", "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.8.0"],
                    "instructions": "CodeFlight local MCP server. Prefer list_running_tasks and get_run_logs to inspect already-running services instead of spawning duplicate servers. Call get_latest_ai_findings to pull issues scanned by CodeFlight's built-in AI. Note: Sensitive or state-changing actions invoked through CodeFlight MCP (such as open_push_dialog and local Git write operations) display a confirmation dialog in CodeFlight waiting for user approval; if the user denies, respect the decision immediately and do NOT retry."
                ]
            ])
        case "notifications/initialized", "ping":
            return encodeJSON(["jsonrpc": "2.0", "id": id, "result": [:]])
        case "tools/list":
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "result": ["tools": availableTools()]
            ])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return encodeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Missing tool name"]])
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            let toolResult = await executeTool(name: name, arguments: args)
            return encodeJSON([
                "jsonrpc": "2.0",
                "id": id,
                "result": [
                    "content": [["type": "text", "text": toolResult.text]],
                    "isError": toolResult.isError
                ]
            ])
        default:
            return encodeJSON(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    // MARK: - Tool Catalog (Tiered Safety Model)

    func availableTools() -> [[String: Any]] {
        let projectProps: [String: Any] = [
            "project_name": ["type": "string", "description": "Optional open project name (defaults to active project; works across detached windows)"],
            "project_path": ["type": "string", "description": "Optional open project absolute path"]
        ]
        func withProject(_ extra: [String: Any] = [:]) -> [String: Any] {
            projectProps.merging(extra) { _, new in new }
        }

        var tools: [[String: Any]] = [
            // Tier 1: Workspace & Editor Context (Read-Only)
            toolDef("list_projects", "List all open projects in CodeFlight across all windows and indicate the active project."),
            toolDef("get_active_context", "Get the active (or specified) project, open file path, open tabs, current Git branch, and conflict state.", properties: withProject()),
            toolDef("search_project_text", "Search text or regex across files in the active or specified project.", properties: withProject([
                "query": ["type": "string", "description": "Text or regex pattern to search"],
                "fileGlob": ["type": "string", "description": "Optional file mask like *.vue, *.go"],
                "isRegex": ["type": "boolean", "description": "Treat query as regex"]
            ]), required: ["query"]),

            // Tier 1: Run Configurations & Live Logs
            toolDef("list_run_configurations", "List all saved/detected run configurations (e.g. dev, build, Spring Boot) for the active or specified project.", properties: withProject()),
            toolDef("list_running_tasks", "List currently running or recently finished tasks/processes, exit codes, and detected localhost ports.", properties: withProject()),
            toolDef("get_run_logs", "Read live log output from a running or recent process in CodeFlight.", properties: withProject([
                "taskName": ["type": "string", "description": "Optional task name (defaults to selected/latest task)"],
                "tailLines": ["type": "integer", "description": "Number of trailing lines to return (default 120)"],
                "filter": ["type": "string", "description": "Optional case-insensitive line filter"]
            ])),
            toolDef("start_run_configuration", "Start a named run configuration in CodeFlight.", properties: withProject([
                "name": ["type": "string", "description": "Name of the run configuration (e.g. dev)"]
            ]), required: ["name"]),
            toolDef("restart_running_task", "Restart the selected or named run configuration.", properties: withProject([
                "name": ["type": "string", "description": "Optional run configuration name"]
            ])),
            toolDef("stop_running_task", "Stop a running process by name (or stop the selected task).", properties: withProject([
                "name": ["type": "string", "description": "Optional task name"]
            ])),

            // Tier 1: Read-Only Git & Diagnostics
            toolDef("get_git_status", "Get current branch, ahead/behind counts, active merge/rebase state, and changed/conflicted files.", properties: withProject()),
            toolDef("get_git_diff", "Get Git diff for a specific file or the whole working tree.", properties: withProject([
                "path": ["type": "string", "description": "Optional relative file path"],
                "staged": ["type": "boolean", "description": "Read staged diff instead of unstaged diff"]
            ])),
            toolDef("get_git_log", "Get recent Git commits for the active or specified project.", properties: withProject([
                "limit": ["type": "integer", "description": "Number of commits (default 20, max 100)"]
            ])),
            toolDef("get_git_branches", "List local and remote Git branches.", properties: withProject()),
            toolDef("get_diagnostic_logs", "Read recent redacted CodeFlight local diagnostic logs.", properties: [
                "maxLines": ["type": "integer", "description": "Number of lines (default 50)"]
            ]),
            toolDef("get_latest_ai_findings", "Fetch the latest unresolved issues scanned by CodeFlight's built-in AI code review and run-log diagnosis (file:line, severity, details) so you can fix them.", properties: withProject([
                "include_resolved": ["type": "boolean", "description": "Include issues the user marked resolved/ignored (default false)"]
            ])),

            // Tier 1: Safe UI Navigation + User-Confirmed Push Dialog
            toolDef("open_file", "Open a file in CodeFlight and optionally jump to a specific line and column.", properties: withProject([
                "path": ["type": "string", "description": "Absolute or project-relative file path"],
                "line": ["type": "integer", "description": "1-based line number"],
                "column": ["type": "integer", "description": "Optional 1-based column number"]
            ]), required: ["path"]),
            toolDef("open_diff", "Open the diff or 3-way conflict view for a changed file in CodeFlight.", properties: withProject([
                "path": ["type": "string", "description": "Relative path of the changed file"]
            ]), required: ["path"]),
            toolDef("open_push_dialog", "Bring CodeFlight to front and open the Push confirmation dialog so the human user can review outgoing commits and confirm push (NEVER pushes silently).", properties: withProject())
        ]

        if allowTerminalRead {
            tools.append(toolDef("get_terminal_sessions", "List active terminal sessions for the active or specified project.", properties: withProject()))
            tools.append(toolDef("get_terminal_output", "Read recent redacted text output from an interactive terminal session in CodeFlight.", properties: withProject([
                "sessionTitle": ["type": "string", "description": "Optional terminal session title (defaults to active/latest session)"],
                "tailLines": ["type": "integer", "description": "Number of trailing lines (default 100, max 300)"]
            ])))
        }

        if allowLocalGit {
            // Tier 2: Reversible Local Git Operations ONLY (never push, never reset --hard, never discard)
            tools.append(contentsOf: [
                toolDef("git_fetch", "Fetch remote updates (read-only metadata sync, does not modify working tree).", properties: withProject()),
                toolDef("git_stage", "Stage one or more relative file paths.", properties: withProject([
                    "paths": ["type": "array", "items": ["type": "string"], "description": "Relative paths to stage"]
                ]), required: ["paths"]),
                toolDef("git_unstage", "Unstage one or more relative file paths.", properties: withProject([
                    "paths": ["type": "array", "items": ["type": "string"], "description": "Relative paths to unstage"]
                ]), required: ["paths"]),
                toolDef("git_commit", "Create a local Git commit with the given message (uses currently staged files, or stages provided paths first).", properties: withProject([
                    "message": ["type": "string", "description": "Commit message"],
                    "paths": ["type": "array", "items": ["type": "string"], "description": "Optional relative paths to commit"]
                ]), required: ["message"]),
                toolDef("git_checkout", "Switch to an existing local Git branch.", properties: withProject([
                    "branch": ["type": "string", "description": "Local branch name"]
                ]), required: ["branch"]),
                toolDef("git_create_branch", "Create and optionally checkout a new local Git branch.", properties: withProject([
                    "name": ["type": "string", "description": "New branch name"],
                    "checkout": ["type": "boolean", "description": "Checkout immediately (default true)"]
                ]), required: ["name"]),
                toolDef("git_stash", "Stash local uncommitted changes safely.", properties: withProject([
                    "message": ["type": "string", "description": "Optional stash description"]
                ])),
                toolDef("git_pull", "Pull updates from upstream using Merge + Smart Stash. If conflicts occur, opens CodeFlight's Conflicts dialog.", properties: withProject())
            ])
        }

        return tools
    }

    /// Resolves `(WorkbenchModel, Project)` across primary and all detached windows.
    /// Supports optional `project_path` or `project_name` arguments; defaults to the active project.
    private func resolveTarget(arguments: [String: Any], fallback: WorkbenchModel) -> (model: WorkbenchModel, project: Project)? {
        let requestedPath = (arguments["project_path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let requestedName = (arguments["project_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        var candidates: [(project: Project, isActiveWindow: Bool, model: WorkbenchModel)] = ProjectWindowManager.shared.allOpenProjects
        if candidates.isEmpty {
            candidates = fallback.projects.map { ($0, $0.id == fallback.selectedProjectID, fallback) }
        }

        if !requestedPath.isEmpty {
            let norm = URL(fileURLWithPath: requestedPath).standardizedFileURL.path
            if let hit = candidates.first(where: { URL(fileURLWithPath: $0.project.path).standardizedFileURL.path == norm }) {
                return (hit.model, hit.project)
            }
            return nil
        }

        if !requestedName.isEmpty {
            if let exact = candidates.first(where: { $0.project.name.localizedCaseInsensitiveCompare(requestedName) == .orderedSame }) {
                return (exact.model, exact.project)
            }
            if let partial = candidates.first(where: { $0.project.name.localizedCaseInsensitiveContains(requestedName) }) {
                return (partial.model, partial.project)
            }
            return nil
        }

        if let active = candidates.first(where: { $0.isActiveWindow }) {
            return (active.model, active.project)
        }
        if let project = fallback.selectedProject {
            return (fallback, project)
        }
        if let first = candidates.first {
            return (first.model, first.project)
        }
        return nil
    }

    // MARK: - Tool Execution

    private func executeTool(name: String, arguments: [String: Any]) async -> (text: String, isError: Bool) {
        guard let model else { return ("CodeFlight model is unavailable.", true) }

        // Hard blocklist defense-in-depth (even if a client tries calling a forbidden name directly)
        let forbidden: Set<String> = ["git_push", "git_force_push", "git_reset_hard", "git_discard", "git_rollback", "git_delete_remote_branch", "get_api_key"]
        if forbidden.contains(name) {
            return ("Operation '\(name)' is permanently blocked by CodeFlight safety policy. Use 'open_push_dialog' to prompt the user for confirmation.", true)
        }

        switch name {
        case "list_projects":
            let all = ProjectWindowManager.shared.allOpenProjects
            let list: [[String: Any]]
            if !all.isEmpty {
                list = all.map { entry in
                    [
                        "name": entry.project.name,
                        "path": entry.project.path,
                        "active": entry.isActiveWindow,
                        "isRunning": entry.project.isRunning
                    ] as [String: Any]
                }
            } else {
                list = model.projects.map { p in
                    [
                        "name": p.name,
                        "path": p.path,
                        "active": p.id == model.selectedProjectID,
                        "isRunning": p.isRunning
                    ] as [String: Any]
                }
            }
            return (prettyJSON(["projects": list]), false)

        case "get_active_context":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let m = target.model
            let project = target.project
            let ctx: [String: Any] = [
                "projectName": project.name,
                "projectPath": project.path,
                "selectedFile": m.selectedFile,
                "openFiles": m.openFiles,
                "gitBranch": m.gitBranch,
                "isGitRepository": m.isGitRepository,
                "gitOperationState": m.gitOperationState?.rawValue ?? "none",
                "conflictedCount": m.gitChanges.filter(\.isConflicted).count,
                "changedCount": m.gitChanges.count
            ]
            return (prettyJSON(ctx), false)

        case "search_project_text":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            guard let query = arguments["query"] as? String, !query.isEmpty else { return ("Missing 'query'.", true) }
            let glob = (arguments["fileGlob"] as? String) ?? ""
            let isRegex = (arguments["isRegex"] as? Bool) ?? false
            let matches = await ProjectTextSearchService.search(query: query, in: target.project.path, isRegex: isRegex, fileGlob: glob, limit: 80)
            let rows = matches.map { ["file": $0.relativePath, "line": $0.line, "column": $0.column, "snippet": $0.snippet] as [String: Any] }
            return (prettyJSON(["project": target.project.name, "count": rows.count, "matches": rows]), false)

        case "list_run_configurations":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let configs = target.project.runConfigurations.map {
                ["name": $0.name, "command": $0.command, "workingDirectory": $0.workingDirectory] as [String: Any]
            }
            return (prettyJSON(["project": target.project.name, "configurations": configs]), false)

        case "list_running_tasks":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let tasks = target.model.runningTasks[target.project.id, default: []].map { t in
                let liveOutput = target.model.runLogStore.output(for: t)
                let ports = RunningServicePortDetector.detectPorts(in: liveOutput)
                let primaryURL = RunningServicePortDetector.primaryURL(in: liveOutput)?.absoluteString ?? ""
                return [
                    "name": t.displayName,
                    "command": t.command,
                    "isRunning": t.isRunning,
                    "exitCode": t.exitCode as Any,
                    "detectedPorts": ports,
                    "primaryURL": primaryURL
                ] as [String: Any]
            }
            return (prettyJSON(["project": target.project.name, "tasks": tasks]), false)

        case "get_run_logs":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let tasks = target.model.runningTasks[target.project.id, default: []]
            let targetName = (arguments["taskName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let task: RunningTask?
            if !targetName.isEmpty {
                task = tasks.last(where: { $0.displayName.localizedCaseInsensitiveContains(targetName) || $0.command.localizedCaseInsensitiveContains(targetName) })
            } else {
                task = target.model.selectedTaskIDs[target.project.id].flatMap { id in tasks.first(where: { $0.id == id }) } ?? tasks.last
            }
            guard let task else { return ("No matching running/recent task found.", true) }
            let tailLines = min(max(1, (arguments["tailLines"] as? Int) ?? 120), 500)
            let filter = (arguments["filter"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let liveOutput = target.model.runLogStore.output(for: task)
            var lines = liveOutput.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if !filter.isEmpty {
                lines = lines.filter { $0.localizedCaseInsensitiveContains(filter) }
            }
            let tail = Array(lines.suffix(tailLines)).joined(separator: "\n")
            let ports = RunningServicePortDetector.detectPorts(in: liveOutput)
            return (prettyJSON([
                "project": target.project.name,
                "task": task.displayName,
                "isRunning": task.isRunning,
                "exitCode": task.exitCode as Any,
                "detectedPorts": ports,
                "logs": GitDiagnosticRedactor.redact(tail)
            ]), false)

        case "start_run_configuration":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            guard let name = arguments["name"] as? String, !name.isEmpty else { return ("Missing 'name'.", true) }
            guard let config = target.project.runConfigurations.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
                return ("Run configuration '\(name)' not found in project '\(target.project.name)'.", true)
            }
            target.model.runCommand(command: config.command, workingDirectory: config.workingDirectory, environment: config.environment, projectID: target.project.id, configurationID: config.id, name: config.name)
            return ("Started run configuration '\(config.name)' in project '\(target.project.name)'.", false)

        case "restart_running_task":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            if let name = arguments["name"] as? String, !name.isEmpty,
               let config = target.project.runConfigurations.first(where: { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }) {
                if let existing = target.model.runningTasks[target.project.id, default: []].last(where: { $0.configurationID == config.id }) {
                    target.model.rerunTask(existing.id, projectID: target.project.id)
                } else {
                    target.model.runCommand(command: config.command, workingDirectory: config.workingDirectory, environment: config.environment, projectID: target.project.id, configurationID: config.id, name: config.name)
                }
                return ("Triggered restart for '\(config.name)' in project '\(target.project.name)'.", false)
            }
            if let existing = target.model.runningTasks[target.project.id, default: []].last {
                target.model.rerunTask(existing.id, projectID: target.project.id)
                return ("Triggered restart for '\(existing.displayName)' in project '\(target.project.name)'.", false)
            }
            target.model.runCommand(projectID: target.project.id)
            return ("Triggered restart in project '\(target.project.name)'.", false)

        case "stop_running_task":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let tasks = target.model.runningTasks[target.project.id, default: []].filter(\.isRunning)
            if let name = arguments["name"] as? String, !name.isEmpty,
               let task = tasks.first(where: { $0.displayName.localizedCaseInsensitiveContains(name) }) {
                target.model.stopTask(task.id, projectID: target.project.id)
                return ("Stopping task '\(task.displayName)' in project '\(target.project.name)'.", false)
            } else if let task = tasks.last {
                target.model.stopTask(task.id, projectID: target.project.id)
                return ("Stopping task '\(task.displayName)' in project '\(target.project.name)'.", false)
            }
            return ("No running task to stop in project '\(target.project.name)'.", false)

        case "get_git_status":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let m = target.model
            let project = target.project
            if m.selectedProjectID == project.id {
                await m.refreshGitStatus(project)
                let changes = m.gitChanges.map { ["path": $0.path, "state": $0.state, "staged": $0.isStaged, "conflicted": $0.isConflicted] as [String: Any] }
                return (prettyJSON([
                    "project": project.name,
                    "branch": m.gitBranch,
                    "ahead": m.gitTracking?.ahead ?? 0,
                    "behind": m.gitTracking?.behind ?? 0,
                    "operationState": m.gitOperationState?.rawValue ?? "none",
                    "changes": changes
                ]), false)
            } else {
                let status = await GitService.status(at: project.path)
                let opState = await GitService.operationState(at: project.path)
                let changes = status.changes.map { ["path": $0.path, "state": $0.state, "staged": $0.isStaged, "conflicted": $0.isConflicted] as [String: Any] }
                return (prettyJSON([
                    "project": project.name,
                    "branch": status.branch,
                    "ahead": status.tracking.ahead ?? 0,
                    "behind": status.tracking.behind ?? 0,
                    "operationState": opState?.rawValue ?? "none",
                    "changes": changes
                ]), false)
            }

        case "get_git_diff":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let staged = (arguments["staged"] as? Bool) ?? false
            if let path = arguments["path"] as? String, !path.isEmpty {
                let diff = await GitService.diff(path, at: target.project.path, staged: staged)
                return (GitDiagnosticRedactor.redact(String(diff.prefix(24_000))), false)
            } else {
                let cmd = staged ? "git --no-pager diff --cached" : "git --no-pager diff"
                let res = await CommandRunner.run(command: cmd, cwd: target.project.path, outputLimit: 256 * 1024)
                return (GitDiagnosticRedactor.redact(String(res.output.prefix(24_000))), false)
            }

        case "get_git_log":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let limit = min(max(1, (arguments["limit"] as? Int) ?? 20), 100)
            let commits = await GitService.commits(at: target.project.path, limit: limit)
            let rows = commits.map { ["hash": String($0.hash.prefix(8)), "subject": $0.subject, "author": $0.author, "date": $0.date] as [String: Any] }
            return (prettyJSON(["project": target.project.name, "commits": rows]), false)

        case "get_git_branches":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let status = await GitService.status(at: target.project.path)
            let local = await GitService.branches(at: target.project.path)
            let remote = await GitService.remoteBranches(at: target.project.path)
            return (prettyJSON(["project": target.project.name, "current": status.branch, "local": local, "remote": remote]), false)

        case "get_diagnostic_logs":
            let maxLines = min(max(1, (arguments["maxLines"] as? Int) ?? 50), 200)
            return (DiagnosticLogger.shared.diagnosticReport(maxLines: maxLines), false)

        case "get_latest_ai_findings":
            let target = resolveTarget(arguments: arguments, fallback: model)
            let m = target?.model ?? model
            let includeResolved = (arguments["include_resolved"] as? Bool) ?? false
            let visibleIssues = includeResolved
                ? m.latestAIReviewIssues
                : m.latestAIReviewIssues.filter { !m.resolvedAIReviewIssueIDs.contains($0.id) }
            let issues = visibleIssues.map { issue in
                [
                    "id": issue.id.uuidString,
                    "severity": issue.severity.rawValue,
                    "file": issue.file,
                    "line": issue.line as Any,
                    "title": issue.title,
                    "detail": issue.detail,
                    "resolved": m.resolvedAIReviewIssueIDs.contains(issue.id)
                ] as [String: Any]
            }
            let payload: [String: Any] = [
                "projectPath": target?.project.path ?? m.selectedProject?.path ?? "",
                "reviewIssueCount": issues.count,
                "resolvedCount": m.resolvedAIReviewIssueIDs.count,
                "reviewIssues": issues,
                "latestRunDiagnosis": m.latestAIDiagnosis ?? ""
            ]
            return (prettyJSON(payload), false)

        case "open_file":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else { return ("Missing 'path'.", true) }
            let candidateURL = rawPath.hasPrefix("/")
                ? URL(fileURLWithPath: rawPath)
                : URL(fileURLWithPath: target.project.path).appendingPathComponent(rawPath)
            let resolvedPath = candidateURL.standardizedFileURL.resolvingSymlinksInPath().path
            let allRoots = (ProjectWindowManager.shared.allOpenProjects.map(\.project) + target.model.projects)
                .map { URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path }
            let isWithinWorkspace = allRoots.contains { root in
                resolvedPath == root || resolvedPath.hasPrefix(root.hasSuffix("/") ? root : root + "/")
            }
            guard isWithinWorkspace else {
                return ("Access denied: path must reside inside an open CodeFlight project.", true)
            }
            guard FileManager.default.fileExists(atPath: resolvedPath) else { return ("File does not exist: \(resolvedPath)", true) }
            let line = max(1, (arguments["line"] as? Int) ?? 1)
            let column = arguments["column"] as? Int
            if target.model.selectedProjectID != target.project.id {
                target.model.selectProject(target.project)
            }
            target.model.openFileAtLine(resolvedPath, line: line, column: column)
            NSApp?.activate(ignoringOtherApps: true)
            return ("Opened \(rawPath) at line \(line).", false)

        case "open_diff":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            guard let rawPath = arguments["path"] as? String, !rawPath.isEmpty else { return ("Missing 'path'.", true) }
            if target.model.selectedProjectID != target.project.id {
                target.model.selectProject(target.project)
            }
            await target.model.refreshGitStatus(target.project)
            guard let change = target.model.gitChanges.first(where: { $0.path == rawPath }) else {
                return ("No uncommitted change found for '\(rawPath)'.", true)
            }
            target.model.openDiff(change)
            NSApp?.activate(ignoringOtherApps: true)
            return ("Opened diff for \(rawPath).", false)

        case "open_push_dialog":
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            if target.model.selectedProjectID != target.project.id {
                target.model.selectProject(target.project)
            }
            guard target.model.isGitRepository else { return ("Project '\(target.project.name)' is not a Git repository.", true) }
            NSApp?.activate(ignoringOtherApps: true)
            target.model.gitSyncKind = .push
            return ("Opened CodeFlight Push confirmation dialog for user review and confirmation.", false)

        case "get_terminal_sessions":
            guard allowTerminalRead else { return ("Terminal read is disabled in CodeFlight Settings -> External AI Tools.", true) }
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let sessions = target.model.terminals.sessions[target.project.id, default: []].map {
                ["title": $0.title, "ended": $0.ended, "hasRunningCommands": $0.hasRunningCommands] as [String: Any]
            }
            return (prettyJSON(["project": target.project.name, "sessions": sessions]), false)

        case "get_terminal_output":
            guard allowTerminalRead else { return ("Terminal read is disabled in CodeFlight Settings -> External AI Tools.", true) }
            guard let target = resolveTarget(arguments: arguments, fallback: model) else { return ("No matching open project found.", true) }
            let sessions = target.model.terminals.sessions[target.project.id, default: []]
            guard !sessions.isEmpty else { return ("No open terminal session in project '\(target.project.name)'.", true) }
            let titleFilter = (arguments["sessionTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let session: WorkbenchTerminalSession?
            if !titleFilter.isEmpty {
                session = sessions.first(where: { $0.title.localizedCaseInsensitiveContains(titleFilter) })
            } else if let selectedID = target.model.terminals.selection[target.project.id] {
                session = sessions.first(where: { $0.id == selectedID }) ?? sessions.last
            } else {
                session = sessions.last
            }
            guard let session else { return ("No terminal session matching '\(titleFilter)'.", true) }
            let tailLines = min(max(1, (arguments["tailLines"] as? Int) ?? 100), 300)
            let output = session.view.recentOutput(maxLines: tailLines)
            return (prettyJSON([
                "project": target.project.name,
                "session": session.title,
                "ended": session.ended,
                "hasRunningCommands": session.hasRunningCommands,
                "output": output
            ]), false)

        // Tier 2: Reversible Local Git Operations
        case "git_fetch", "git_stage", "git_unstage", "git_commit", "git_checkout", "git_create_branch", "git_stash", "git_pull":
            guard allowLocalGit else {
                return ("Local Git operations via MCP are disabled in CodeFlight Settings -> External AI Tools.", true)
            }
            guard let target = resolveTarget(arguments: arguments, fallback: model) else {
                return ("No matching open project found.", true)
            }
            return await executeLocalGitTool(name: name, arguments: arguments, model: target.model, project: target.project)

        default:
            return ("Unknown tool: \(name)", true)
        }
    }

    private func isSafeRelativeRepoPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.hasPrefix("-") else { return false }
        let components = trimmed.split(separator: "/")
        return !components.contains("..")
    }

    private func executeLocalGitTool(name: String, arguments: [String: Any], model: WorkbenchModel, project: Project) async -> (text: String, isError: Bool) {
        if model.selectedProjectID == project.id && !model.isGitRepository {
            return ("Project '\(project.name)' is not a Git repository.", true)
        }
        guard !model.gitBusyProjects.contains(project.id) else {
            return ("CodeFlight is currently executing another Git operation. Wait a moment and retry.", true)
        }
        let workingTreeMutators: Set<String> = ["git_checkout", "git_pull", "git_stash"]
        if workingTreeMutators.contains(name) {
            if model.hasUnsavedEdits {
                return ("Editor has unsaved changes. Ask the user to save their open file before running '\(name)'.", true)
            }
            if model.gitChanges.contains(where: \.isConflicted) {
                return ("Repository has unresolved merge conflicts. Resolve conflicts in CodeFlight before running '\(name)'.", true)
            }
        }
        let writeTools: Set<String> = ["git_commit", "git_checkout", "git_create_branch", "git_stash", "git_pull"]
        if writeTools.contains(name), confirmLocalGitWrites {
            let summary: String
            switch name {
            case "git_commit": summary = "git commit -m \"\((arguments["message"] as? String) ?? "")\""
            case "git_checkout": summary = "git checkout \((arguments["branch"] as? String) ?? "")"
            case "git_create_branch": summary = "git checkout -b \((arguments["name"] as? String) ?? "")"
            case "git_stash": summary = "git stash push"
            case "git_pull": summary = "git pull (Merge + Smart Stash)"
            default: summary = name
            }
            let approved = await requestUserConfirmation(
                title: Copy.t("外部 AI 请求执行本地 Git 操作", "External AI requests local Git action", language: model.language),
                detail: Copy.t("项目：\(project.name)\n操作：\(summary)\n\n是否允许执行？", "Project: \(project.name)\nAction: \(summary)\n\nAllow this action?", language: model.language),
                language: model.language
            )
            guard approved else {
                return ("User denied MCP action '\(name)'. Respect the user's decision and do not retry.", true)
            }
        }
        switch name {
        case "git_fetch":
            let res = await GitService.perform(.fetch, at: project.path)
            await model.refreshGitStatus(project)
            return (res.status == 0 ? "Fetch completed." : res.output, res.status != 0)

        case "git_stage":
            guard let paths = arguments["paths"] as? [String], !paths.isEmpty else { return ("Missing 'paths'.", true) }
            guard paths.allSatisfy(isSafeRelativeRepoPath) else { return ("Invalid path in 'paths'.", true) }
            let quoted = paths.map(Shell.quote).joined(separator: " ")
            let res = await CommandRunner.run(command: "git --literal-pathspecs add -A -- \(quoted)", cwd: project.path)
            await model.refreshGitStatus(project)
            return (res.status == 0 ? "Staged \(paths.count) path(s)." : res.output, res.status != 0)

        case "git_unstage":
            guard let paths = arguments["paths"] as? [String], !paths.isEmpty else { return ("Missing 'paths'.", true) }
            guard paths.allSatisfy(isSafeRelativeRepoPath) else { return ("Invalid path in 'paths'.", true) }
            let quoted = paths.map(Shell.quote).joined(separator: " ")
            let res = await CommandRunner.run(command: "git --literal-pathspecs restore --staged -- \(quoted)", cwd: project.path)
            await model.refreshGitStatus(project)
            return (res.status == 0 ? "Unstaged \(paths.count) path(s)." : res.output, res.status != 0)

        case "git_commit":
            guard let message = arguments["message"] as? String, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return ("Missing commit 'message'.", true)
            }
            if let paths = arguments["paths"] as? [String], !paths.isEmpty {
                guard paths.allSatisfy(isSafeRelativeRepoPath) else { return ("Invalid path in 'paths'.", true) }
                await model.refreshGitStatus(project)
                let res = await GitService.commitChecked(paths: paths, allChanges: model.gitChanges, message: message, at: project.path)
                await model.refreshProject(project)
                return (res.status == 0 ? "Committed locally: \(message)" : res.output, res.status != 0)
            } else {
                let res = await CommandRunner.run(command: "git commit -m \(Shell.quote(message))", cwd: project.path)
                await model.refreshProject(project)
                return (res.status == 0 ? "Committed locally: \(message)" : res.output, res.status != 0)
            }

        case "git_checkout":
            guard let branch = arguments["branch"] as? String, !branch.isEmpty else { return ("Missing 'branch'.", true) }
            let res = await GitService.checkout(branch: branch, at: project.path)
            await model.refreshProject(project)
            return (res.status == 0 ? "Switched to branch '\(branch)'." : res.output, res.status != 0)

        case "git_create_branch":
            guard let branchName = arguments["name"] as? String, !branchName.isEmpty else { return ("Missing 'name'.", true) }
            let checkout = (arguments["checkout"] as? Bool) ?? true
            let res = await GitService.createBranch(branchName, checkout: checkout, at: project.path)
            await model.refreshProject(project)
            return (res.status == 0 ? "Created branch '\(branchName)'." : res.output, res.status != 0)

        case "git_stash":
            let msg = (arguments["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let cmd = msg.isEmpty ? "git stash push -u" : "git stash push -u -m \(Shell.quote(msg))"
            let res = await CommandRunner.run(command: cmd, cwd: project.path)
            await model.refreshProject(project)
            return (res.status == 0 ? "Stashed local changes." : res.output, res.status != 0)

        case "git_pull":
            let info = await GitService.syncInfo(at: project.path)
            guard !info.remote.isEmpty, !info.remoteBranch.isEmpty else {
                return ("Current branch has no upstream configured.", true)
            }
            let res = await GitService.pull(remote: info.remote, branch: info.remoteBranch, strategy: .merge, autoStash: true, at: project.path)
            await model.refreshProject(project)
            if res.status != 0, model.gitChanges.contains(where: \.isConflicted) {
                NSApp?.activate(ignoringOtherApps: true)
                model.showConflictListSheet = true
                return ("Pull encountered merge conflicts. CodeFlight opened the Conflicts dialog for the user.", true)
            }
            return (res.status == 0 ? "Pulled latest updates from \(info.remote)/\(info.remoteBranch)." : res.output, res.status != 0)

        default:
            return ("Unsupported local Git tool: \(name)", true)
        }
    }

    private func requestUserConfirmation(title: String, detail: String, language: AppLanguage) async -> Bool {
        if let handler = confirmationHandler {
            return await handler(title, detail)
        }
        guard let app = NSApp else { return false }
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: Copy.t("允许执行", "Allow", language: language))
        alert.addButton(withTitle: Copy.t("拒绝", "Deny", language: language)).keyEquivalent = "\u{1b}"

        // Prefer non-blocking sheet presentation on the key/visible window so live dev server
        // logs and other windows stay completely responsive while awaiting user confirmation.
        if let hostWindow = app.keyWindow ?? app.windows.first(where: { $0.isVisible && !$0.isSheet }) {
            return await withCheckedContinuation { continuation in
                var resumed = false
                let timeoutTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    guard !resumed else { return }
                    resumed = true
                    if let sheet = hostWindow.attachedSheet {
                        hostWindow.endSheet(sheet, returnCode: .alertSecondButtonReturn)
                    }
                    continuation.resume(returning: false)
                }
                alert.beginSheetModal(for: hostWindow) { response in
                    timeoutTask.cancel()
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(returning: response == .alertFirstButtonReturn)
                }
            }
        }

        // Fallback when no visible window is available
        let response = alert.runModal()
        return response == .alertFirstButtonReturn
    }

    // MARK: - Config Snippet Generators for Codex & Claude Code

    nonisolated static func codexConfigSnippet(port: Int, token: String) -> String {
        """
        [mcp_servers.codeflight]
        url = "http://127.0.0.1:\(port)/mcp"
        bearer_token = "\(token)"
        """
    }

    nonisolated static func claudeConfigSnippet(port: Int, token: String) -> String {
        """
        {
          "mcpServers": {
            "codeflight": {
              "type": "http",
              "url": "http://127.0.0.1:\(port)/mcp",
              "headers": {
                "Authorization": "Bearer \(token)"
              }
            }
          }
        }
        """
    }

    private func toolDef(_ name: String, _ description: String, properties: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return ["name": name, "description": description, "inputSchema": schema]
    }

    private func encodeJSON(_ obj: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    }

    private func prettyJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }
}
