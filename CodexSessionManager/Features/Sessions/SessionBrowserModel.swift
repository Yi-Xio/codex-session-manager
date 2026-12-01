import Foundation
import Observation
import OSLog

@MainActor
@Observable
final class SessionBrowserModel {
    typealias Selection = SessionCatalog.SidebarItemID
    typealias TreeRowID = SessionCatalog.Directory.TreeRow.ID

    enum Content {
        case loading
        case loaded(SessionCatalog)
        case failed(String?)
    }

    struct CatalogWarning {
        let reason: String
        let lostConnection: Bool
    }

    enum SidebarForkStatus: Equatable {
        case idle
        case resolving
        case incomplete(limitedByResources: Bool)
    }

    private enum OperationResult {
        case session(OperationNotice)
        case workspace(String, WorkspaceCleanupResult)
    }

    private enum OperationRefresh {
        case waitingForCatalog(OperationResult)
        case waitingForAlert(SessionCatalog, resolvingForks: Bool)
    }

    static let operationRefreshWarning = String(localized: "会话列表刷新失败，仍显示上次内容。关闭后可重新刷新")

    struct WorkspaceCleanupBlocker: Identifiable {
        let message: String
        var sessions: [Session] = []

        var id: String { message }
    }

    enum WorkspaceCleanupPresentation {
        case checking(String, UUID)
        case confirming(WorkspaceCleanupRequest)
        case blocked(String, reasons: [WorkspaceCleanupBlocker], preview: WorkspaceCleanupPreview?)
        case running(String)
        case finished(String, WorkspaceCleanupResult, catalogRefreshFailed: Bool)

        var isRunning: Bool {
            if case .running = self { return true }
            return false
        }

        var checkID: UUID? {
            if case .checking(_, let id) = self { return id }
            return nil
        }
    }

    enum OperationRestriction: Equatable {
        case readOnly
        case activityUnconfirmed
        case inUse
        case stillLoaded
        case hasForks
        case protectedReview
        case hasAttachments
        case subAgentInUse
        case subAgentActivityUnconfirmed
        case notInIndex
        case resolvingRelationships
        case archived
        case migrating
        case deleting
        case cleaningWorkspace

        var message: LocalizedStringResource {
            switch self {
            case .readOnly: "只读"
            case .activityUnconfirmed: "会话使用状态待确认"
            case .inUse: "会话使用中"
            case .stillLoaded: "Codex 尚未释放会话"
            case .hasForks: "该会话或其子代理还有分叉会话，无法删除"
            case .protectedReview: "关联 Codex 自动审批记录，无法删除"
            case .hasAttachments: "请先处理附属会话"
            case .subAgentInUse: "子代理仍在使用，暂时无法删除"
            case .subAgentActivityUnconfirmed: "子代理使用状态待确认"
            case .notInIndex: "会话不在索引中，记录待核实"
            case .resolvingRelationships: "正在识别会话关系…"
            case .archived: "请先在 Codex 中恢复已归档的会话"
            case .migrating: "正在迁移工作区…"
            case .deleting: "正在删除会话…"
            case .cleaningWorkspace: "正在清理工作区会话…"
            }
        }
    }

    struct OperationRestrictions {
        let migration: OperationRestriction?
        let deletion: OperationRestriction?
        var rechecksIncompleteRelationships = false

        var deletionHint: LocalizedStringResource {
            if let deletion { return deletion.message }
            return rechecksIncompleteRelationships ? "提交删除前会重新核对分叉关系" : "永久删除会话"
        }
    }

    struct OperationNotice: Identifiable {
        enum Operation {
            case migration, deletion
        }

        enum Outcome {
            case succeeded, failed, unconfirmed
        }

        let id = UUID()
        var operation: Operation = .migration
        let outcome: Outcome
        var message: String

        var title: String {
            switch (operation, outcome) {
            case (.migration, .succeeded): String(localized: "会话迁移成功")
            case (.migration, .failed): String(localized: "会话迁移失败")
            case (.migration, .unconfirmed): String(localized: "会话迁移结果待确认")
            case (.deletion, .succeeded): String(localized: "会话已删除")
            case (.deletion, .failed): String(localized: "无法完成会话删除")
            case (.deletion, .unconfirmed): String(localized: "会话删除结果待确认")
            }
        }
    }

    private let source: any SessionSource
    private let liveSource: (any LiveSessionSource)?
    private let migrationSource: (any SessionMigrationSource)?
    private let deletionSource: (any SessionDeletionSource)?
    private let workspaceCleanupSource: (any WorkspaceCleanupSource)?
    let catalogScope: SessionCatalogScope
    private static let logger = Logger(subsystem: "local.CodexSessionManager", category: "sessions")
    @ObservationIgnored private var activeLoadID: UUID?
    @ObservationIgnored private var liveRefreshes: AsyncStream<Int>.Continuation?
    @ObservationIgnored private var activityDuringCatalogRead: Set<Session.ID>?
    private var hasLiveActivity = false
    private var activityOverrides: [Session.ID: Session.Activity] = [:]
    private var operationRefreshForkStatus: SidebarForkStatus?
    private var operationRefresh: OperationRefresh?
    private(set) var content: Content = .loading
    private(set) var isRefreshing = false
    private(set) var isResolvingForks = false
    private(set) var catalogWarning: CatalogWarning?
    private(set) var refreshRequest = 0
    private(set) var loadRequest = 0
    private(set) var catalogLayoutRevision = 0
    private(set) var operationLayoutRevision = 0
    private(set) var migratingSessionID: Session.ID?
    private(set) var activeDeletionID: Session.ID?
    private(set) var workspaceCleanup: WorkspaceCleanupPresentation?
    var operationNotice: OperationNotice?
    var deletionConfirmation: Session?
    var selection: Selection?

    init(source: any SessionSource) {
        self.source = source
        liveSource = source as? any LiveSessionSource
        migrationSource = source as? any SessionMigrationSource
        deletionSource = source as? any SessionDeletionSource
        workspaceCleanupSource = source as? any WorkspaceCleanupSource
        catalogScope = source.catalogScope
    }

    func refresh() {
        if operationRefresh == nil { operationRefreshForkStatus = nil }
        isRefreshing = true
        catalogWarning = nil
        refreshRequest += 1
        if let liveRefreshes {
            switch liveRefreshes.yield(refreshRequest) {
            case .terminated: self.liveRefreshes = nil
            default: return
            }
        }

        activeLoadID = nil
        if operationRefresh == nil { invalidateLiveActivity() }
        isResolvingForks = false
        loadRequest = refreshRequest
    }

    func refreshForOpening() {
        guard !isRefreshing, !hasOperationPresentation else { return }
        if case .loading = content { return }
        refresh()
    }

    var sidebarForkStatus: SidebarForkStatus {
        if let operationRefreshForkStatus { return operationRefreshForkStatus }
        if isResolvingForks { return .resolving }
        guard case .loaded(let catalog) = content, catalog.hasIncompleteForkMetadata else { return .idle }
        return .incomplete(limitedByResources: catalog.forkMetadataLimitedByResources)
    }

    func prioritizeForks(in workspaces: [String]) async {
        await liveSource?.prioritizeForks(in: workspaces)
    }

    func activity(for session: Session) -> Session.Activity {
        guard liveSource != nil else { return session.activity }
        guard hasLiveActivity else { return .unknown }
        return activityOverrides[session.id] ?? session.activity
    }

    func operationRestrictions(for id: Session.ID) -> OperationRestrictions {
        guard case .loaded(let catalog) = content, let session = catalog.entry(for: .session(id))?.session else {
            return OperationRestrictions(migration: .activityUnconfirmed, deletion: .activityUnconfirmed)
        }

        let statusRestriction = activityRestriction(for: session)
        if let inProgress = operationInProgress {
            return OperationRestrictions(migration: inProgress, deletion: inProgress)
        }
        let migration: OperationRestriction? = if let statusRestriction {
            statusRestriction
        } else if migrationSource?.supportsMigration != true {
            .readOnly
        } else if session.isArchived {
            .archived
        } else {
            nil
        }
        let deletion = statusRestriction ?? deletionRestriction(for: id, in: catalog)
        return OperationRestrictions(
            migration: migration, deletion: deletion,
            // The deletion worker can resolve relationships that the browsing snapshot could not verify.
            rechecksIncompleteRelationships: deletion == nil && catalog.hasIncompleteForkMetadata
        )
    }

    private func deletionRestriction(for id: Session.ID, in catalog: SessionCatalog) -> OperationRestriction? {
        if catalog.hasForkInDeletionScope(of: id) { return .hasForks }
        guard deletionSource != nil else { return .readOnly }
        let subAgents = catalog.subAgents(descendingFrom: id)
        if catalog.hasProtectedReview(of: id) || subAgents.contains(where: { catalog.hasProtectedReview(of: $0.id) }) {
            return .protectedReview
        }
        if catalog.hasAttachments(of: id) || subAgents.contains(where: { catalog.hasAttachments(of: $0.id) }) {
            return .hasAttachments
        }
        let activities = subAgents.map { activity(for: $0) }
        if activities.contains(where: \.isInUse) { return .subAgentInUse }
        if activities.contains(.unknown) { return .subAgentActivityUnconfirmed }
        return isResolvingForks ? .resolvingRelationships : nil
    }

    func migrate(_ selectedSession: Session, to directory: URL) {
        guard !hasOperationPresentation else { return }
        guard let migrationSource, case .loaded(let catalog) = content,
              let session = catalog.sessionsByID[selectedSession.id], session.directory == selectedSession.directory,
              operationRestrictions(for: session.id).migration == nil else {
            operationNotice = OperationNotice(
                outcome: .failed,
                message: String(localized: "会话状态或工作区已变化。请重新选择会话后再试")
            )
            return
        }
        migratingSessionID = session.id
        // The operation outlives the view that presented the directory picker.
        Task {
            let hasDirectoryAccess = directory.startAccessingSecurityScopedResource()
            defer {
                if hasDirectoryAccess { directory.stopAccessingSecurityScopedResource() }
                migratingSessionID = nil
            }
            let notice: OperationNotice
            do {
                let workspace = try await migrationSource.migrate(session, to: directory)
                notice = OperationNotice(
                    outcome: .succeeded,
                    message: String(localized: "新工作区\n\(workspace)\n\n本次仅迁移会话。实际项目文件需要手动迁移。")
                )
            } catch let error as SessionMigrationError {
                notice = OperationNotice(outcome: .unconfirmed, message: error.localizedDescription)
            } catch {
                Self.logger.error("Session migration did not complete")
                notice = OperationNotice(
                    outcome: .failed,
                    message: (error as? LocalizedError)?.errorDescription
                        ?? String(localized: "暂时无法完成迁移。请刷新后查看会话所在的工作区")
                )
            }
            refresh(after: .session(notice))
        }
    }

    func requestDeletion(_ session: Session) {
        guard !hasOperationPresentation, operationRestrictions(for: session.id).deletion == nil else { return }
        deletionConfirmation = session
    }

    var sessionOperationProgress: OperationRestriction? {
        guard operationNotice == nil else { return nil }
        switch operationInProgress {
        case .migrating: return .migrating
        case .deleting: return .deleting
        default: return nil
        }
    }

    func delete(_ confirmedSession: Session) {
        guard operationInProgress == nil, operationNotice == nil, workspaceCleanup == nil else { return }
        let current: Session? = if case .loaded(let catalog) = content {
            catalog.entry(for: .session(confirmedSession.id))?.session
        } else {
            nil
        }
        let matches = current?.directory == confirmedSession.directory && current?.isArchived == confirmedSession.isArchived
            && current?.attachedToID == confirmedSession.attachedToID
        let restriction = matches ? operationRestrictions(for: confirmedSession.id).deletion : nil
        guard let deletionSource, let current, matches, restriction == nil else {
            operationNotice = OperationNotice(
                operation: .deletion, outcome: .failed,
                message: restriction.map { String(localized: $0.message) }
                    ?? String(localized: "会话已变化。请刷新后重新选择")
            )
            return
        }
        activeDeletionID = current.id
        // Finish reading back the operation even if the window closes.
        Task {
            defer { activeDeletionID = nil }
            let notice: OperationNotice
            do {
                try await deletionSource.delete(current)
                notice = OperationNotice(operation: .deletion, outcome: .succeeded, message: "")
            } catch let error as SessionDeletionError {
                notice = OperationNotice(
                    operation: .deletion, outcome: .unconfirmed, message: error.localizedDescription
                )
            } catch {
                Self.logger.error("Session deletion did not complete")
                notice = OperationNotice(
                    operation: .deletion, outcome: .failed,
                    message: (error as? LocalizedError)?.errorDescription ?? String(localized: "请刷新后查看会话状态")
                )
            }
            refresh(after: .session(notice))
        }
    }

    var hasOperationPresentation: Bool {
        isCompletingOperation || workspaceCleanup != nil || operationNotice != nil || deletionConfirmation != nil
    }

    var isCompletingOperation: Bool { operationInProgress != nil }

    func requestWorkspaceCleanup(at path: String) {
        guard selection == .workspace(path), !hasOperationPresentation else { return }
        guard workspaceCleanupSource != nil else {
            workspaceCleanup = .blocked(
                path, reasons: [.init(message: String(localized: "当前会话来源仅供浏览"))], preview: nil
            )
            return
        }
        workspaceCleanup = .checking(path, UUID())
    }

    func checkWorkspaceCleanup(id: UUID) async {
        guard case .checking(let path, let currentID) = workspaceCleanup, currentID == id,
              let workspaceCleanupSource, !Task.isCancelled else { return }
        do {
            let preview = try await workspaceCleanupSource.previewWorkspaceCleanup(at: path)
            guard workspaceCleanup?.checkID == id, !Task.isCancelled else { return }
            let reasons = workspaceCleanupBlockReasons(at: path, preview: preview)
            workspaceCleanup = reasons.isEmpty
                ? .confirming(WorkspaceCleanupRequest(path: path, preview: preview))
                : .blocked(path, reasons: reasons, preview: preview)
        } catch {
            guard workspaceCleanup?.checkID == id, !Task.isCancelled else { return }
            workspaceCleanup = .blocked(
                path, reasons: [.init(message: String(localized: "无法读取工作区会话，请刷新后重试"))], preview: nil
            )
        }
    }

    private func workspaceCleanupBlockReasons(
        at path: String, preview: WorkspaceCleanupPreview
    ) -> [WorkspaceCleanupBlocker] {
        guard selection == .workspace(path), case .loaded(let catalog) = content,
              catalog.workspace(withID: path) != nil else {
            return [.init(message: WorkspaceCleanupPreview.Issue.workspaceChanged.message)]
        }
        guard !isRefreshing, catalogWarning == nil else {
            return [.init(message: String(localized: "会话列表尚未更新，请刷新后重试"))]
        }
        var affectedByIssue: [WorkspaceCleanupPreview.Issue: [Session]] = [:]
        for issue in preview.issues where issue != .projectsUnconfirmed {
            affectedByIssue[issue] = preview.relatedSessionsByIssue[issue, default: []]
        }
        for root in preview.sessions {
            let affected = [root] + preview.descendants[root.id, default: []]
            let activities = affected.compactMap { activityOverrides[$0.id] }
            if activities.contains(where: \.isInUse) { affectedByIssue[.inUse, default: []].append(root) }
            if activities.contains(.unknown) { affectedByIssue[.activityUnconfirmed, default: []].append(root) }
        }
        if affectedByIssue.isEmpty, preview.removalOrder == nil {
            affectedByIssue[.relationshipsUnconfirmed] = []
        }
        return WorkspaceCleanupPreview.Issue.allCases.compactMap { issue in
            guard let affected = affectedByIssue[issue] else { return nil }
            var seen: Set<Session.ID> = []
            return WorkspaceCleanupBlocker(message: issue.message, sessions: affected.filter { seen.insert($0.id).inserted })
        }
    }

    func dismissWorkspaceCleanup() {
        guard workspaceCleanup?.isRunning != true else { return }
        workspaceCleanup = nil
    }

    func confirmWorkspaceCleanup() {
        guard case .confirming(let request) = workspaceCleanup, let workspaceCleanupSource else { return }
        let reasons = workspaceCleanupBlockReasons(at: request.path, preview: request.preview)
        guard reasons.isEmpty else {
            workspaceCleanup = .blocked(request.path, reasons: reasons, preview: request.preview)
            return
        }
        workspaceCleanup = .running(request.path)
        // A write and its readback outlive the confirmation sheet.
        Task {
            let result: WorkspaceCleanupResult
            do {
                result = try await workspaceCleanupSource.cleanupWorkspace(request)
            } catch {
                Self.logger.error("Workspace cleanup did not start")
                result = WorkspaceCleanupResult(
                    items: [], stopReason: (error as? LocalizedError)?.errorDescription
                        ?? String(localized: "无法复核工作区清理范围。请刷新后重新确认")
                )
            }
            refresh(after: .workspace(request.path, result))
        }
    }

    func operationRestrictions(for row: TreeRowID) -> OperationRestrictions {
        switch row {
        case .session(let id):
            operationRestrictions(for: id)
        case .missingParent(_, let id):
            OperationRestrictions(migration: .notInIndex, deletion: missingParentDeletionRestriction(for: id))
        case .forkLink:
            OperationRestrictions(migration: .readOnly, deletion: .readOnly)
        }
    }

    private var operationInProgress: OperationRestriction? {
        if workspaceCleanup?.isRunning == true { return .cleaningWorkspace }
        if migratingSessionID != nil { return .migrating }
        if activeDeletionID != nil { return .deleting }
        if case .waitingForCatalog(.session(let notice))? = operationRefresh {
            return notice.operation == .migration ? .migrating : .deleting
        }
        return nil
    }

    private func activityRestriction(for session: Session) -> OperationRestriction? {
        // Display state is local to the connected server. Codex checks the writer at execution.
        switch activity(for: session) {
        case .running: .inUse
        case .occupied: .stillLoaded
        case .notLoaded: nil
        case .unknown: .activityUnconfirmed
        }
    }

    private func missingParentDeletionRestriction(for id: Session.ID) -> OperationRestriction {
        if case .loaded(let catalog) = content, catalog.hasForkInDeletionScope(of: id) { return .hasForks }
        return .notInIndex
    }

    func load(request: Int) async {
        guard !Task.isCancelled, request == loadRequest else { return }
        let loadID = UUID()
        activeLoadID = loadID
        if case .failed = content {
            content = .loading
        }
        // During an operation, keep the visible activity until the replacement catalog arrives.
        if operationRefresh == nil { invalidateLiveActivity() }
        isRefreshing = true
        isResolvingForks = false
        catalogWarning = nil
        defer {
            if activeLoadID == loadID {
                activeLoadID = nil
                liveRefreshes = nil
                isRefreshing = false
                isResolvingForks = false
                invalidateLiveActivity()
                if case .waitingForCatalog(let result)? = operationRefresh {
                    operationRefresh = nil
                    present(result, catalogRefreshFailed: true)
                }
                endOperationRefreshIfReady()
            }
        }
        do {
            if let liveSource {
                let (refreshes, sender) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
                liveRefreshes?.finish()
                liveRefreshes = sender
                sender.yield(refreshRequest)
                defer { sender.finish() }
                try await liveSource.observeCatalog(refreshes: refreshes) { [weak self] update in
                    await self?.receive(update, for: loadID)
                }
            } else {
                let catalog = try await source.loadCatalog()
                try Task.checkCancellation()
                guard activeLoadID == loadID else { return }
                show(catalog)
            }
        } catch {
            guard !Task.isCancelled, activeLoadID == loadID else { return }
            Self.logger.error("Session catalog refresh failed")
            let message = (error as? LocalizedError)?.errorDescription
            if case .loaded = content {
                catalogWarning = CatalogWarning(
                    reason: message ?? String(localized: "无法读取最新会话"),
                    lostConnection: hasLiveActivity
                )
            } else {
                content = .failed(message)
            }
        }
    }

    private func receive(_ update: SessionCatalogUpdate, for loadID: UUID) {
        guard !Task.isCancelled, activeLoadID == loadID else { return }
        switch update {
        case .readingCatalog(let request):
            if request == refreshRequest { activityDuringCatalogRead = [] }
        case .catalog(let catalog, let request, let resolvingForks):
            guard request == refreshRequest else { return }
            let updated = activityDuringCatalogRead ?? []
            activityOverrides = activityOverrides.filter { updated.contains($0.key) && catalog.sessionsByID[$0.key] != nil }
            activityDuringCatalogRead = nil
            hasLiveActivity = true
            isRefreshing = false
            isResolvingForks = resolvingForks
            show(catalog, resolvingForks: resolvingForks)
        case .forkMetadata(let catalog, let request, let resolvingForks):
            guard request == refreshRequest else { return }
            isResolvingForks = resolvingForks
            show(catalog, resolvingForks: resolvingForks)
        case .activity(let update):
            let catalog: SessionCatalog? = switch (operationRefresh, content) {
            case (.waitingForAlert(let pending, _), _): pending
            case (_, .loaded(let displayed)): displayed
            default: nil
            }
            // A newly indexed session may send a notification before its first snapshot arrives.
            guard activityDuringCatalogRead != nil || catalog?.sessionsByID[update.id] != nil else { return }
            activityOverrides[update.id] = update.activity
            activityDuringCatalogRead?.insert(update.id)
        }
    }

    private func show(_ catalog: SessionCatalog, resolvingForks: Bool = false) {
        switch operationRefresh {
        case .waitingForCatalog(let result):
            switch result {
            case .session:
                operationRefresh = .waitingForAlert(catalog, resolvingForks: resolvingForks)
            case .workspace:
                operationRefresh = nil
                applyOperationCatalog(catalog, resolvingForks: resolvingForks)
            }
            present(result)
        case .waitingForAlert:
            operationRefresh = .waitingForAlert(catalog, resolvingForks: resolvingForks)
        case nil:
            apply(catalog, resolvingForks: resolvingForks)
        }
        endOperationRefreshIfReady()
    }

    private func refresh(after result: OperationResult) {
        operationRefreshForkStatus = sidebarForkStatus
        operationRefresh = .waitingForCatalog(result)
        refresh()
    }

    private func present(_ result: OperationResult, catalogRefreshFailed: Bool = false) {
        switch result {
        case .session(var notice):
            if catalogRefreshFailed {
                let separator = notice.message.isEmpty ? "" : "\n\n"
                notice.message += separator + Self.operationRefreshWarning
            }
            operationNotice = notice
        case .workspace(let path, let outcome):
            workspaceCleanup = .finished(path, outcome, catalogRefreshFailed: catalogRefreshFailed)
        }
    }

    func showOperationUpdate() {
        guard case .waitingForAlert(let catalog, let resolvingForks)? = operationRefresh else { return }
        operationRefresh = nil
        applyOperationCatalog(catalog, resolvingForks: resolvingForks)
        endOperationRefreshIfReady()
    }

    private func endOperationRefreshIfReady() {
        if operationRefresh == nil, !isResolvingForks { operationRefreshForkStatus = nil }
    }

    private func applyOperationCatalog(_ catalog: SessionCatalog, resolvingForks: Bool) {
        operationLayoutRevision += 1
        apply(catalog, resolvingForks: resolvingForks)
    }

    private func apply(_ catalog: SessionCatalog, resolvingForks: Bool) {
        catalogLayoutRevision += 1
        if let selection {
            switch selection {
            case .tree(.missingParent(_, let parent)) where catalog.entry(for: .session(parent)) != nil:
                self.selection = .tree(.session(parent))
            case .tree(.missingParent) where resolvingForks:
                break
            default:
                if catalog.workspaceID(for: selection) == nil {
                    self.selection = nil
                }
            }
        }
        content = .loaded(catalog)
    }

    private func invalidateLiveActivity() {
        guard liveSource != nil else { return }
        hasLiveActivity = false
        activityOverrides.removeAll()
        activityDuringCatalogRead = nil
    }
}
