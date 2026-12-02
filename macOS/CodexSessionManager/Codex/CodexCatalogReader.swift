import Foundation
import SessionCore

struct CodexCatalogReader {
    static let minimumIndexedListVersion = InitializeResponse.minimumIndexedListVersion
    var pageSize = 100
    var readForkDetailsInIsolatedStore = false

    @discardableResult
    func initialize(_ connection: AppServerConnection, expectedHome: URL) async throws -> String {
        let initialization: InitializeResponse = try await connection.request(
            "initialize", parameters: InitializeParameters()
        )
        guard initialization.codexHome.hasPrefix("/"),
              canonicalDirectoryURL(URL(fileURLWithPath: initialization.codexHome)).path ==
                  canonicalDirectoryURL(expectedHome).path else {
            throw AppServerError.unexpectedHome
        }
        let reportedVersion = try initialization.indexedListVersion()
        try await connection.notifyInitialized()
        return reportedVersion
    }

    func read(_ connection: AppServerConnection) async throws -> SessionCatalog {
        try await readIndex(connection).catalog
    }

    func readIndex(_ connection: AppServerConnection) async throws
        -> (catalog: SessionCatalog, pendingForks: [IndexedForkRollout]) {
        let threads = try await indexedEntries(on: connection)
        let visible = threads.filter { !$0.isGuardianReview }
        let reviews = threads.filter(\.isGuardianReview)
        let pendingForks = visible.compactMap(\.pendingFork)
        // Codex can repair the index during thread/read's fallback. Only isolated stores allow this.
        let origins = readForkDetailsInIsolatedStore
            ? try await readForkOrigins(connection, ids: pendingForks.map(\.id)) : [:]
        let catalog = SessionCatalog(
            sessions: visible.map { $0.resolvingFork(with: origins[$0.session.id]).session },
            hiddenSessionIDs: Set(reviews.map(\.session.id)),
            protectedReviewOwnerIDs: Set(reviews.flatMap {
                [$0.session.parentID, $0.session.attachedToID].compactMap { $0 }
            }),
            hasIncompleteForkMetadata: origins.count != pendingForks.count, availability: directoryAvailability
        )
        return (catalog, pendingForks)
    }

    func indexedEntries(on connection: AppServerConnection) async throws -> [IndexedEntry] {
        let threads = try await CodexThreadIndex.indexedThreads { archived, owner in
            try await list(connection, archived: archived, attachedTo: owner)
        }
        return threads.map { $0.summary.entry(archived: $0.archived) }
    }

    func readForkOrigins(
        _ connection: AppServerConnection, ids: [Session.ID], expectedPaths: [Session.ID: String] = [:]
    ) async throws -> [Session.ID: ForkOrigin] {
        var origins: [Session.ID: ForkOrigin] = [:]
        let concurrentReads = 8
        for start in stride(from: 0, to: ids.count, by: concurrentReads) {
            try await withThrowingTaskGroup(of: (Session.ID, ForkOrigin)?.self) { group in
                for id in ids[start..<min(start + concurrentReads, ids.count)] {
                    group.addTask {
                        do {
                            let response: ForkMetadataResponse = try await connection.request(
                                "thread/read", parameters: ForkMetadataParameters(threadId: id)
                            )
                            guard response.thread.id == id else { throw AppServerError.inconsistentCatalog }
                            if let expectedPath = expectedPaths[id], response.thread.path != expectedPath {
                                return nil
                            }
                            if response.thread.forkedFromId == id { return nil }
                            return (id, ForkOrigin(
                                id: response.thread.forkedFromId,
                                isSubAgent: response.thread.source?.isSubAgent == true,
                                parentID: response.thread.parentThreadId
                            ))
                        } catch AppServerError.rejected(let code, _) where code == -32600 || code == -32603 {
                            // An indexed rollout can be unavailable by the time its metadata is read.
                            return nil
                        }
                    }
                }
                for try await result in group {
                    if let (id, origin) = result { origins[id] = origin }
                }
            }
        }
        return origins
    }

    private func list(
        _ connection: AppServerConnection,
        archived: Bool,
        attachedTo: String? = nil,
        includedIDs: [Session.ID]? = nil,
        ancestor: Session.ID? = nil,
        project: String? = nil
    ) async throws -> [ThreadSummary] {
        try await CodexThreadIndex.list(
            archived: archived, pageSize: pageSize, attachedTo: attachedTo,
            includedIDs: includedIDs, ancestor: ancestor, project: project
        ) { parameters in
            try await connection.request("thread/list", parameters: parameters)
        }
    }

    func indexedSession(_ session: Session, on connection: AppServerConnection) async throws -> Session? {
        try await indexedEntry(session, archived: false, on: connection)?.session
    }

    struct IndexedEntry: Sendable {
        let session: Session
        let rollout: IndexedForkRollout
        let isGuardianReview: Bool
        let projectID: String?

        var path: String? { rollout.path }
        var pendingFork: IndexedForkRollout? { !isGuardianReview && session.forkedFromID == nil ? rollout : nil }

        func resolvingFork(with origin: ForkOrigin?) -> Self {
            guard let origin, origin.isRelevant else { return self }
            return Self(
                session: session.resolvingFork(with: origin), rollout: rollout,
                isGuardianReview: isGuardianReview, projectID: projectID
            )
        }
    }

    func indexedEntry(_ session: Session, archived: Bool, on connection: AppServerConnection) async throws -> IndexedEntry? {
        let matches = try await list(
            connection, archived: archived, attachedTo: session.attachedToID, includedIDs: [session.id]
        )
        guard matches.count <= 1, matches.allSatisfy({ $0.id == session.id }) else {
            throw AppServerError.inconsistentCatalog
        }
        guard let match = matches.first, match.source?.isGuardianReview != true else { return nil }
        return match.entry(archived: archived)
    }

    func indexedDescendants(of id: Session.ID, on connection: AppServerConnection) async throws -> [IndexedEntry] {
        var entries: [IndexedEntry] = []
        for archived in [false, true] {
            let descendants = try await list(connection, archived: archived, ancestor: id)
            entries += descendants.map { $0.entry(archived: archived) }
        }
        return entries
    }

    func indexedAttachmentIDs(of id: Session.ID, on connection: AppServerConnection) async throws -> [Session.ID] {
        try await indexedAttachments(of: id, on: connection).map(\.session.id)
    }

    func indexedAttachments(of id: Session.ID, on connection: AppServerConnection) async throws -> [IndexedEntry] {
        let active = try await list(connection, archived: false, attachedTo: id)
        let archived = try await list(connection, archived: true, attachedTo: id)
        return active.map { $0.entry(archived: false) } + archived.map { $0.entry(archived: true) }
    }

    func indexedProjectMembers(of id: String, on connection: AppServerConnection) async throws -> [IndexedEntry] {
        let active = try await list(connection, archived: false, project: id)
        let archived = try await list(connection, archived: true, project: id)
        let entries = active.map { $0.entry(archived: false) } + archived.map { $0.entry(archived: true) }
        guard entries.allSatisfy({ $0.projectID == id }),
              Set(entries.map(\.session.id)).count == entries.count else {
            throw AppServerError.inconsistentCatalog
        }
        return entries
    }

    func configuredSQLiteDirectory(on connection: AppServerConnection) async throws -> URL? {
        let response: ConfigResponse = try await connection.request("config/read", parameters: ConfigParameters())
        guard let path = response.config.sqliteHome, path.hasPrefix("/"),
              let canonical = canonicalFileSystemPath(URL(fileURLWithPath: path, isDirectory: true)) else {
            return nil
        }
        let directory = URL(fileURLWithPath: canonical, isDirectory: true)
        guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
        return directory
    }

    func runningIndex(on connection: AppServerConnection) async -> CodexRunningIndex? {
        let response: DiagnosticsResponse? = try? await connection.request(
            "server/diagnostics", parameters: DiagnosticsParameters()
        )
        return response.flatMap { CodexRunningIndex.inspect(processID: $0.process.id) }
    }

    private func directoryAvailability(_ path: String) -> SessionCatalog.Directory.Availability {
        do {
            let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            let attributes = try url.resourceValues(forKeys: [.isDirectoryKey])
            switch attributes.isDirectory {
            case true?: return .present
            case false?: return .missing
            case nil: return .unknown
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch let error as POSIXError where error.code == .ENOENT || error.code == .ENOTDIR {
            return .missing
        } catch {
            return .unknown
        }
    }
}

private struct DiagnosticsParameters: Encodable, Sendable {}

private struct DiagnosticsResponse: Decodable, Sendable {
    let process: Process

    struct Process: Decodable, Sendable {
        let id: Int32
    }
}

private struct ConfigParameters: Encodable, Sendable {
    let includeLayers = false
}

private struct ConfigResponse: Decodable, Sendable {
    let config: Config

    struct Config: Decodable, Sendable {
        let sqliteHome: String?

        enum CodingKeys: String, CodingKey {
            case sqliteHome = "sqlite_home"
        }
    }
}

private struct ForkMetadataParameters: Encodable, Sendable {
    let threadId: Session.ID
    let includeTurns = false
}

private struct ForkMetadataResponse: Decodable, Sendable {
    let thread: Thread

    struct Thread: Decodable, Sendable {
        let id: Session.ID
        let forkedFromId: Session.ID?
        let parentThreadId: Session.ID?
        let source: ThreadSource?
        let path: String?
    }
}

private extension ThreadSummary {
    func entry(archived: Bool) -> CodexCatalogReader.IndexedEntry {
        CodexCatalogReader.IndexedEntry(
            session: session(archived: archived),
            rollout: IndexedForkRollout(id: id, path: path, isArchived: archived, updatedAt: updatedAt, workspace: cwd),
            isGuardianReview: source?.isGuardianReview == true, projectID: projectId
        )
    }
}
