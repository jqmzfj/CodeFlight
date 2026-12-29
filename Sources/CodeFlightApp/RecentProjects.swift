import SwiftUI
import AppKit

/// Ultra-lightweight metadata record for IDEA-style Recent Projects quick launcher.
/// Stores only `{name, path, lastOpenedAt, pinned}` (~2 KB total, zero disk scanning).
struct RecentProjectItem: Codable, Identifiable, Equatable, Sendable {
    var id: String { path }
    var name: String
    let path: String
    var lastOpenedAt: Date
    var pinned: Bool

    init(name: String, path: String, lastOpenedAt: Date = Date(), pinned: Bool = false) {
        self.name = name
        self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.lastOpenedAt = lastOpenedAt
        self.pinned = pinned
    }

    var displayPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        return path
    }
}

final class RecentProjectStore: @unchecked Sendable {
    static let shared = RecentProjectStore()
    static let storageKey = "codeflight.recentProjects.v1"
    static let maxItems = 50

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = RecentProjectStore.storageKey) {
        self.defaults = defaults
        self.key = key
    }

    func load(seedFromLegacyPaths legacyPaths: [String] = []) -> [RecentProjectItem] {
        if let data = defaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([RecentProjectItem].self, from: data) {
            return sort(decoded)
        }
        // First-run migration from legacy open project paths
        guard !legacyPaths.isEmpty else { return [] }
        let now = Date()
        var seen = Set<String>()
        let seeded: [RecentProjectItem] = legacyPaths.enumerated().compactMap { idx, raw in
            let normalized = URL(fileURLWithPath: raw).standardizedFileURL.path
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { return nil }
            let name = URL(fileURLWithPath: normalized).lastPathComponent
            return RecentProjectItem(
                name: name.isEmpty ? normalized : name,
                path: normalized,
                lastOpenedAt: now.addingTimeInterval(-Double(idx)),
                pinned: false
            )
        }
        save(seeded)
        return sort(seeded)
    }

    func save(_ items: [RecentProjectItem]) {
        let sorted = Array(sort(items).prefix(Self.maxItems))
        if let data = try? JSONEncoder().encode(sorted) {
            defaults.set(data, forKey: key)
        }
    }

    func record(name: String, path: String, into current: [RecentProjectItem], at date: Date = Date()) -> [RecentProjectItem] {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard !normalized.isEmpty else { return current }
        let resolvedName = name.isEmpty ? URL(fileURLWithPath: normalized).lastPathComponent : name
        var items = current
        if let index = items.firstIndex(where: { $0.path == normalized }) {
            items[index].name = resolvedName
            items[index].lastOpenedAt = date
        } else {
            items.append(RecentProjectItem(name: resolvedName, path: normalized, lastOpenedAt: date, pinned: false))
        }
        let result = Array(sort(items).prefix(Self.maxItems))
        save(result)
        return result
    }

    func togglePin(path: String, in current: [RecentProjectItem]) -> [RecentProjectItem] {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        var items = current
        if let index = items.firstIndex(where: { $0.path == normalized }) {
            items[index].pinned.toggle()
        }
        let result = sort(items)
        save(result)
        return result
    }

    func remove(path: String, from current: [RecentProjectItem]) -> [RecentProjectItem] {
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        let result = sort(current.filter { $0.path != normalized })
        save(result)
        return result
    }

    private func sort(_ items: [RecentProjectItem]) -> [RecentProjectItem] {
        items.sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            if lhs.lastOpenedAt != rhs.lastOpenedAt { return lhs.lastOpenedAt > rhs.lastOpenedAt }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

/// IDEA-style lightweight Recent Projects quick-switcher popover.
struct RecentProjectsPopover: View {
    @ObservedObject var model: WorkbenchModel
    let onDismiss: () -> Void
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: model.language) }

    private var openPaths: Set<String> {
        var set = Set(model.projects.map { URL(fileURLWithPath: $0.path).standardizedFileURL.path })
        for entry in ProjectWindowManager.shared.allOpenProjects {
            set.insert(URL(fileURLWithPath: entry.project.path).standardizedFileURL.path)
        }
        return set
    }

    private var filtered: [RecentProjectItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return model.recentProjects }
        return model.recentProjects.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.displayPath.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField(text("搜索最近项目…", "Search recent projects…"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($searchFocused)
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()

            if filtered.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 18, weight: .light))
                        .foregroundStyle(.secondary)
                    Text(query.isEmpty ? text("暂无最近打开的项目", "No recent projects") : text("未找到匹配项目", "No matching projects"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(filtered) { item in
                            RecentProjectRow(
                                item: item,
                                isOpen: openPaths.contains(item.path),
                                exists: FileManager.default.fileExists(atPath: item.path),
                                language: model.language,
                                onOpen: {
                                    onDismiss()
                                    model.openRecentProject(item)
                                },
                                onTogglePin: {
                                    model.togglePinRecentProject(path: item.path)
                                },
                                onRemove: {
                                    model.removeRecentProject(path: item.path)
                                }
                            )
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 300)
            }

            Divider()

            HStack(spacing: 8) {
                Button {
                    onDismiss()
                    model.addProject()
                } label: {
                    Label(text("打开本地项目…", "Open Folder…"), systemImage: "folder.badge.plus")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .workbenchRowHover()

                Spacer()

                Button {
                    onDismiss()
                    model.showCloneSheet = true
                } label: {
                    Label(text("克隆仓库…", "Clone…"), systemImage: "arrow.down.circle")
                        .font(.system(size: 11.5))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 6).padding(.vertical, 4)
                .workbenchRowHover()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .frame(width: 340)
        .onAppear {
            DispatchQueue.main.async { searchFocused = true }
        }
    }
}

private struct RecentProjectRow: View {
    let item: RecentProjectItem
    let isOpen: Bool
    let exists: Bool
    let language: AppLanguage
    let onOpen: () -> Void
    let onTogglePin: () -> Void
    let onRemove: () -> Void
    @State private var hovering = false

    private func text(_ zh: String, _ en: String) -> String { Copy.t(zh, en, language: language) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: item.pinned ? "pin.fill" : "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(exists ? (item.pinned ? Color.orange : Color.accentColor.opacity(0.85)) : Color.secondary.opacity(0.45))
                .frame(width: 14)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(exists ? .primary : .secondary)
                        .lineLimit(1)
                    if isOpen {
                        Text(text("已打开", "Open"))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.green.opacity(0.12), in: Capsule())
                    } else if !exists {
                        Text(text("路径不存在", "Missing"))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                    }
                }
                Text(item.displayPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            if hovering || item.pinned {
                Button(action: onTogglePin) {
                    Image(systemName: item.pinned ? "pin.slash" : "pin")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 4))
                .help(item.pinned ? text("取消置顶", "Unpin") : text("置顶项目", "Pin project"))
            }

            if hovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(WorkbenchIconButtonStyle(size: 20, cornerRadius: 4))
                .help(text("从最近列表移除", "Remove from recent list"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(hovering ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { onOpen() }
    }
}
