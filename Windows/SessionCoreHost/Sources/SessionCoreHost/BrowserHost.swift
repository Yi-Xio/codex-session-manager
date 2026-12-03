import Foundation
import SessionCore

struct BrowserCommand: Decodable {
    let kind: String
    let key: String?
    let target: String?
    let name: String?
    let after: Bool?
}

struct BrowserActions: Encodable {
    var migrationDisabled: String?
    var deletionDisabled: String?
}

struct BrowserOperation: Encodable {
    let token: String
    let phase: String
    let title: String
    var message: String? = nil
    var path: String? = nil
    var workspace = false
    var entries: [Entry] = []

    struct Entry: Encodable {
        let title: String
        var subtitle: String? = nil
    }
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
    var actions: BrowserActions? = nil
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
    var actions: BrowserActions? = nil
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
    let operation: BrowserOperation?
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
    private var connectionHome: URL?
    private var forkTask: Task<Void, Never>?
    private var connectionID: UUID?
    private var loading = false
    private var error: String?
    private var notice: String?
    private var operation: BrowserOperation?
    private var pendingOperation: PendingOperation?

    private enum PendingOperation {
        case migration(Session), deletion(Session), workspace(WorkspaceCleanupRequest)
    }

    init(demo: Bool, directory: URL) {
        self.demo = demo
        self.directory = directory
        let file = directory.appendingPathComponent(demo ? "demo-layout.json" : "workspace-layout.json")
        layoutFile = file
        layout = (try? JSONDecoder().decode(WorkspaceSidebarLayout.self, from: Data(contentsOf: file))) ?? .init()
        if !demo { WindowsScratch.recover(in: directory) }
    }

    func accept(_ command: BrowserCommand) async {
        if let operation {
            guard command.key == operation.token else { return }
            if command.kind == "dismissOperation", operation.phase != "running" {
                self.operation = nil
                pendingOperation = nil
                send()
            } else if command.kind == "confirmOperation" {
                switch pendingOperation {
                case .migration(let target) where operation.phase == "chooseDirectory":
                    guard let destination = command.target else { return }
                    await migrate(target, to: destination, token: operation.token)
                case .deletion(let target) where operation.phase == "confirm":
                    await delete(target, token: operation.token)
                case .workspace(let request) where operation.phase == "confirm":
                    await cleanup(request, token: operation.token)
                default:
                    return
                }
            }
            return
        }
        if command.kind == "refresh" { refresh(); return }
        guard let catalog else { return }
        let rows = SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: collapsedBranches).rows
        let row = rows.first { Self.key(for: $0.id) == command.key }
        var reveal: String?
        switch command.kind {
        case "migrate":
            guard !loading, let target = session(for: command.key, in: catalog),
                  actions(for: target, in: catalog).migrationDisabled == nil else { return }
            selection = .tree(.session(target.id))
            pendingOperation = .migration(target)
            operation = BrowserOperation(
                token: UUID().uuidString, phase: "chooseDirectory", title: "迁移会话", path: target.directory
            )
        case "delete":
            guard !loading, let target = session(for: command.key, in: catalog),
                  actions(for: target, in: catalog).deletionDisabled == nil else { return }
            selection = .tree(.session(target.id))
            pendingOperation = .deletion(target)
            operation = BrowserOperation(
                token: UUID().uuidString, phase: "confirm", title: "永久删除会话？",
                message: "将永久删除该会话及其子代理，此操作无法撤销"
            )
        case "cleanupWorkspace":
            guard !loading, !demo, case .item(.workspace(let path)) = row?.id else { return }
            selection = .workspace(path)
            let token = UUID().uuidString
            operation = BrowserOperation(token: token, phase: "checking", title: "正在核对工作区会话", workspace: true)
            Task { await self.checkWorkspace(path, token: token) }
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
        guard !loading, operation == nil else { return }
        forkTask?.cancel()
        loading = true
        error = nil
        notice = nil
        updatesDuringRefresh.removeAll()
        send()
        Task { await self.load() }
    }

    func stop() async {
        forkTask?.cancel()
        connectionID = nil
        await client?.close()
        client = nil
        connectionHome = nil
    }

    private func load() async {
        var source: (entries: [WindowsCodexClient.IndexEntry], config: WindowsCodexConfiguration, version: String)?
        do {
            let current: SessionCatalog
            if demo {
                current = try await DemoSessionSource().loadCatalog()
            } else {
                let live = try await observation()
                let entries = try await live.indexedThreads()
                let config = try configuration()
                current = try WindowsCodexClient.catalog(entries, home: config.home)
                if current.hasIncompleteForkMetadata {
                    source = (entries, config, await live.version)
                }
            }
            applyCatalog(current)
        } catch {
            if catalog == nil { self.error = error.localizedDescription }
            else { notice = error.localizedDescription }
        }
        loading = false
        send()
        if let source { refineForks(source.entries, with: source.config, version: source.version) }
    }

    private func configuration() throws -> WindowsCodexConfiguration {
        try WindowsCodexConfiguration.discover(scratch: directory.appendingPathComponent("proxy", isDirectory: true))
    }

    private func observation() async throws -> WindowsCodexClient {
        if let existing = client {
            if await existing.isConnected { return existing }
            if let replacement = client, replacement !== existing { return replacement }
            client = nil
            connectionHome = nil
            connectionID = nil
            overrides.removeAll()
        }
        let config = try configuration()
        let (client, events) = try await WindowsCodexClient.open(config)
        self.client = client
        connectionHome = config.home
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
                    connectionHome = nil
                    overrides.removeAll()
                    notice = error.localizedDescription
                    send()
                }
            }
        }
        return client
    }

    private func refineForks(
        _ entries: [WindowsCodexClient.IndexEntry], with config: WindowsCodexConfiguration, version: String
    ) {
        forkTask?.cancel()
        let connection = connectionID
        let reader = WindowsForkMetadata(home: WindowsPath.string(config.home), scratch: directory,
                                        executable: WindowsPath.string(config.executable), version: version)
        forkTask = Task {
            guard let origins = try? await reader.resolve(entries), !Task.isCancelled,
                  connectionID == connection, !loading, operation == nil, let catalog else { return }
            let unresolved = entries.contains { row in
                row.summary.forkedFromId == nil && row.summary.source?.isGuardianReview != true && origins[row.summary.id] == nil
            }
            let refined = catalog.applyingForkOrigins(origins, isIncomplete: unresolved)
            self.catalog = refined
            if let selection, refined.workspaceID(for: selection) == nil { self.selection = nil }
            send()
        }
    }

    private func applyCatalog(_ current: SessionCatalog) {
        catalog = current
        overrides = updatesDuringRefresh
        if let selection, current.workspaceID(for: selection) == nil { self.selection = nil }
        let oldLayout = layout
        layout.appendNewWorkspaces(current.directories.map(\.id))
        if layout != oldLayout { saveLayout() }
    }

    private func session(for key: String?, in catalog: SessionCatalog) -> Session? {
        guard let key, key.hasPrefix("session:") else { return nil }
        return catalog.entry(for: .session(String(key.dropFirst("session:".count))))?.session
    }

    private func actions(for session: Session, in catalog: SessionCatalog) -> BrowserActions {
        let reasons = SessionOperationPolicy.restrictions(
            for: session, in: catalog, canMigrate: !demo, canDelete: !demo, resolvingForks: false, activity: activity
        )
        return BrowserActions(
            migrationDisabled: reasons.migration.map(Self.restrictionMessage),
            deletionDisabled: reasons.deletion.map(Self.restrictionMessage)
        )
    }

    private static func restrictionMessage(_ restriction: SessionOperationPolicy.Restriction) -> String {
        switch restriction {
        case .readOnly: "当前会话来源仅供浏览"
        case .activityUnconfirmed: "会话使用状态待确认"
        case .inUse: "会话使用中"
        case .stillLoaded: "Codex 尚未释放会话"
        case .hasForks: "该会话或其子代理还有分叉会话，无法删除"
        case .protectedReview: "会话关联 Codex 管理的自动审批记录"
        case .hasAttachments: "请先处理该会话的附属会话"
        case .subAgentInUse: "子代理会话使用中"
        case .subAgentActivityUnconfirmed: "子代理使用状态待确认"
        case .notInIndex: "会话不在索引中"
        case .resolvingRelationships: "正在核对会话的分叉关系"
        case .archived: "请先在 Codex 中恢复归档会话"
        case .migrating, .deleting, .cleaningWorkspace: "正在处理会话操作"
        }
    }

    private func migrate(_ target: Session, to destination: String, token: String) async {
        pendingOperation = nil
        guard let catalog, let current = catalog.entry(for: .session(target.id))?.session,
              current.cleanupIdentity == target.cleanupIdentity,
              actions(for: current, in: catalog).migrationDisabled == nil else {
            operation = BrowserOperation(
                token: token, phase: "result", title: "无法迁移会话", message: WindowsOperationError.changed.errorDescription
            )
            send()
            return
        }
        operation = BrowserOperation(token: token, phase: "running", title: "正在迁移会话")
        send()
        var result: BrowserOperation
        do {
            let workspace = try await sessionOperations().migrate(current, to: destination)
            result = BrowserOperation(
                token: token, phase: "result", title: "会话已迁移",
                message: "实际项目文件需要手动迁移", path: workspace
            )
        } catch {
            result = operationFailure(error, token: token, title: "无法完成会话迁移")
        }
        await presentResult(result)
    }

    private func sessionOperations() throws -> WindowsSessionOperations {
        guard let client, let connectionHome, !demo else { throw WindowsOperationError.storageUnconfirmed }
        return WindowsSessionOperations(observer: client, home: connectionHome, data: directory) { [weak self] in
            guard let self else { throw AppServerError.disconnected }
            return try await self.observation()
        }
    }

    private func delete(_ target: Session, token: String) async {
        pendingOperation = nil
        guard let catalog, let current = catalog.entry(for: .session(target.id))?.session,
              current.cleanupIdentity == target.cleanupIdentity,
              actions(for: current, in: catalog).deletionDisabled == nil else {
            operation = operationFailure(WindowsOperationError.changed, token: token, title: "无法删除会话")
            send()
            return
        }
        operation = BrowserOperation(token: token, phase: "running", title: "正在删除会话")
        send()
        let outcome: BrowserOperation
        do {
            try await sessionOperations().delete(current)
            outcome = BrowserOperation(token: token, phase: "result", title: "会话已删除")
        } catch {
            outcome = operationFailure(error, token: token, title: "无法完成会话删除")
        }
        await presentResult(outcome)
    }

    private func checkWorkspace(_ path: String, token: String) async {
        let result: BrowserOperation
        do {
            let preview = try await sessionOperations().previewWorkspace(at: path)
            guard operation?.token == token else { return }
            if preview.removalOrder == nil {
                let issues = preview.issues.filter { $0 != .projectsUnconfirmed }.map { issue in
                    BrowserOperation.Entry(
                        title: issue.message,
                        subtitle: preview.relatedSessionsByIssue[issue]?.map {
                            $0.directory == path ? $0.displayTitle : "\($0.displayTitle)  ·  \($0.directory)"
                        }.joined(separator: "\n")
                    )
                }
                result = BrowserOperation(
                    token: token, phase: "blocked", title: "无法删除工作区会话", path: path, workspace: true, entries: issues
                )
            } else {
                pendingOperation = .workspace(WorkspaceCleanupRequest(path: path, preview: preview))
                let entries = preview.sessions.map { session in
                    let count = preview.descendants[session.id, default: []].count
                    return BrowserOperation.Entry(
                        title: session.displayTitle, subtitle: count == 0 ? nil : "关联子代理 \(count) 个"
                    )
                }
                let count = preview.subAgentCount > 0 ? "，另有子代理 \(preview.subAgentCount) 个" : ""
                result = BrowserOperation(
                    token: token, phase: "confirm", title: "永久删除工作区会话？",
                    message: "将删除 \(preview.sessions.count) 条会话\(count)\n删除后无法撤销\nCodex 项目记录、工作区目录和文件会保留",
                    path: path, workspace: true, entries: entries
                )
            }
        } catch {
            result = BrowserOperation(
                token: token, phase: "blocked", title: "无法删除工作区会话",
                message: (error as? LocalizedError)?.errorDescription ?? "无法核对待删除的会话，请刷新后重试",
                path: path, workspace: true
            )
        }
        guard operation?.token == token else { return }
        operation = result
        send()
    }

    private func cleanup(_ request: WorkspaceCleanupRequest, token: String) async {
        pendingOperation = nil
        operation = BrowserOperation(token: token, phase: "running", title: "正在清理工作区会话", workspace: true)
        send()
        let outcome: BrowserOperation
        do {
            let result = try await sessionOperations().cleanupWorkspace(request)
            let removed = result.items.filter { $0.status == .removed }.count
            let remaining = result.items.filter { $0.status == .remaining }.count
            let unconfirmed = result.items.count - removed - remaining
            let summary = "已删除 \(removed) 条 · 仍保留 \(remaining) 条 · 待确认 \(unconfirmed) 条"
            let labels = result.disambiguatingIDs
            let entries: [BrowserOperation.Entry] = result.stopReason == nil ? [] : result.items.filter { !$0.session.isSubAgentSession }.map { item in
                let status = switch item.status {
                case .removed: "已删除"
                case .remaining: "仍保留"
                case .unconfirmed: "待确认"
                }
                let name = item.session.displayTitle + (labels[item.session.id].map { "  \($0)" } ?? "")
                return BrowserOperation.Entry(title: name, subtitle: status)
            }
            outcome = BrowserOperation(
                token: token, phase: "result", title: result.stopReason == nil ? "工作区会话已清理" : "工作区清理已停止",
                message: [summary, result.stopReason].compactMap { $0 }.joined(separator: "\n\n"),
                path: request.path, workspace: true, entries: entries
            )
        } catch {
            outcome = BrowserOperation(
                token: token, phase: "result", title: "无法完成工作区清理",
                message: (error as? LocalizedError)?.errorDescription ?? "请刷新后重新确认",
                path: request.path, workspace: true
            )
        }
        await presentResult(outcome)
    }

    private func operationFailure(_ error: any Error, token: String, title: String) -> BrowserOperation {
        let outcome = (error as? WindowsOperationError) == .resultUnconfirmed ? "结果待确认" : title
        let message = (error as? LocalizedError)?.errorDescription ?? "请刷新列表并核对会话状态"
        return BrowserOperation(token: token, phase: "result", title: outcome, message: message)
    }

    private func presentResult(_ result: BrowserOperation) async {
        forkTask?.cancel()
        var result = result
        loading = true
        updatesDuringRefresh.removeAll()
        do {
            let connected = try await observation()
            let updated = try await connected.readIndex()
            guard client === connected else { throw AppServerError.disconnected }
            applyCatalog(updated)
        } catch {
            let refreshIssue = "列表刷新失败，请稍后重试"
            result.message = [result.message, refreshIssue].compactMap { $0 }.joined(separator: "\n\n")
        }
        loading = false
        operation = result
        send()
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
            details: catalog.flatMap(makeDetails), reveal: reveal, operation: operation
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
            selected: selection.map { row.id == .item($0) } ?? false, canReorder: Self.dragItem(for: row.id) != nil,
            actions: fields.kind == "workspace" ? workspaceActions : catalog.flatMap {
                catalog in session(for: key, in: catalog).map { actions(for: $0, in: catalog) }
            }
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
                ], actions: workspaceActions
            )
        case .tree(let id):
            guard let entry = catalog.entry(for: id) else { return nil }
            return makeSessionDetails(entry: entry, catalog: catalog)
        }
    }

    private var workspaceActions: BrowserActions {
        BrowserActions(migrationDisabled: "工作区只支持清理会话", deletionDisabled: demo ? "当前会话来源仅供浏览" : nil)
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
            activity: availability, active: state?.isInUse == true, fields: fields,
            actions: session.map { actions(for: $0, in: catalog) }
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
