import Foundation
import SessionCore

extension WindowsSessionOperations {
    func previewWorkspace(at path: String) async throws -> WorkspaceCleanupPreview {
        try await previewWorkspace(at: path, store: storage())
    }

    private func previewWorkspace(at path: String, store: WindowsCodexStorage) async throws -> WorkspaceCleanupPreview {
        typealias Issue = WorkspaceCleanupPreview.Issue
        let indexed = try await observer.indexedThreads()
        var entries = Dictionary(uniqueKeysWithValues: indexed.map { ($0.summary.id, $0) })
        var targets = indexed.compactMap { entry -> Session? in
            guard entry.summary.cwd == path, entry.summary.source?.isGuardianReview != true,
                  entry.summary.source?.isSubAgent != true else { return nil }
            return entry.summary.session(archived: entry.archived)
        }.sorted {
            $0.updatedAt == $1.updatedAt ? $0.id < $1.id : $0.updatedAt > $1.updatedAt
        }
        if targets.isEmpty { return WorkspaceCleanupPreview(sessions: [], descendants: [:], projects: [], issues: [.workspaceChanged]) }

        var descendants: [Session.ID: [Session]] = [:]
        var rootsForAgent: [Session.ID: Session.ID] = [:]
        var issues: [Issue: Set<Session.ID>] = [:]
        var owners: [Session.ID] = []
        var nextOwner = 0
        var nextTarget = 0
        while nextTarget < targets.count || nextOwner < owners.count {
            if nextTarget < targets.count {
                let target = targets[nextTarget]
                nextTarget += 1
                for entry in try await indexedDescendants(of: target.id) {
                    let child = entry.summary.session(archived: entry.archived)
                    if let indexed = entries[child.id], !sameEntry(entry, indexed) {
                        throw AppServerError.inconsistentCatalog
                    }
                    if entries[child.id] == nil { owners.append(child.id) }
                    entries[child.id] = entry
                    if entry.summary.source?.isGuardianReview == true {
                        issues[.protectedReview, default: []].insert(target.id)
                    } else if !child.isSubAgentSession || child.id == target.id || rootsForAgent[child.id] != nil {
                        issues[.subAgentScopeUnconfirmed, default: []].insert(target.id)
                    } else {
                        rootsForAgent[child.id] = target.id
                        descendants[target.id, default: []].append(child)
                        if child.directory != path { issues[.outsideCascade, default: []].insert(target.id) }
                    }
                }
            } else {
                let owner = owners[nextOwner]
                nextOwner += 1
                for archived in [false, true] {
                    for child in try await observer.list(archived: archived, attached: owner) {
                        if let known = entries[child.id] {
                            guard sameEntry(known, (child, archived)) else { throw AppServerError.inconsistentCatalog }
                            continue
                        }
                        entries[child.id] = (child, archived)
                        owners.append(child.id)
                        if child.cwd == path && child.source?.isSubAgent != true && child.source?.isGuardianReview != true {
                            targets.append(child.session(archived: archived))
                        }
                    }
                }
            }
        }
        let catalog = try await resolvedCatalog(Array(entries.values), storage: store)
        if catalog.hasIncompleteForkMetadata { issues[.relationshipsUnconfirmed, default: []] = [] }
        let affected = Set(targets.map(\.id)).union(rootsForAgent.keys)
        for item in targets + descendants.values.flatMap({ $0 }) {
            let root = rootsForAgent[item.id] ?? item.id
            if item.activity.isInUse { issues[.inUse, default: []].insert(root) }
            if item.activity == .unknown { issues[.activityUnconfirmed, default: []].insert(root) }
            if let owner = item.attachedToID, !affected.contains(owner) {
                issues[.outsideAttachment, default: []].formUnion([root, owner])
            }
            if catalog.hasProtectedReview(of: item.id) { issues[.protectedReview, default: []].insert(root) }
        }
        for session in catalog.sessionsByID.values {
            if let source = session.forkTreeParentID, affected.contains(source) {
                issues[.fork, default: []].formUnion([rootsForAgent[source] ?? source, session.id])
            }
            if session.directory != path, let owner = session.attachedToID, affected.contains(owner) {
                issues[.outsideAttachment, default: []].formUnion([rootsForAgent[owner] ?? owner, session.id])
            }
            if session.directory == path, session.isSubAgentSession, !affected.contains(session.id) {
                issues[.subAgentScopeUnconfirmed, default: []] = []
            }
        }
        try await verify(store)
        return WorkspaceCleanupPreview(
            sessions: targets, descendants: descendants, projects: [],
            issues: Issue.allCases.filter { issues[$0] != nil },
            relatedSessionsByIssue: issues.mapValues { ids in
                ids.sorted().compactMap { catalog.sessionsByID[$0] }.filter { !$0.isSubAgentSession }
            }
        )
    }

    func cleanupWorkspace(_ request: WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult {
        let lease = try operationLease()
        defer { lease.close() }
        let store = try await storage()
        let current = try await previewWorkspace(at: request.path, store: store)
        guard current.matchesScope(of: request.preview), let order = current.removalOrder else {
            throw WindowsOperationError.changed
        }
        var scopes: [DeletionScope] = []
        for session in order {
            let scope = try await deletionScope(session, storage: store)
            guard Set(scope.descendants.map(\.session.cleanupIdentity)) ==
                Set(current.descendants[session.id, default: []].map(\.cleanupIdentity)) else {
                throw WindowsOperationError.changed
            }
            scopes.append(scope)
        }
        var remaining = Set(scopes.flatMap(\.items).map(\.session.id))
        var results: [WorkspaceCleanupResult.Item] = []
        for (index, scope) in scopes.enumerated() {
            do {
                try await submitDeletion(scope, store: store, workspaceIDs: remaining)
                remaining.subtract(scope.items.map(\.session.id))
                results += scope.items.map { .init(session: $0.session, status: .removed) }
            } catch {
                results += await readRemaining(scopes[index...].flatMap(\.items), store: store)
                let reason = (error as? LocalizedError)?.errorDescription ?? "Codex 清理中断，请核对读回结果"
                return WorkspaceCleanupResult(items: results, stopReason: reason)
            }
        }
        return WorkspaceCleanupResult(items: results, stopReason: nil)
    }

    private func readRemaining(_ pending: [DeletionTarget], store: WindowsCodexStorage) async -> [WorkspaceCleanupResult.Item] {
        let reader = try? await readbackConnection(store)
        var results: [WorkspaceCleanupResult.Item] = []
        for item in pending {
            let state: DeletionReadback?
            if let reader { state = try? await readDeletion(item, store: store, on: reader) }
            else { state = nil }
            let status: WorkspaceCleanupResult.Status = switch state {
            case .removed: .removed
            case .present: .remaining
            default: .unconfirmed
            }
            results.append(.init(session: item.session, status: status))
        }
        return results
    }

    private func sameEntry(_ first: WindowsCodexClient.IndexEntry, _ second: WindowsCodexClient.IndexEntry) -> Bool {
        first.summary.session(archived: first.archived).cleanupIdentity ==
            second.summary.session(archived: second.archived).cleanupIdentity
            && first.summary.path == second.summary.path && first.summary.projectId == second.summary.projectId
            && first.summary.source?.isGuardianReview == second.summary.source?.isGuardianReview
    }
}
