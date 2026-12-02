import Foundation
import SessionCore

struct CodexSessionDeletion: Sendable {
    let process: RestrictedCodexSessionProcess
    let version: String
    let scratch: CodexScratch
    let forkMetadata: CodexForkMetadataLoader

    struct Target: Sendable {
        let session: Session
        let rollout: URL
        let identity: CodexRunningIndex.FileIdentity
    }

    struct Scope: Sendable {
        let target: Target
        let descendants: [Session.ID: Target]
    }

    struct Batch: Sendable {
        let directory: URL
        let storage: CodexDeletionStorage
    }

    func remove(_ session: Session, reader: CodexCatalogReader, observer: AppServerConnection) async throws {
        try await withBatch { batch in
            let scope = try await prepareScope(for: session, in: batch, reader: reader, observer: observer)
            try await Self.completeRemoval(submit: { retry in
                try await submit(scope, retry: retry, in: batch, reader: reader, observer: observer)
            }, readBack: {
                try await readBack(scope, storage: batch.storage, reader: reader, observer: observer)
            })
        }
    }

    func withBatch<Result>(_ execute: (Batch) async throws -> Result) async throws -> Result {
        guard let lease = try scratch.acquire() else { throw Failure.busy }
        defer { lease.release() }
        try lease.removeAbandonedBatches()
        let directory = try lease.makeBatch()
        defer { try? lease.removeBatch(named: directory.lastPathComponent) }

        return try await execute(Batch(
            directory: directory, storage: CodexDeletionStorage(home: process.home, sqlite: process.index.directory)
        ))
    }

    func prepareScope(
        for session: Session, in batch: Batch, reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws -> Scope {
        try await checkIndex(reader, on: observer)
        try batch.storage.validateWritableFiles()
        guard !session.isSubAgentSession,
              let entry = try await reader.indexedEntry(session, archived: session.isArchived, on: observer),
              entry.session.directory == session.directory, !entry.session.isSubAgentSession else { throw Failure.changed }
        let target = try prepare(entry, storage: batch.storage)
        let descendants = try await descendantScope(of: session.id, storage: batch.storage, reader: reader, on: observer)
        return Scope(target: target, descendants: descendants)
    }

    func removeOnce(
        _ scope: Scope, in batch: Batch, reader: CodexCatalogReader, observer: AppServerConnection,
        confirmedWorkspaceIDs: Set<Session.ID>
    ) async throws {
        let receipt = try await submit(
            scope, retry: false, in: batch, reader: reader, observer: observer,
            confirmedWorkspaceIDs: confirmedWorkspaceIDs
        )
        if case .rejected(let failure) = receipt { throw failure }
        guard (try? await readBack(scope, storage: batch.storage, reader: reader, observer: observer)) == .removed else {
            throw SessionDeletionError.resultUnconfirmed
        }
    }

    private func prepare(_ entry: CodexCatalogReader.IndexedEntry, storage: CodexDeletionStorage) throws -> Target {
        let session = entry.session
        guard UUID(uuidString: session.id) != nil, let path = entry.path else { throw Failure.changed }
        guard session.activity == .notLoaded else { throw Failure.busy }
        let rollout = URL(fileURLWithPath: path)
        guard let identity = try storage.rolloutIdentity(rollout, session: session) else { throw Failure.changed }
        return Target(session: session, rollout: rollout, identity: identity)
    }

    private func descendantScope(
        of id: Session.ID, storage: CodexDeletionStorage, reader: CodexCatalogReader, on connection: AppServerConnection
    ) async throws -> [Session.ID: Target] {
        var scope: [Session.ID: Target] = [:]
        for entry in try await reader.indexedDescendants(of: id, on: connection) {
            guard !entry.isGuardianReview else { throw Failure.protectedReview }
            let descendant = entry.session.id
            guard descendant != id, entry.session.isSubAgentSession, entry.session.attachedToID == nil,
                  scope[descendant] == nil else { throw Failure.changed }
            scope[descendant] = try prepare(entry, storage: storage)
        }
        return scope
    }

    static func completeRemoval(
        submit: (Bool) async throws -> Receipt, readBack: () async throws -> Readback
    ) async throws {
        let receipt = try await submit(false)
        let result = try? await readBack()
        if result == .removed { return }
        if case .rejected(let reason) = receipt {
            if result == .present { throw reason }
            if reason != .rejected { throw SessionDeletionError.resultUnconfirmed }
        }
        // Codex can leave attachment records or a history lineage after removing the rollout.
        if result == .partiallyRemoved {
            do {
                _ = try await submit(true)
                if try await readBack() == .removed { return }
            } catch {
                throw SessionDeletionError.resultUnconfirmed
            }
        }
        throw SessionDeletionError.resultUnconfirmed
    }

    private func submit(
        _ scope: Scope, retry: Bool, in batch: Batch, reader: CodexCatalogReader, observer: AppServerConnection,
        confirmedWorkspaceIDs: Set<Session.ID>? = nil
    ) async throws -> Receipt {
        let storage = batch.storage
        let target = scope.target
        let session = target.session
        let rollout = target.rollout
        try await checkIndex(reader, on: observer)
        try storage.validateWritableFiles()
        let worker = AppServerConnection()
        do {
            try await process.open(worker, in: batch.directory, fileRules: storage.rules, fileParameters: storage.parameters)
            guard try await reader.initialize(worker, expectedHome: process.home) == version,
                  await reader.runningIndex(on: worker)?.database == process.index.database else {
                throw Failure.storageUnconfirmed
            }
            let (_, pendingForks) = try await reader.readIndex(observer)
            _ = try await forkMetadata.resolve(pendingForks, in: process.home, searchPath: process.searchPath)

            let current = try await descendantScope(of: session.id, storage: storage, reader: reader, on: observer)
            let workerScope = try await descendantScope(of: session.id, storage: storage, reader: reader, on: worker)
            let currentFiles = current.mapValues(\.identity)
            guard currentFiles == workerScope.mapValues(\.identity),
                  retry || currentFiles == scope.descendants.mapValues(\.identity),
                  currentFiles.allSatisfy({ scope.descendants[$0.key]?.identity == $0.value }) else { throw Failure.changed }
            if confirmedWorkspaceIDs != nil {
                let expected = scope.descendants.mapValues(\.session.cleanupIdentity)
                guard current.mapValues(\.session.cleanupIdentity) == expected,
                      workerScope.mapValues(\.session.cleanupIdentity) == expected else { throw Failure.changed }
            }
            for id in [session.id] + Array(current.keys) {
                guard try await reader.indexedAttachmentIDs(of: id, on: worker).isEmpty else { throw Failure.attachedThreads }
            }
            try await Self.recheckDeletionScope(
                of: session.id, descendants: scope.descendants.keys, reader: reader,
                observer: observer, metadata: forkMetadata, home: process.home,
                workspace: confirmedWorkspaceIDs.map { (session.directory, $0) }
            )

            if retry {
                guard try await readBack(
                    scope, storage: storage, reader: reader, observer: observer
                ) == .partiallyRemoved else { throw Failure.changed }
                guard try await entries(for: session, reader: reader, on: worker).isEmpty else { throw Failure.changed }
            } else {
                for connection in [observer, worker] {
                    guard let entry = try await reader.indexedEntry(session, archived: session.isArchived, on: connection),
                          entry.path == rollout.path, entry.session.directory == session.directory,
                          !entry.session.isSubAgentSession else { throw Failure.changed }
                    if confirmedWorkspaceIDs != nil, entry.session.cleanupIdentity != session.cleanupIdentity {
                        throw Failure.changed
                    }
                    guard entry.session.activity == .notLoaded else { throw Failure.busy }
                }
            }
            try await checkIndex(reader, on: observer)
            guard await reader.runningIndex(on: worker)?.database == process.index.database else {
                throw Failure.storageUnconfirmed
            }
            try storage.validateWritableFiles()
            if !retry, try storage.rolloutIdentity(rollout, session: session) != target.identity { throw Failure.changed }
            let receipt = await requestDeletion(session.id, on: worker)
            await worker.closeAndWait()
            return receipt
        } catch {
            await worker.closeAndWait()
            throw error
        }
    }

    static func recheckDeletionScope(
        of id: Session.ID, descendants: some Sequence<Session.ID>, reader: CodexCatalogReader,
        observer: AppServerConnection, metadata: CodexForkMetadataLoader, home: URL,
        workspace: (path: String, ids: Set<Session.ID>)? = nil
    ) async throws {
        // New forks or replaced rollouts can appear while resolving the original metadata snapshot.
        let (catalog, pending) = try await reader.readIndex(observer)
        let origins = try await metadata.cachedOrigins(for: pending, in: home)
        let current = catalog.applyingForkOrigins(origins, isIncomplete: origins.count != pending.count)
        guard current.sessionsByID[id]?.isSubAgentSession != true else { throw Failure.changed }
        if current.hasForkInDeletionScope(of: id) || descendants.contains(where: { current.hasForkInDeletionScope(of: $0) }) {
            throw Failure.forkReference
        }
        if let workspace {
            if workspace.ids.contains(where: current.hasForkInDeletionScope) { throw Failure.forkReference }
            guard !current.sessionsByID.values.contains(where: { session in
                let isConfirmed = workspace.ids.contains(session.id)
                if session.directory == workspace.path {
                    return !isConfirmed || session.attachedToID.map { !workspace.ids.contains($0) } == true
                }
                return isConfirmed || session.attachedToID.map(workspace.ids.contains) == true
            }) else { throw Failure.changed }
        }
        guard !current.hasIncompleteForkMetadata else { throw Failure.relationshipsUnconfirmed }
    }

    func checkIndex(_ reader: CodexCatalogReader, on observer: AppServerConnection) async throws {
        guard await reader.runningIndex(on: observer) == process.index, process.index.database.stillAtPath() else {
            throw Failure.storageUnconfirmed
        }
    }

    private func entries(
        for session: Session, reader: CodexCatalogReader, on connection: AppServerConnection
    ) async throws -> [CodexCatalogReader.IndexedEntry] {
        var found: [CodexCatalogReader.IndexedEntry] = []
        for archived in [false, true] {
            if let entry = try await reader.indexedEntry(session, archived: archived, on: connection) {
                found.append(entry)
            }
        }
        return found
    }

    private func readBack(
        _ scope: Scope, storage: CodexDeletionStorage, reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws -> Readback {
        try await checkIndex(reader, on: observer)
        let state = try await readBack(scope.target, storage: storage, reader: reader, observer: observer)
        if state == .removed {
            guard try await reader.indexedDescendants(of: scope.target.session.id, on: observer).isEmpty else {
                return .unconfirmed
            }
            for descendant in scope.descendants.values {
                guard try await readBack(descendant, storage: storage, reader: reader, observer: observer) == .removed else {
                    return .unconfirmed
                }
            }
        }
        try await checkIndex(reader, on: observer)
        return state
    }

    func readBack(
        _ target: Target, storage: CodexDeletionStorage, reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws -> Readback {
        let found = try await entries(for: target.session, reader: reader, on: observer)
        let rolloutExists = try storage.rolloutIdentity(target.rollout, session: target.session) != nil
        if !found.isEmpty || rolloutExists { return .present }
        return try await Self.readRemainingRecords(for: target.session.id, on: observer)
    }

    static func readRemainingRecords(for id: Session.ID, on observer: AppServerConnection) async throws -> Readback {
        let parameters = ThreadParameters(threadId: id)
        let attachments: Page = try await observer.request("thread/attachment/list", parameters: parameters)
        if !attachments.data.isEmpty || attachments.nextCursor != nil { return .partiallyRemoved }
        do {
            let _: Page = try await observer.request("thread/turns/list", parameters: parameters)
        } catch AppServerError.rejected(let code, let message) where code == -32600 {
            if message?.contains("thread not loaded") == true || message?.contains("no rollout found") == true {
                return .removed
            }
            if message?.contains("invalid paginated history lineage") == true,
               message?.contains("missing source rollout") == true { return .partiallyRemoved }
        }
        return .unconfirmed
    }

    private func requestDeletion(_ id: Session.ID, on worker: AppServerConnection) async -> Receipt {
        do {
            let _: Empty = try await worker.request("thread/delete", parameters: DeleteParameters(threadId: id))
            return .accepted
        } catch AppServerError.rejected(_, let message) {
            let reason: Failure = if message?.contains("active writer") == true {
                .busy
            } else if message?.contains("forked history still references it") == true {
                .forkReference
            } else if message?.contains("attached thread first") == true {
                .attachedThreads
            } else {
                .rejected
            }
            return .rejected(reason)
        } catch {
            return .missing
        }
    }

    enum Receipt {
        case accepted, rejected(Failure), missing
    }

    enum Readback {
        case removed, present, partiallyRemoved, unconfirmed
    }

    enum Failure: LocalizedError, Equatable {
        case busy, changed, storageUnconfirmed, rolloutPathUnsupported
        case forkReference, attachedThreads, protectedReview, relationshipsUnconfirmed, rejected

        var errorDescription: String? {
            switch self {
            case .busy: String(localized: "会话或子代理仍在使用中，或 App 正在处理另一项会话操作")
            case .changed: String(localized: "会话记录或位置已变化。请刷新后重新确认")
            case .storageUnconfirmed: String(localized: "无法确认删除进程使用的会话存储及文件权限")
            case .rolloutPathUnsupported: String(localized: "Codex 返回的会话日志路径格式暂不受支持")
            case .forkReference: String(localized: "该会话或其子代理还有分叉会话，无法删除")
            case .attachedThreads: String(localized: "请先处理该会话或其子代理的附属会话")
            case .protectedReview: String(localized: "会话下仍有 Codex 管理的自动审批记录，无法删除")
            case .relationshipsUnconfirmed: String(localized: "无法确认会话的分叉关系，请刷新后重试")
            case .rejected: String(localized: "Codex 未完成删除。请查看会话状态及本机 Codex 的存储权限")
            }
        }
    }

    private struct DeleteParameters: Encodable, Sendable { let threadId: Session.ID }

    private struct ThreadParameters: Encodable, Sendable {
        let threadId: Session.ID
        let limit = 1
    }

    private struct Empty: Decodable, Sendable {}

    private struct Page: Decodable, Sendable {
        let data: [Empty]
        let nextCursor: String?
    }
}
