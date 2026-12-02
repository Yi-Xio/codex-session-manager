import Foundation

public struct Session: Identifiable, Sendable {
    public let id: String
    public let directory: String
    public let title: String?
    public let preview: String
    public let updatedAt: Date
    public let isArchived: Bool
    public let forkedFromID: String?
    public let parentID: String?
    public let attachedToID: String?
    public let activity: Activity
    public var isSubAgent = false

    public init(
        id: String, directory: String, title: String?, preview: String, updatedAt: Date,
        isArchived: Bool, forkedFromID: String?, parentID: String?, attachedToID: String?,
        activity: Activity, isSubAgent: Bool = false
    ) {
        self.id = id
        self.directory = directory
        self.title = title
        self.preview = preview
        self.updatedAt = updatedAt
        self.isArchived = isArchived
        self.forkedFromID = forkedFromID
        self.parentID = parentID
        self.attachedToID = attachedToID
        self.activity = activity
        self.isSubAgent = isSubAgent
    }

    public var displayTitle: String {
        if let title, !title.isEmpty { return title }
        return preview.isEmpty ? String(localized: "未命名会话") : preview
    }

    public var forkTreeParentID: Session.ID? {
        guard !isSubAgentSession, attachedToID == nil else { return nil }
        return forkedFromID
    }

    public var isSubAgentSession: Bool { isSubAgent || parentID != nil }

    public func resolvingFork(with origin: ForkOrigin) -> Self {
        Self(
            id: id, directory: directory, title: title, preview: preview, updatedAt: updatedAt,
            isArchived: isArchived, forkedFromID: origin.id ?? forkedFromID,
            parentID: parentID ?? origin.parentID, attachedToID: attachedToID, activity: activity,
            isSubAgent: isSubAgent || origin.isSubAgent
        )
    }

    fileprivate var sidebarParentID: Session.ID? {
        let parent = attachedToID ?? forkTreeParentID
        return parent == id ? nil : parent
    }

    public enum Activity: Sendable {
        case running
        case occupied
        case notLoaded
        case unknown

        public var isInUse: Bool {
            self == .running || self == .occupied
        }
    }
}

public struct ForkOrigin: Sendable {
    public let id: Session.ID?
    public var isSubAgent = false
    public var parentID: Session.ID? = nil

    public init(id: Session.ID?, isSubAgent: Bool = false, parentID: Session.ID? = nil) {
        self.id = id
        self.isSubAgent = isSubAgent
        self.parentID = parentID
    }

    public var isRelevant: Bool { id != nil || isSubAgent || parentID != nil }
}

public struct SessionCatalog: Sendable {
    public enum SidebarItemID: Hashable, Sendable {
        case workspace(String)
        case tree(Directory.TreeRow.ID)
    }

    public let directories: [Directory]
    public let sessionsByID: [Session.ID: Session]
    public let forkChildrenByID: [Session.ID: [Session]]
    public let hasIncompleteForkMetadata: Bool
    public let forkMetadataLimitedByResources: Bool
    private let hiddenSessionIDs: Set<Session.ID>
    private let protectedReviewOwnerIDs: Set<Session.ID>
    private let forkProtectedSessionIDs: Set<Session.ID>
    private let attachmentOwnerIDs: Set<Session.ID>
    private let subAgentsByParentID: [Session.ID: [Session]]

    public init(
        sessions: [Session], hiddenSessionIDs: Set<Session.ID> = [],
        protectedReviewOwnerIDs: Set<Session.ID> = [],
        hasIncompleteForkMetadata: Bool = false, forkMetadataLimitedByResources: Bool = false,
        availability: (String) -> Directory.Availability
    ) {
        let sessionsByID = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            first.updatedAt >= second.updatedAt ? first : second
        })
        self.sessionsByID = sessionsByID
        self.hasIncompleteForkMetadata = hasIncompleteForkMetadata
        self.forkMetadataLimitedByResources = forkMetadataLimitedByResources
        self.hiddenSessionIDs = hiddenSessionIDs
        self.protectedReviewOwnerIDs = protectedReviewOwnerIDs
        let sortedSessions = sessionsByID.values.sorted {
            if $0.updatedAt == $1.updatedAt { return $0.id < $1.id }
            return $0.updatedAt > $1.updatedAt
        }
        var forks: [Session.ID: [Session]] = [:]
        var subAgents: [Session.ID: [Session]] = [:]
        for session in sortedSessions {
            if let source = session.forkTreeParentID, source != session.id {
                forks[source, default: []].append(session)
            }
            if let parent = session.parentID, session.attachedToID == nil {
                subAgents[parent, default: []].append(session)
            }
        }
        forkChildrenByID = forks
        attachmentOwnerIDs = Set(sortedSessions.compactMap(\.attachedToID))
        subAgentsByParentID = subAgents
        var protected = Set(forks.keys)
        var pending = Array(protected)
        while let id = pending.popLast() {
            if let parent = sessionsByID[id]?.parentID, protected.insert(parent).inserted {
                pending.append(parent)
            }
        }
        forkProtectedSessionIDs = protected

        let visible = sortedSessions.filter { !$0.isSubAgentSession }
        let visibleSessionsByID = Dictionary(uniqueKeysWithValues: visible.map { ($0.id, $0) })
        let hiddenOrigins = hiddenSessionIDs.union(sessionsByID.keys.filter { visibleSessionsByID[$0] == nil })
        directories = Dictionary(grouping: visible, by: \.directory).map { path, sessions in
            Directory(
                path: path, availability: availability(path), sessions: sessions,
                visibleSessionsByID: visibleSessionsByID, hiddenSessionIDs: hiddenOrigins,
                forkChildrenByID: forks
            )
        }.sorted { $0.path < $1.path }
    }

    public func hasForkInDeletionScope(of id: Session.ID) -> Bool {
        forkProtectedSessionIDs.contains(id)
    }

    public func hasAttachments(of id: Session.ID) -> Bool {
        attachmentOwnerIDs.contains(id)
    }

    public func hasProtectedReview(of id: Session.ID) -> Bool {
        protectedReviewOwnerIDs.contains(id)
    }

    public func subAgents(descendingFrom id: Session.ID) -> [Session] {
        var visited: Set<Session.ID> = [id]
        var pending = subAgentsByParentID[id, default: []]
        var descendants: [Session] = []
        while let child = pending.popLast() {
            guard visited.insert(child.id).inserted else { continue }
            descendants.append(child)
            pending.append(contentsOf: subAgentsByParentID[child.id, default: []])
        }
        return descendants
    }

    public func showsReference(to id: Session.ID) -> Bool {
        !hiddenSessionIDs.contains(id) && sessionsByID[id]?.isSubAgentSession != true
    }

    public func workspace(withID id: String) -> Directory? {
        directories.first { $0.id == id }
    }

    public func workspaceID(for item: SidebarItemID) -> String? {
        switch item {
        case .workspace(let id):
            workspace(withID: id)?.id
        case .tree(let row):
            entry(for: row)?.workspace
        }
    }

    public func entry(for rowID: Directory.TreeRow.ID) -> Directory.TreeRow.Entry? {
        switch rowID {
        case .session(let id):
            sessionsByID[id].flatMap { $0.isSubAgentSession ? nil : .session($0) }
        case .missingParent(let workspaceID, _):
            workspace(withID: workspaceID)?.treeRows.first { $0.id == rowID }?.entry
        case .forkLink:
            nil
        }
    }

    public func directChildren(of rowID: Directory.TreeRow.ID, in workspaceID: String) -> [Session] {
        guard let directory = workspace(withID: workspaceID) else { return [] }
        return directory.treeRows.compactMap { $0.parentRowID == rowID ? $0.session : nil }
    }

    public func applyingForkOrigins(
        _ origins: [Session.ID: ForkOrigin], isIncomplete: Bool, limitedByResources: Bool = false
    ) -> SessionCatalog {
        guard !origins.isEmpty || isIncomplete != hasIncompleteForkMetadata
                || limitedByResources != forkMetadataLimitedByResources else { return self }
        let availability = Dictionary(uniqueKeysWithValues: directories.map { ($0.path, $0.availability) })
        let sessions = sessionsByID.values.map { session in
            guard let origin = origins[session.id], origin.isRelevant else { return session }
            return session.resolvingFork(with: origin)
        }
        return SessionCatalog(
            sessions: sessions, hiddenSessionIDs: hiddenSessionIDs,
            protectedReviewOwnerIDs: protectedReviewOwnerIDs,
            hasIncompleteForkMetadata: isIncomplete, forkMetadataLimitedByResources: limitedByResources
        ) { availability[$0] ?? .unknown }
    }

    public struct Directory: Identifiable, Sendable {
        public let path: String
        public let availability: Availability
        public let sessions: [Session]
        public let treeRows: [TreeRow]

        public var id: String { path }
        public var name: String { (path as NSString).lastPathComponent }

        public init(
            path: String, availability: Availability, sessions: [Session],
            visibleSessionsByID: [Session.ID: Session] = [:], hiddenSessionIDs: Set<Session.ID> = [],
            forkChildrenByID: [Session.ID: [Session]] = [:]
        ) {
            self.path = path
            self.availability = availability
            self.sessions = sessions
            treeRows = Self.makeTreeRows(
                sessions, in: path, visibleSessionsByID: visibleSessionsByID, hiddenSessionIDs: hiddenSessionIDs,
                forkChildrenByID: forkChildrenByID
            )
        }

        public func visibleTreeRows(collapsing collapsed: Set<TreeRow.ID>) -> [TreeRow] {
            guard !collapsed.isEmpty else { return treeRows }
            var closedDepth: Int?
            return treeRows.filter { row in
                if let closedDepth, row.depth > closedDepth { return false }
                closedDepth = collapsed.contains(row.id) ? row.depth : nil
                return true
            }
        }

        public func ancestorRowIDs(of sessionID: Session.ID) -> Set<TreeRow.ID> {
            guard let index = treeRows.firstIndex(where: { $0.id == .session(sessionID) }) else { return [] }
            var depth = treeRows[index].depth
            var ancestors: Set<TreeRow.ID> = []
            for row in treeRows[..<index].reversed() where row.depth < depth {
                ancestors.insert(row.id)
                depth = row.depth
                if depth == 0 { break }
            }
            return ancestors
        }

        public struct TreeRow: Identifiable, Sendable {
            public enum ID: Hashable, Sendable {
                case session(Session.ID)
                case missingParent(workspace: String, parent: Session.ID)
                case forkLink(Session.ID)

                public var sessionID: Session.ID {
                    switch self {
                    case .session(let id), .missingParent(_, let id), .forkLink(let id): id
                    }
                }
            }

            public enum Entry: Sendable {
                case session(Session)
                case missingParent(workspace: String, parent: Session.ID)
                case forkLink(workspace: String, target: Session)

                public var id: ID {
                    switch self {
                    case .session(let session): .session(session.id)
                    case .missingParent(let workspace, let parent): .missingParent(workspace: workspace, parent: parent)
                    case .forkLink(_, let target): .forkLink(target.id)
                    }
                }

                public var workspace: String {
                    switch self {
                    case .session(let session): session.directory
                    case .missingParent(let workspace, _), .forkLink(let workspace, _): workspace
                    }
                }

                public var session: Session? {
                    if case .session(let session) = self { return session }
                    return nil
                }
            }

            public let entry: Entry
            public let parentRowID: ID?
            public let depth: Int
            public let continuingLevels: IndexSet
            public let hasNextSibling: Bool
            public let childCount: Int
            public let crossWorkspaceForkSource: Session?

            public var id: ID { entry.id }

            public var session: Session? { entry.session }
        }

        private static func makeTreeRows(
            _ sessions: [Session], in workspace: String,
            visibleSessionsByID: [Session.ID: Session], hiddenSessionIDs: Set<Session.ID>,
            forkChildrenByID: [Session.ID: [Session]]
        ) -> [TreeRow] {
            let localIDs = Set(sessions.map(\.id))
            var relatedChildren: [Session.ID: [Session.ID]] = [:]
            for session in sessions {
                if let parent = session.sidebarParentID {
                    relatedChildren[parent, default: []].append(session.id)
                }
            }
            let missingParents = Set(relatedChildren.keys.filter {
                !localIDs.contains($0) && visibleSessionsByID[$0] == nil && !hiddenSessionIDs.contains($0)
            })
            // Preserve the placement of other attachments while building the visible branch of a missing parent.
            var missingBranchSessions: Set<Session.ID> = []
            var pendingParents = Array(missingParents)
            while let parent = pendingParents.popLast() {
                for child in relatedChildren[parent] ?? [] where missingBranchSessions.insert(child).inserted {
                    pendingParents.append(child)
                }
            }

            var roots: [TreeRow.Entry] = []
            var children: [TreeRow.ID: [TreeRow.Entry]] = [:]
            var insertedMissingParents: Set<Session.ID> = []
            for session in sessions {
                let entry = TreeRow.Entry.session(session)
                if let parent = session.sidebarParentID, missingParents.contains(parent) {
                    let missing = TreeRow.Entry.missingParent(workspace: workspace, parent: parent)
                    if insertedMissingParents.insert(parent).inserted { roots.append(missing) }
                    children[missing.id, default: []].append(entry)
                } else if let parent = session.sidebarParentID, localIDs.contains(parent),
                          session.forkTreeParentID != nil || missingBranchSessions.contains(session.id) {
                    children[.session(parent), default: []].append(entry)
                } else {
                    roots.append(entry)
                }
            }
            for source in sessions {
                for target in forkChildrenByID[source.id, default: []] where target.directory != workspace {
                    children[.session(source.id), default: []].append(.forkLink(workspace: workspace, target: target))
                }
            }
            var rows: [TreeRow] = []
            var visited: Set<TreeRow.ID> = []
            // Walk roots first, then make sure incomplete or cyclic relationships cannot hide a row.
            for root in roots + sessions.map(TreeRow.Entry.session) where !visited.contains(root.id) {
                var pending: [(
                    entry: TreeRow.Entry, parent: TreeRow.ID?, depth: Int, lines: IndexSet, hasNextSibling: Bool
                )] = [
                    (root, nil, 0, [], false)
                ]
                while let row = pending.popLast() {
                    guard visited.insert(row.entry.id).inserted else { continue }
                    let unvisited = children[row.entry.id]?.filter { !visited.contains($0.id) } ?? []
                    let crossWorkspaceForkSource = row.entry.session?.forkTreeParentID.flatMap { source in
                        localIDs.contains(source) ? nil : visibleSessionsByID[source]
                    }
                    rows.append(TreeRow(
                        entry: row.entry, parentRowID: row.parent, depth: row.depth, continuingLevels: row.lines,
                        hasNextSibling: row.hasNextSibling, childCount: unvisited.count,
                        crossWorkspaceForkSource: crossWorkspaceForkSource
                    ))
                    var lines = row.lines
                    if row.depth > 0, row.hasNextSibling { lines.insert(row.depth - 1) }
                    for (index, child) in unvisited.enumerated().reversed() {
                        pending.append((child, row.entry.id, row.depth + 1, lines, index + 1 < unvisited.count))
                    }
                }
            }
            return rows
        }

        public enum Availability: Sendable {
            case present
            case missing
            case unknown
        }
    }
}

public enum SessionCatalogScope: Sendable {
    case demo
    case indexed
}

public protocol SessionSource: Sendable {
    var catalogScope: SessionCatalogScope { get }
    func loadCatalog() async throws -> SessionCatalog
}

public protocol SessionMigrationSource: Sendable {
    var supportsMigration: Bool { get }
    func migrate(_ session: Session, to directory: URL) async throws -> String
}

public protocol SessionDeletionSource: Sendable {
    func delete(_ session: Session) async throws
}

public enum SessionDeletionError: LocalizedError {
    case resultUnconfirmed

    public var errorDescription: String? {
        String(localized: "暂时无法确认是否已完全删除。请刷新查看；如会话仍在列表中，可以重新确认后重试")
    }
}

public enum SessionMigrationError: LocalizedError {
    case resultUnconfirmed

    public var errorDescription: String? {
        String(localized: "暂时无法确认迁移结果。请刷新查看会话所在的工作区")
    }
}

public protocol LiveSessionSource: SessionSource {
    func observeCatalog(
        refreshes: AsyncStream<Int>, receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async throws
    func prioritizeForks(in workspaces: [String]) async
}

extension LiveSessionSource {
    public func prioritizeForks(in workspaces: [String]) async {}
}

public struct SessionActivityUpdate: Sendable {
    public let id: Session.ID
    public let activity: Session.Activity

    public init(id: Session.ID, activity: Session.Activity) {
        self.id = id
        self.activity = activity
    }
}

public enum SessionCatalogUpdate: Sendable {
    case readingCatalog(Int)
    case catalog(SessionCatalog, request: Int, resolvingForks: Bool = false)
    case forkMetadata(SessionCatalog, request: Int, resolvingForks: Bool = false)
    case activity(SessionActivityUpdate)
}
