import Foundation

struct CodexCatalogReader {
    static let minimumIndexedListVersion = "0.171.0"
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
        // Codex's daemon also identifies the server version from the first user-agent token.
        guard let product = initialization.userAgent?.split(whereSeparator: \.isWhitespace).first else {
            throw AppServerError.invalidResponse
        }
        let parts = product.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { throw AppServerError.invalidResponse }
        let reportedVersion = String(parts[1])
        let release = reportedVersion.prefix { $0 != "+" }.split(
            separator: "-", maxSplits: 1, omittingEmptySubsequences: false
        )
        guard let core = release.first,
              core.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil else {
            throw AppServerError.invalidResponse
        }
        // Default listing can repair the index. Keep the verified minimum for useStateDbOnly.
        let comparison = core.compare(Self.minimumIndexedListVersion, options: .numeric)
        guard comparison != .orderedAscending, comparison != .orderedSame || release.count == 1 else {
            throw AppServerError.unsupportedVersion(reported: reportedVersion, minimum: Self.minimumIndexedListVersion)
        }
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
        let ordinary = try await list(connection, archived: false)
        let archived = try await list(connection, archived: true)
        var threads = ordinary.map { (summary: $0, archived: false) }
            + archived.map { (summary: $0, archived: true) }
        var indexedIDs: Set<Session.ID> = []
        var discoveredOwners: Set<String> = []
        var owners: [Session.ID] = []

        func enqueueOwners(from summaries: [ThreadSummary]) {
            indexedIDs.formUnion(summaries.map(\.id))
            for summary in summaries where summary.canOwnAttachments && discoveredOwners.insert(summary.id).inserted {
                owners.append(summary.id)
            }
            // Codex can query attachments by owner ID even if the owner's index row is missing.
            for summary in summaries {
                for case let reference? in [summary.parentThreadId, summary.forkedFromId] {
                    guard !indexedIDs.contains(reference), UUID(uuidString: reference) != nil,
                          discoveredOwners.insert(reference).inserted else { continue }
                    owners.append(reference)
                }
            }
        }

        enqueueOwners(from: ordinary + archived)
        var nextOwner = 0

        // Attached threads are hidden from the ordinary list and can own attachments themselves.
        while nextOwner < owners.count {
            let owner = owners[nextOwner]
            nextOwner += 1
            for isArchived in [false, true] {
                let attached = try await list(connection, archived: isArchived, attachedTo: owner)
                threads.append(contentsOf: attached.map { (summary: $0, archived: isArchived) })
                enqueueOwners(from: attached)
            }
        }
        guard Set(threads.map { $0.summary.id }).count == threads.count else {
            throw AppServerError.inconsistentCatalog
        }
        try Task.checkCancellation()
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
        var cursor: String?
        var seenCursors: Set<String> = []
        var threads: [ThreadSummary] = []
        repeat {
            let page: ThreadPage = try await connection.request(
                "thread/list",
                parameters: ThreadListParameters(
                    cursor: cursor,
                    limit: pageSize,
                    archived: archived,
                    attachedToThreadId: attachedTo,
                    includedThreadIds: includedIDs,
                    ancestorThreadId: ancestor,
                    projectId: project
                )
            )
            guard page.data.allSatisfy({ $0.attachedToThreadId == attachedTo }) else {
                throw AppServerError.inconsistentCatalog
            }
            threads.append(contentsOf: page.data)
            cursor = page.nextCursor
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw AppServerError.repeatedCursor
            }
        } while cursor != nil
        return threads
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

private struct InitializeParameters: Encodable, Sendable {
    let clientInfo = ClientInfo()
    let capabilities = Capabilities()

    struct ClientInfo: Encodable, Sendable {
        let name = "codex-session-manager"
        let version = "0.1.0"
    }

    struct Capabilities: Encodable, Sendable {
        let experimentalApi = true
    }
}

private struct InitializeResponse: Decodable, Sendable {
    let codexHome: String
    let userAgent: String?
}

private struct ThreadListParameters: Encodable, Sendable {
    let cursor: String?
    let limit: Int
    let archived: Bool
    let attachedToThreadId: String?
    let includedThreadIds: [Session.ID]?
    let ancestorThreadId: Session.ID?
    let projectId: String?
    let useStateDbOnly = true
    let modelProviders: [String] = []
    let sourceKinds = [
        "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
        "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown"
    ]
}

private struct ThreadPage: Decodable, Sendable {
    let data: [ThreadSummary]
    let nextCursor: String?
}

private struct ThreadSummary: Decodable, Sendable {
    let id: String
    let cwd: String
    let name: String?
    let preview: String
    let updatedAt: Int64
    let path: String?
    let forkedFromId: String?
    let parentThreadId: String?
    let attachedToThreadId: String?
    let historyMode: String?
    let status: CodexThreadStatus
    let source: ThreadSource?
    let projectId: String?

    var canOwnAttachments: Bool { historyMode != "legacy" }

    func entry(archived: Bool) -> CodexCatalogReader.IndexedEntry {
        CodexCatalogReader.IndexedEntry(
            session: Session(
                id: id, directory: cwd, title: name, preview: preview, updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedAt)),
                isArchived: archived, forkedFromID: forkedFromId, parentID: parentThreadId,
                attachedToID: attachedToThreadId, activity: status.activity, isSubAgent: source?.isSubAgent == true
            ),
            rollout: IndexedForkRollout(id: id, path: path, isArchived: archived, updatedAt: updatedAt, workspace: cwd),
            isGuardianReview: source?.isGuardianReview == true, projectID: projectId
        )
    }
}

private struct ThreadSource: Decodable, Sendable {
    let isGuardianReview: Bool
    let isSubAgent: Bool

    private enum CodingKeys: String, CodingKey {
        case subAgent, other
    }

    init(from decoder: any Decoder) {
        // Sources and sub-agent kinds can also be strings, such as "cli" and "review".
        let source = try? decoder.container(keyedBy: CodingKeys.self)
        let name = try? decoder.singleValueContainer().decode(String.self)
        let subAgent = try? source?.nestedContainer(keyedBy: CodingKeys.self, forKey: .subAgent)
        let other = try? subAgent?.decode(String.self, forKey: .other)
        isGuardianReview = other == "guardian"
        isSubAgent = source?.contains(.subAgent) == true || name == "subAgent"
    }
}

struct CodexThreadStatus: Decodable, Sendable {
    let type: String

    var activity: Session.Activity {
        switch type {
        case "active": .running
        case "idle": .occupied
        case "notLoaded": .notLoaded
        default: .unknown
        }
    }
}

struct ThreadStatusNotification: Decodable, Sendable {
    let params: Parameters

    struct Parameters: Decodable, Sendable {
        let threadId: String
        let status: CodexThreadStatus

        var update: SessionActivityUpdate { SessionActivityUpdate(id: threadId, activity: status.activity) }
    }
}
