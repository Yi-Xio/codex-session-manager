import Foundation
import SessionCore

struct CodexWorkspaceCleanup {
    let deletion: CodexSessionDeletion
    let previewReader: CodexWorkspaceCleanupReader
    let reconnect: @Sendable ([CodexSessionDeletion.Scope], CodexDeletionStorage) async throws -> [WorkspaceCleanupResult.Item]

    func remove(_ request: WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult {
        guard request.preview.removalOrder != nil else { throw CodexSessionDeletion.Failure.changed }
        let reader = previewReader.catalogReader
        let observer = previewReader.connection
        return try await deletion.withBatch { batch in
            try await deletion.checkIndex(reader, on: observer)
            let fresh = try await previewReader.preview(at: request.path)
            guard let order = fresh.removalOrder, fresh.matchesScope(of: request.preview) else {
                throw CodexSessionDeletion.Failure.changed
            }

            var scopes: [CodexSessionDeletion.Scope] = []
            for session in order {
                let scope = try await deletion.prepareScope(for: session, in: batch, reader: reader, observer: observer)
                let actual = Set(scope.descendants.values.map(\.session.cleanupIdentity))
                let confirmed = Set(fresh.descendants[session.id, default: []].map(\.cleanupIdentity))
                guard scope.target.session.cleanupIdentity == session.cleanupIdentity, actual == confirmed else {
                    throw CodexSessionDeletion.Failure.changed
                }
                scopes.append(scope)
            }
            let ids = Set(Self.targets(in: scopes).map(\.session.id))
            var results: [WorkspaceCleanupResult.Item] = []
            for (index, scope) in scopes.enumerated() {
                do {
                    try await deletion.removeOnce(
                        scope, in: batch, reader: reader, observer: observer, confirmedWorkspaceIDs: ids
                    )
                    results += Self.targets(in: [scope]).map { .init(session: $0.session, status: .removed) }
                } catch {
                    let pending = Array(scopes[index...])
                    let verified: [WorkspaceCleanupResult.Item]?
                    do {
                        verified = try await Self.readBack(
                            pending, deletion: deletion, storage: batch.storage, reader: reader, observer: observer
                        )
                    } catch {
                        verified = try? await reconnect(pending, batch.storage)
                    }
                    results += verified ?? Self.targets(in: pending).map { .init(session: $0.session, status: .unconfirmed) }
                    return WorkspaceCleanupResult(
                        items: results,
                        stopReason: (error as? LocalizedError)?.errorDescription
                            ?? String(localized: "Codex 清理中断。请核对读回结果")
                    )
                }
            }
            return WorkspaceCleanupResult(items: results, stopReason: nil)
        }
    }

    static func readBack(
        _ scopes: [CodexSessionDeletion.Scope], deletion: CodexSessionDeletion, storage: CodexDeletionStorage,
        reader: CodexCatalogReader, observer: AppServerConnection
    ) async throws -> [WorkspaceCleanupResult.Item] {
        let database = deletion.process.index.database
        guard await reader.runningIndex(on: observer)?.database == database, database.stillAtPath() else {
            throw CodexSessionDeletion.Failure.storageUnconfirmed
        }
        let entries = try await reader.indexedEntries(on: observer)
        var present = Dictionary(uniqueKeysWithValues: entries.map { ($0.session.id, $0) })
        for scope in scopes {
            let descendants = try await reader.indexedDescendants(of: scope.target.session.id, on: observer)
            for entry in descendants where present[entry.session.id] == nil { present[entry.session.id] = entry }
        }
        var records: [WorkspaceCleanupResult.Item] = []
        for target in targets(in: scopes) {
            let status: WorkspaceCleanupResult.Status
            if let entry = present[target.session.id] {
                if let path = entry.path,
                   (try? storage.rolloutIdentity(URL(fileURLWithPath: path), session: entry.session)) != nil {
                    status = .remaining
                } else {
                    status = .unconfirmed
                }
            } else {
                switch try? await deletion.readBack(target, storage: storage, reader: reader, observer: observer) {
                case .removed: status = .removed
                default: status = .unconfirmed
                }
            }
            records.append(.init(session: target.session, status: status))
        }
        guard await reader.runningIndex(on: observer)?.database == database, database.stillAtPath() else {
            throw CodexSessionDeletion.Failure.storageUnconfirmed
        }
        return records
    }

    private static func targets(in scopes: [CodexSessionDeletion.Scope]) -> [CodexSessionDeletion.Target] {
        scopes.flatMap { [$0.target] + $0.descendants.values.sorted { $0.session.id < $1.session.id } }
    }
}
