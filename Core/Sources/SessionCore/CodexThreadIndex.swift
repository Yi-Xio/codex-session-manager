import Foundation

public struct InitializeParameters: Encodable, Sendable {
    public init() {}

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

public struct InitializeResponse: Decodable, Sendable {
    public let codexHome: String
    public let userAgent: String?

    public static let minimumIndexedListVersion = "0.171.0"

    public func indexedListVersion() throws -> String {
        // Codex's daemon also identifies the server version from the first user-agent token.
        guard let product = userAgent?.split(whereSeparator: \.isWhitespace).first else {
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
        return reportedVersion
    }
}

public struct ThreadListParameters: Encodable, Sendable {
    public init(
        cursor: String?, limit: Int, archived: Bool, attachedToThreadId: String? = nil,
        includedThreadIds: [Session.ID]? = nil, ancestorThreadId: Session.ID? = nil, projectId: String? = nil
    ) {
        self.cursor = cursor
        self.limit = limit
        self.archived = archived
        self.attachedToThreadId = attachedToThreadId
        self.includedThreadIds = includedThreadIds
        self.ancestorThreadId = ancestorThreadId
        self.projectId = projectId
    }

    let cursor: String?
    let limit: Int
    let archived: Bool
    public let attachedToThreadId: String?
    let includedThreadIds: [Session.ID]?
    let ancestorThreadId: Session.ID?
    public let projectId: String?
    let useStateDbOnly = true
    let modelProviders: [String] = []
    let sourceKinds = [
        "cli", "vscode", "exec", "appServer", "subAgent", "subAgentReview",
        "subAgentCompact", "subAgentThreadSpawn", "subAgentOther", "unknown"
    ]
}

public struct ThreadPage: Decodable, Sendable {
    public let data: [ThreadSummary]
    public let nextCursor: String?
}

public struct ThreadSummary: Decodable, Sendable {
    public let id: String
    public let cwd: String
    public let name: String?
    public let preview: String
    public let updatedAt: Int64
    public let path: String?
    public let forkedFromId: String?
    public let parentThreadId: String?
    public let attachedToThreadId: String?
    public let historyMode: String?
    public let status: CodexThreadStatus
    public let source: ThreadSource?
    public let projectId: String?

    public var canOwnAttachments: Bool { historyMode != "legacy" }

    public func session(archived: Bool) -> Session {
        Session(
            id: id, directory: cwd, title: name, preview: preview, updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedAt)),
            isArchived: archived, forkedFromID: forkedFromId, parentID: parentThreadId,
            attachedToID: attachedToThreadId, activity: status.activity, isSubAgent: source?.isSubAgent == true
        )
    }

}

public struct ThreadSource: Decodable, Sendable {
    public let isGuardianReview: Bool
    public let isSubAgent: Bool

    private enum CodingKeys: String, CodingKey {
        case subAgent, other
    }

    public init(from decoder: any Decoder) {
        // Sources and sub-agent kinds can also be strings, such as "cli" and "review".
        let source = try? decoder.container(keyedBy: CodingKeys.self)
        let name = try? decoder.singleValueContainer().decode(String.self)
        let subAgent = try? source?.nestedContainer(keyedBy: CodingKeys.self, forKey: .subAgent)
        let other = try? subAgent?.decode(String.self, forKey: .other)
        isGuardianReview = other == "guardian"
        isSubAgent = source?.contains(.subAgent) == true || name == "subAgent"
    }
}

public struct CodexThreadStatus: Decodable, Sendable {
    public let type: String

    public var activity: Session.Activity {
        switch type {
        case "active": .running
        case "idle": .occupied
        case "notLoaded": .notLoaded
        default: .unknown
        }
    }
}

public struct ThreadStatusNotification: Decodable, Sendable {
    public let params: Parameters

    public struct Parameters: Decodable, Sendable {
        public let threadId: String
        public let status: CodexThreadStatus

        public var update: SessionActivityUpdate { SessionActivityUpdate(id: threadId, activity: status.activity) }
    }
}

public enum CodexThreadIndex {
    public static func list(
        archived: Bool, pageSize: Int = 100, attachedTo: String? = nil, includedIDs: [Session.ID]? = nil,
        ancestor: Session.ID? = nil, project: String? = nil,
        fetch: @Sendable (ThreadListParameters) async throws -> ThreadPage
    ) async throws -> [ThreadSummary] {
        var cursor: String?
        var seenCursors: Set<String> = []
        var threads: [ThreadSummary] = []
        repeat {
            let page = try await fetch(
                ThreadListParameters(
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

    public static func indexedThreads(
        list: @Sendable (Bool, Session.ID?) async throws -> [ThreadSummary]
    ) async throws -> [(summary: ThreadSummary, archived: Bool)] {
        let ordinary = try await list(false, nil)
        let archived = try await list(true, nil)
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
                let attached = try await list(isArchived, owner)
                threads.append(contentsOf: attached.map { (summary: $0, archived: isArchived) })
                enqueueOwners(from: attached)
            }
        }
        guard Set(threads.map { $0.summary.id }).count == threads.count else {
            throw AppServerError.inconsistentCatalog
        }
        try Task.checkCancellation()
        return threads
    }
}
