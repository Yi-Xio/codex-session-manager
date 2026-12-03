import Foundation
import SessionCore

extension WindowsSessionOperations {
    struct DeletionTarget: Sendable {
        let session: Session
        let path: String
        let file: WindowsStorageFile
    }

    struct DeletionScope: Sendable {
        let target: DeletionTarget
        let descendants: [DeletionTarget]

        var items: [DeletionTarget] { [target] + descendants }
        var identities: [Session.ID: WindowsStorageFile.Identity] {
            Dictionary(uniqueKeysWithValues: items.map { ($0.session.id, $0.file.identity) })
        }
    }

    func delete(_ session: Session) async throws {
        let lease = try operationLease()
        defer { lease.close() }
        let store = try await storage()
        let scope = try await deletionScope(session, storage: store)
        try await submitDeletion(scope, store: store)
    }

    func deletionScope(_ session: Session, storage: WindowsCodexStorage) async throws -> DeletionScope {
        guard !session.isSubAgentSession,
              let entry = try await observer.indexedThread(session, archived: session.isArchived),
              entry.session(archived: session.isArchived).cleanupIdentity == session.cleanupIdentity else {
            throw WindowsOperationError.changed
        }
        let target = try deletionTarget(entry, archived: session.isArchived, storage: storage)
        var descendants: [DeletionTarget] = []
        var seen: Set<Session.ID> = [session.id]
        for child in try await indexedDescendants(of: session.id) {
            guard seen.insert(child.summary.id).inserted, child.summary.source?.isSubAgent == true,
                  child.summary.source?.isGuardianReview != true, child.summary.attachedToThreadId == nil else {
                throw WindowsOperationError.blocked
            }
            descendants.append(try deletionTarget(child.summary, archived: child.archived, storage: storage))
        }
        return DeletionScope(target: target, descendants: descendants)
    }

    func indexedDescendants(of id: Session.ID) async throws -> [WindowsCodexClient.IndexEntry] {
        let ordinary = try await observer.list(archived: false, ancestor: id)
        let archived = try await observer.list(archived: true, ancestor: id)
        return ordinary.map { ($0, false) } + archived.map { ($0, true) }
    }

    func resolvedCatalog(_ entries: [WindowsCodexClient.IndexEntry], storage: WindowsCodexStorage) async throws -> SessionCatalog {
        let reader = WindowsForkMetadata(home: storage.home, scratch: data, executable: storage.index.executable,
                                        version: storage.version)
        let origins = try await reader.resolve(entries)
        return try WindowsCodexClient.catalog(entries, home: home, origins: origins)
    }

    func submitDeletion(
        _ scope: DeletionScope, store: WindowsCodexStorage, workspaceIDs: Set<Session.ID>? = nil
    ) async throws {
        let receipt = try await dispatchDelete(scope, store: store, workspaceIDs: workspaceIDs, retry: false)
        let result = try? await readDeletion(scope, store: store)
        if result == .removed { return }
        if result == .present, case .rejected(let reason) = receipt { throw reason }
        if result == .partiallyRemoved, workspaceIDs == nil {
            _ = try? await dispatchDelete(scope, store: store, workspaceIDs: nil, retry: true)
            if (try? await readDeletion(scope, store: store)) == .removed { return }
        }
        throw WindowsOperationError.resultUnconfirmed
    }

    private func dispatchDelete(
        _ scope: DeletionScope, store: WindowsCodexStorage, workspaceIDs: Set<Session.ID>?, retry: Bool
    ) async throws -> DeleteReceipt {
        try await withWorker(store) { worker in
            let target = scope.target.session
            let ids = Set(scope.items.map(\.session.id))
            let entries = try await observer.indexedThreads()
            let checked = entries.map(IndexIdentity.init).sorted { $0.id < $1.id }
            let catalog = try await resolvedCatalog(entries, storage: store)
            if ids.contains(where: {
                catalog.hasForkInDeletionScope(of: $0) || catalog.hasProtectedReview(of: $0) || catalog.hasAttachments(of: $0)
            }) { throw WindowsOperationError.blocked }
            guard !catalog.hasIncompleteForkMetadata else { throw WindowsOperationError.relationshipsUnconfirmed }
            if let workspaceIDs {
                guard !workspaceIDs.contains(where: catalog.hasForkInDeletionScope),
                      !catalog.sessionsByID.values.contains(where: { session in
                          let confirmed = workspaceIDs.contains(session.id)
                          return session.directory == target.directory
                              ? !confirmed || session.attachedToID.map { !workspaceIDs.contains($0) } == true
                              : confirmed || session.attachedToID.map(workspaceIDs.contains) == true
                      }) else { throw WindowsOperationError.changed }
            }

            for id in ids {
                let active = try await worker.list(archived: false, attached: id)
                let inactive = try await worker.list(archived: true, attached: id)
                guard active.isEmpty, inactive.isEmpty else { throw WindowsOperationError.blocked }
            }
            if retry {
                guard try await readDeletion(scope, store: store) == .partiallyRemoved,
                      try await indexedDescendants(of: target.id).isEmpty else { throw WindowsOperationError.changed }
            } else {
                let latest = try await deletionScope(target, storage: store)
                guard latest.identities == scope.identities,
                      Set(latest.items.map(\.session.cleanupIdentity)) == Set(scope.items.map(\.session.cleanupIdentity)),
                      try await currentScope(scope, on: worker, storage: store) else {
                    throw WindowsOperationError.changed
                }
            }
            try await verify(store, worker: worker)
            let current = try await observer.indexedThreads().map(IndexIdentity.init).sorted { $0.id < $1.id }
            guard current == checked else { throw WindowsOperationError.changed }
            for item in scope.items {
                let file = try store.file(item.path)
                guard (retry && file == nil) || (!retry && file?.identity == item.file.identity) else {
                    throw WindowsOperationError.changed
                }
            }
            do {
                let _: Empty = try await worker.request("thread/delete", params: ThreadID(threadId: target.id))
                return .accepted
            } catch AppServerError.rejected(_, let reason) {
                if reason?.contains("active writer") == true { return .rejected(.busy) }
                if reason?.contains("forked history") == true || reason?.contains("attached thread") == true {
                    return .rejected(.blocked)
                }
                return .rejected(.rejected)
            } catch {
                return .missing
            }
        }
    }

    private func currentScope(_ scope: DeletionScope, on worker: WindowsCodexClient, storage: WindowsCodexStorage) async throws -> Bool {
        let session = scope.target.session
        guard let current = try await worker.indexedThread(session, archived: session.isArchived),
              try deletionTarget(current, archived: session.isArchived, storage: storage).session.cleanupIdentity ==
                  session.cleanupIdentity else { return false }
        var descendants: [DeletionTarget] = []
        for archived in [false, true] {
            for entry in try await worker.list(archived: archived, ancestor: session.id) {
                guard entry.source?.isGuardianReview != true, entry.source?.isSubAgent == true else { return false }
                descendants.append(try deletionTarget(entry, archived: archived, storage: storage))
            }
        }
        return descendants.count == scope.descendants.count
            && Set(descendants.map(\.session.cleanupIdentity)) == Set(scope.descendants.map(\.session.cleanupIdentity))
            && Set(descendants.map(\.file.identity)) == Set(scope.descendants.map(\.file.identity))
    }

    private func deletionTarget(
        _ entry: ThreadSummary, archived: Bool, storage: WindowsCodexStorage
    ) throws -> DeletionTarget {
        let session = entry.session(archived: archived)
        guard session.activity == .notLoaded else { throw WindowsOperationError.busy }
        let file = try storage.rolloutFile(entry.path, session: session)
        return DeletionTarget(session: session, path: file.path, file: file)
    }

    private func readDeletion(_ scope: DeletionScope, store: WindowsCodexStorage) async throws -> DeletionReadback {
        try await verify(store)
        let root = try await readDeletion(scope.target, store: store, on: observer)
        guard root == .removed else { return root }
        guard try await indexedDescendants(of: scope.target.session.id).isEmpty else { return .unconfirmed }
        for descendant in scope.descendants {
            guard try await readDeletion(descendant, store: store, on: observer) == .removed else { return .unconfirmed }
        }
        try await verify(store)
        return .removed
    }

    func readDeletion(
        _ item: DeletionTarget, store: WindowsCodexStorage, on client: WindowsCodexClient
    ) async throws -> DeletionReadback {
        let session = item.session
        for archived in [false, true] {
            if try await client.indexedThread(session, archived: archived) != nil { return .present }
        }
        let alternate = item.path.hasSuffix(".zst") ? String(item.path.dropLast(4)) : item.path + ".zst"
        if try store.file(item.path) != nil || store.file(alternate) != nil { return .present }
        let params = ThreadID(threadId: session.id)
        let attachments: ItemsPage = try await client.request("thread/attachment/list", params: params)
        if !attachments.data.isEmpty || attachments.nextCursor != nil { return .partiallyRemoved }
        do {
            let _: ItemsPage = try await client.request("thread/turns/list", params: params)
        } catch AppServerError.rejected(let code, let message) where code == -32600 {
            if message?.contains("thread not loaded") == true || message?.contains("no rollout found") == true {
                return .removed
            }
            if message?.contains("invalid paginated history lineage") == true,
               message?.contains("missing source rollout") == true { return .partiallyRemoved }
        }
        return .unconfirmed
    }

    enum DeletionReadback { case present, removed, partiallyRemoved, unconfirmed }

    private enum DeleteReceipt {
        case accepted, missing, rejected(WindowsOperationError)
    }

    private struct ThreadID: Encodable, Sendable {
        let threadId: Session.ID
    }

    private struct ItemsPage: Decodable, Sendable {
        let data: [Item]
        let nextCursor: String?

        struct Item: Decodable, Sendable {}
    }

    private struct IndexIdentity: Equatable {
        let id: Session.ID
        let session: Session.CleanupIdentity
        let fork: Session.ID?
        let parent: Session.ID?
        let path: String?
        let updated: Int64
        let isGuardian: Bool

        init(_ entry: WindowsCodexClient.IndexEntry) {
            id = entry.summary.id
            session = entry.summary.session(archived: entry.archived).cleanupIdentity
            fork = entry.summary.forkedFromId
            parent = entry.summary.parentThreadId
            path = entry.summary.path
            updated = entry.summary.updatedAt
            isGuardian = entry.summary.source?.isGuardianReview == true
        }
    }
}
