import Foundation
import SessionCore

struct BrowserCommand: Decodable {
    let kind: String
    let key: String?
    let target: String?
    let name: String?
    let after: Bool?
}

struct BrowserRow: Encodable {
    let key: String
    let kind: String
    let title: String
    let path: String?
    let status: String?
    let destination: String?
    let destinationKey: String?
    let category: String
    let depth: Int
    let levels: [Int]
    let nextSibling: Bool
    let hasChildren: Bool
    let isExpanded: Bool
    let separator: Bool
    let active: Bool
    let selected: Bool
    let canReorder: Bool
}

struct BrowserDetails: Encodable {
    struct Value: Encodable {
        let title: String
        var target: String? = nil
        var hint: String? = nil
    }

    struct Field: Encodable {
        let title: String
        let values: [Value]
        var monospace = false
    }

    let key: String
    let title: String
    let status: String?
    let activity: String?
    let active: Bool
    let fields: [Field]
}

struct BrowserSnapshot: Encodable {
    struct Category: Encodable {
        let key: String
        let name: String
        let isStandard: Bool
    }

    let demo: Bool
    let loading: Bool
    let error: String?
    let warning: String?
    let rows: [BrowserRow]
    let categories: [Category]
    let details: BrowserDetails?
    let reveal: String?
}

actor BrowserHost {
    private typealias TreeID = SessionCatalog.Directory.TreeRow.ID
    private let demo: Bool
    private let directory: URL
    private let layoutFile: URL
    private var layout: WorkspaceSidebarLayout
    private var collapsedBranches: Set<TreeID> = []
    private var catalog: SessionCatalog?
    private var selection: SessionCatalog.SidebarItemID?
    private var overrides: [Session.ID: Session.Activity] = [:]
    private var updatesDuringRefresh: [Session.ID: Session.Activity] = [:]
    private var client: WindowsCodexClient?
    private var connectionID: UUID?
    private var loading = false
    private var error: String?
    private var notice: String?

    init(demo: Bool, directory: URL) {
        self.demo = demo
        self.directory = directory
        let file = directory.appendingPathComponent(demo ? "demo-layout.json" : "workspace-layout.json")
        layoutFile = file
        layout = (try? JSONDecoder().decode(WorkspaceSidebarLayout.self, from: Data(contentsOf: file))) ?? .init()
    }

    func accept(_ command: BrowserCommand) async {
        if command.kind == "refresh" { refresh(); return }
        guard let catalog else { return }
        let rows = SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: collapsedBranches).rows
        let row = rows.first { Self.key(for: $0.id) == command.key }
        var reveal: String?
        switch command.kind {
        case "toggle":
            switch row?.id {
            case .category(let category): layout.toggleCategory(category); saveLayout()
            case .item(.workspace(let path)): layout.toggle(path); saveLayout()
            case .item(.tree(let branch)):
                if !collapsedBranches.insert(branch).inserted { collapsedBranches.remove(branch) }
            case nil: return
            }
        case "select":
            guard case .item(let item) = row?.id else { return }
            if case .tree(.forkLink(let session)) = item { reveal = jump(to: session, in: catalog) }
            else { selection = item }
        case "jump":
            guard let target = command.key else { return }
            if let session = catalog.sessionsByID[target] {
                reveal = jump(to: session.id, in: catalog)
            } else if case .tree(let from) = selection, let workspace = catalog.entry(for: from)?.workspace,
                      let missing = catalog.entry(for: .missingParent(workspace: workspace, parent: target)) {
                selection = .tree(missing.id)
                reveal = Self.key(for: .item(.tree(missing.id)))
            }
        case "assign":
            guard case .item(.workspace(let workspace)) = row?.id,
                  let category = layout.categories.first(where: { Self.categoryKey($0.id) == command.target }) else { return }
            layout.assign(workspace, to: category.id, in: catalog.directories)
            saveLayout()
        case "createCategory":
            guard case .item(.workspace(let workspace)) = row?.id, let name = command.name,
                  layout.availableCategoryName(name) != nil else { return }
            layout.createCategory(named: name, assigning: workspace, in: catalog.directories)
            saveLayout()
        case "renameCategory":
            guard case .category(let category) = row?.id, let name = command.name else { return }
            layout.renameCategory(category, to: name)
            saveLayout()
        case "move":
            guard let row, let source = Self.dragItem(for: row.id),
                  let target = rows.first(where: { Self.key(for: $0.id) == command.target }),
                  let targetItem = Self.dragItem(for: target.id) else { return }
            let drag = WorkspaceDrag(
                source: source, token: UUID(), directories: catalog.directories, layout: layout,
                collapsedBranches: collapsedBranches,
                insertion: .init(target: targetItem, placement: command.after == true ? .after : .before)
            )
            drag.apply(to: &layout, in: catalog.directories)
            saveLayout()
        default: return
        }
        send(reveal: reveal)
    }

    func refresh() {
        guard !loading else { return }
        loading = true
        error = nil
        notice = nil
        updatesDuringRefresh.removeAll()
        send()
        Task { await self.load() }
    }

    func stop() async {
        connectionID = nil
        await client?.close()
        client = nil
    }

    private func load() async {
        do {
            let current: SessionCatalog
            if demo {
                current = try await DemoSessionSource().loadCatalog()
            } else {
                let live = try await observation()
                current = try await live.readIndex()
            }
            catalog = current
            overrides = updatesDuringRefresh
            if let selection, current.workspaceID(for: selection) == nil { self.selection = nil }
            let oldLayout = layout
            layout.appendNewWorkspaces(current.directories.map(\.id))
            if layout != oldLayout { saveLayout() }
        } catch {
            if catalog == nil { self.error = error.localizedDescription }
            else { notice = error.localizedDescription }
        }
        loading = false
        send()
    }

    private func observation() async throws -> WindowsCodexClient {
        if let client { return client }
        let config = try WindowsCodexConfiguration.discover(scratch: directory.appendingPathComponent("proxy", isDirectory: true))
        let (client, events) = try await WindowsCodexClient.open(config)
        self.client = client
        let id = UUID()
        connectionID = id
        Task {
            do {
                for try await event in events {
                    guard connectionID == id else { return }
                    overrides[event.id] = event.activity
                    if loading { updatesDuringRefresh[event.id] = event.activity }
                    if catalog?.sessionsByID[event.id] != nil { send() }
                }
            } catch {
                if connectionID == id {
                    connectionID = nil
                    self.client = nil
                    overrides.removeAll()
                    notice = error.localizedDescription
                    send()
                }
            }
        }
        return client
    }

    private func saveLayout() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(layout).write(to: layoutFile, options: .atomic)
        } catch { notice = "无法保存侧栏布局" }
    }

    private func activity(for session: Session) -> Session.Activity {
        if demo { return session.activity }
        guard client != nil else { return .unknown }
        return overrides[session.id] ?? session.activity
    }

    private func jump(to id: Session.ID, in catalog: SessionCatalog) -> String? {
        guard let session = catalog.entry(for: .session(id))?.session,
              let workspace = catalog.workspace(withID: session.directory) else { return nil }
        layout.expandCategory(containing: workspace.id)
        layout.expand(workspace.id)
        collapsedBranches.subtract(workspace.ancestorRowIDs(of: id))
        selection = .tree(.session(id))
        saveLayout()
        return Self.key(for: .item(.tree(.session(id))))
    }

    private func send(reveal: String? = nil) {
        let rows: [BrowserRow] = if let catalog, !catalog.directories.isEmpty || layout.categories.count > 1 {
            SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: collapsedBranches).rows.map(makeRow)
        } else { [] }
        let warning = notice ?? (catalog?.hasIncompleteForkMetadata == true ? "分叉关系可能不完整" : nil)
        let categories = layout.categories.map {
            BrowserSnapshot.Category(key: Self.categoryKey($0.id), name: $0.name, isStandard: $0.id == .standard)
        }
        let snapshot = BrowserSnapshot(
            demo: demo, loading: loading, error: error, warning: warning, rows: rows, categories: categories,
            details: catalog.flatMap(makeDetails), reveal: reveal
        )
        if var bytes = try? JSONEncoder().encode(snapshot) {
            bytes.append(0x0A)
            try? FileHandle.standardOutput.write(contentsOf: bytes)
        }
    }

    private func makeRow(_ row: SidebarRow) -> BrowserRow {
        let key = Self.key(for: row.id)
        let category = Self.categoryKey(row.category)
        var destinationKey: String?
        let fields: (kind: String, title: String, path: String?, status: String?, destination: String?, depth: Int,
                     levels: [Int], next: Bool, children: Bool, expanded: Bool, separator: Bool, active: Bool)
        switch row.content {
        case .category(let group):
            let hasWorkspaces = catalog?.directories.contains { layout.categoryID(for: $0.id) == group.id } == true
            fields = ("category", group.name, nil, nil, nil, 0, [], false, hasWorkspaces,
                      !layout.collapsedCategories.contains(group.id), false, false)
        case .workspace(let folder, let separator):
            fields = ("workspace", folder.name, folder.path, folder.availability == .missing ? "工作区不可用" : nil,
                      nil, 1, [], false, !folder.treeRows.isEmpty, !layout.collapsed.contains(folder.id), separator, false)
        case .session(_, let tree):
            let expanded = !collapsedBranches.contains(tree.id)
            switch tree.entry {
            case .session(let session):
                destinationKey = tree.crossWorkspaceForkSource?.id
                fields = ("session", session.displayTitle, nil, session.isArchived ? "已归档" : nil,
                          tree.crossWorkspaceForkSource.map { Self.workspaceName($0.directory) }, tree.depth,
                          Array(tree.continuingLevels), tree.hasNextSibling, tree.childCount > 0,
                          expanded, false, activity(for: session).isInUse)
            case .missingParent(_, let id):
                fields = ("missing", id, nil, "不在索引中", nil, tree.depth, Array(tree.continuingLevels),
                          tree.hasNextSibling, tree.childCount > 0, expanded, false, false)
            case .forkLink(_, let target):
                destinationKey = target.id
                fields = ("link", target.displayTitle, nil, nil, Self.workspaceName(target.directory), tree.depth,
                          Array(tree.continuingLevels), tree.hasNextSibling, false, false, false, false)
            }
        }
        return BrowserRow(
            key: key, kind: fields.kind, title: fields.title, path: fields.path, status: fields.status,
            destination: fields.destination, destinationKey: destinationKey, category: category, depth: fields.depth, levels: fields.levels,
            nextSibling: fields.next, hasChildren: fields.children, isExpanded: fields.expanded,
            separator: fields.separator, active: fields.active,
            selected: selection.map { row.id == .item($0) } ?? false, canReorder: Self.dragItem(for: row.id) != nil
        )
    }

    private func makeDetails(catalog: SessionCatalog) -> BrowserDetails? {
        guard let selection else { return nil }
        switch selection {
        case .workspace(let path):
            guard let directory = catalog.workspace(withID: path) else { return nil }
            return BrowserDetails(
                key: Self.key(for: .item(selection)), title: directory.name,
                status: directory.availability == .missing ? "工作区不可用" : nil, activity: nil,
                active: false, fields: [
                    .init(title: "分类", values: [.init(title: layout.categoryName(for: path))]),
                    .init(title: "工作区", values: [.init(title: directory.path)]),
                    .init(title: "会话数", values: [.init(title: String(directory.sessions.count))])
                ]
            )
        case .tree(let id):
            guard let entry = catalog.entry(for: id) else { return nil }
            return makeSessionDetails(entry: entry, catalog: catalog)
        }
    }

    private func makeSessionDetails(entry: SessionCatalog.Directory.TreeRow.Entry, catalog: SessionCatalog) -> BrowserDetails {
        let session = entry.session
        var fields: [BrowserDetails.Field] = [
            .init(title: session == nil ? "所在分组" : "工作区", values: [.init(title: entry.workspace)])
        ]
        if let session {
            let format = DateFormatter()
            format.locale = Locale(identifier: "zh_CN")
            format.dateFormat = "yyyy年M月d日 HH:mm"
            fields.append(.init(title: "最近更新", values: [.init(title: format.string(from: session.updatedAt))]))
        }
        fields.append(.init(title: "会话 ID", values: [.init(title: entry.id.sessionID)], monospace: true))
        func relation(_ title: String, ids: [Session.ID]) {
            guard !ids.isEmpty else { return }
            let values = ids.map { id in
                if let item = catalog.sessionsByID[id] {
                    let outside = item.directory != entry.workspace
                    return BrowserDetails.Value(
                        title: outside ? "↗  \(item.displayTitle)" : item.displayTitle,
                        target: id, hint: outside ? item.directory : nil
                    )
                }
                return BrowserDetails.Value(
                    title: id, target: catalog.entry(for: .missingParent(workspace: entry.workspace, parent: id)) == nil ? nil : id
                )
            }
            fields.append(.init(title: title, values: values))
        }
        if let session {
            if let source = session.forkTreeParentID, catalog.showsReference(to: source) {
                relation("分叉自", ids: [source])
            }
            relation("分叉会话", ids: (catalog.forkChildrenByID[session.id] ?? []).map(\.id))
            if let owner = session.attachedToID, catalog.showsReference(to: owner) {
                relation("所属会话", ids: [owner])
            }
        } else {
            let children = catalog.directChildren(of: entry.id, in: entry.workspace)
            relation("分叉会话", ids: children.filter { $0.forkTreeParentID == entry.id.sessionID }.map(\.id))
            relation("附属会话", ids: children.filter { $0.attachedToID == entry.id.sessionID }.map(\.id))
        }
        let state = session.map(activity(for:))
        let availability: String? = switch state {
        case .running: "会话使用中"
        case .occupied: "Codex 尚未释放会话"
        case .unknown: "会话使用状态待确认"
        case .notLoaded, nil: nil
        }
        return BrowserDetails(
            key: Self.key(for: .item(.tree(entry.id))),
            title: session?.displayTitle ?? entry.id.sessionID,
            status: session == nil ? "不在索引中" : (session?.isArchived == true ? "已归档" : nil),
            activity: availability, active: state?.isInUse == true, fields: fields
        )
    }

    private static func dragItem(for id: SidebarRow.ID) -> WorkspaceDrag.Item? {
        switch id {
        case .category(let category): .category(category)
        case .item(.workspace(let path)): .workspace(path)
        case .item(.tree): nil
        }
    }

    private static func key(for id: SidebarRow.ID) -> String {
        switch id {
        case .category(let category): categoryKey(category)
        case .item(.workspace(let path)): "workspace:" + Data(path.utf8).base64EncodedString()
        case .item(.tree(.session(let session))): "session:" + session
        case .item(.tree(.forkLink(let target))): "link:" + target
        case .item(.tree(.missingParent(let workspace, let parent))):
            "missing:" + Data(workspace.utf8).base64EncodedString() + ":" + parent
        }
    }

    private static func categoryKey(_ category: WorkspaceCategory.ID) -> String {
        switch category {
        case .standard: "category:standard"
        case .custom(let id): "category:" + id.uuidString
        }
    }

    private static func workspaceName(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }
}
