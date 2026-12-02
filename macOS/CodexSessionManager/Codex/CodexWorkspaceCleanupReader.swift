import Foundation
import SessionCore

struct CodexWorkspaceCleanupReader {
    let catalogReader: CodexCatalogReader
    let connection: AppServerConnection
    let forkMetadata: CodexForkMetadataLoader
    let scratch: CodexScratch
    let home: URL
    let searchPath: String

    private typealias Entry = CodexCatalogReader.IndexedEntry
    private typealias Issue = WorkspaceCleanupPreview.Issue

    func preview(at path: String) async throws -> WorkspaceCleanupPreview {
        let indexed = try await catalogReader.indexedEntries(on: connection)
        let (entries, unresolvedForks) = try await resolveForks(in: indexed)
        var targets = entries.filter { isTarget($0, at: path) }.map(\.session)
        var issues: [Issue: Set<Session.ID>] = [:]
        if targets.isEmpty { issues[.workspaceChanged] = [] }
        issues[.relationshipsUnconfirmed] = unresolvedForks

        var known = Dictionary(uniqueKeysWithValues: entries.map { ($0.session.id, $0) })
        var cascade: Set<Session.ID> = []
        var descendantsByTarget: [Session.ID: [Session]] = [:]
        var checkedTargets = 0
        while checkedTargets < targets.count {
            let target = targets[checkedTargets]
            checkedTargets += 1
            let descendants = try await catalogReader.indexedDescendants(of: target.id, on: connection)
            let newDescendants = descendants.filter { known[$0.session.id] == nil }
            if !newDescendants.isEmpty {
                // Ancestor queries can discover owners omitted from the ordinary index.
                let attachments = try await attachmentsUnder(newDescendants, knownIDs: Set(known.keys))
                let attachmentIDs = Set(attachments.map(\.session.id))
                let (additional, unresolved) = try await resolveForks(in: newDescendants + attachments)
                if let unresolved {
                    let subjects = additional.lazy.filter { unresolved.contains($0.session.id) }.map {
                        $0.session.isSubAgentSession ? target.id : $0.session.id
                    }
                    issues[.relationshipsUnconfirmed, default: []].formUnion(subjects)
                }
                for entry in additional where known[entry.session.id] == nil {
                    known[entry.session.id] = entry
                    if attachmentIDs.contains(entry.session.id), isTarget(entry, at: path) {
                        targets.append(entry.session)
                    }
                }
            }
            var seenDescendants: Set<Session.ID> = []
            for descendant in descendants {
                let session = descendant.session
                let isSubAgent = known[session.id]?.session.isSubAgentSession == true || session.isSubAgentSession
                if session.directory != path { issues[.outsideCascade, default: []].insert(target.id) }
                if descendant.isGuardianReview {
                    issues[.protectedReview, default: []].insert(target.id)
                } else if session.id != target.id, isSubAgent, session.attachedToID == nil,
                          seenDescendants.insert(session.id).inserted {
                    if session.directory == path {
                        if cascade.insert(session.id).inserted, let entry = known[session.id] {
                            descendantsByTarget[target.id, default: []].append(entry.session)
                        } else {
                            issues[.subAgentScopeUnconfirmed, default: []].insert(target.id)
                        }
                    }
                } else {
                    issues[.subAgentScopeUnconfirmed, default: []].insert(target.id)
                }
                if let previous = known[session.id], !sameScope(previous, descendant) {
                    issues[.relationshipsUnconfirmed, default: []].insert(target.id)
                }
                recordActivity(session.activity, affecting: target.id, in: &issues)
            }
            recordActivity(target.activity, affecting: target.id, in: &issues)
        }

        let affected = Set(targets.map(\.id)).union(cascade)
        let ownerByAgent = Dictionary(uniqueKeysWithValues: descendantsByTarget.flatMap { owner, descendants in
            descendants.map { ($0.id, owner) }
        })
        for target in targets {
            guard let id = target.attachedToID, !affected.contains(id) else { continue }
            let issue: Issue = known[id] == nil ? .relationshipsUnconfirmed : .outsideAttachment
            issues[issue, default: []].insert(target.id)
            if let owner = known[id], !owner.isGuardianReview, !owner.session.isSubAgentSession {
                issues[issue, default: []].insert(id)
            }
        }
        for entry in known.values {
            let session = entry.session
            if session.directory != path, let owner = session.attachedToID, affected.contains(owner) {
                issues[.outsideAttachment, default: []].insert(ownerByAgent[owner] ?? owner)
                if !entry.isGuardianReview, !session.isSubAgentSession {
                    issues[.outsideAttachment, default: []].insert(session.id)
                }
            }
            if entry.isGuardianReview {
                for case let owner? in [session.parentID, session.attachedToID] where affected.contains(owner) {
                    issues[.protectedReview, default: []].insert(ownerByAgent[owner] ?? owner)
                }
            } else if let source = session.forkTreeParentID, affected.contains(source) {
                issues[.fork, default: []].formUnion([ownerByAgent[source] ?? source, session.id])
            }
        }
        if issues[.subAgentScopeUnconfirmed] == nil, known.values.contains(where: {
            $0.session.directory == path && $0.session.isSubAgentSession && !affected.contains($0.session.id)
                && !$0.isGuardianReview
        }) {
            issues[.subAgentScopeUnconfirmed] = []
        }

        let projects: [WorkspaceCleanupPreview.Project]
        do {
            let result = try await readProjects(at: path, known: known, affected: affected)
            projects = result.projects
            if result.missingRecords { issues[.projectsUnconfirmed] = [] }
        } catch AppServerError.rejected, AppServerError.repeatedCursor, AppServerError.inconsistentCatalog, is DecodingError {
            // A project response only explains retention. Transport failures still invalidate the preview.
            projects = []
            issues[.projectsUnconfirmed] = []
        }
        return WorkspaceCleanupPreview(
            sessions: targets.sorted {
                if $0.updatedAt == $1.updatedAt { return $0.id < $1.id }
                return $0.updatedAt > $1.updatedAt
            },
            descendants: descendantsByTarget, projects: projects,
            issues: Issue.allCases.filter { issues[$0] != nil },
            relatedSessionsByIssue: issues.mapValues { ids in
                let visibleIDs = Set(ids.compactMap { visibleSessionID(for: ownerByAgent[$0] ?? $0, in: known) })
                return visibleIDs.compactMap { known[$0]?.session }.sorted { first, second in
                    let firstIsLocal = first.directory == path
                    if firstIsLocal != (second.directory == path) { return firstIsLocal }
                    return first.id < second.id
                }
            }
        )
    }

    private func isTarget(_ entry: Entry, at path: String) -> Bool {
        entry.session.directory == path && !entry.isGuardianReview && !entry.session.isSubAgentSession
    }

    private func attachmentsUnder(_ descendants: [Entry], knownIDs: Set<Session.ID>) async throws -> [Entry] {
        var owners = descendants.map(\.session.id)
        var discovered = knownIDs.union(owners)
        var attachments: [Entry] = []
        var next = 0
        while next < owners.count {
            let entries = try await catalogReader.indexedAttachments(of: owners[next], on: connection)
            next += 1
            for entry in entries where discovered.insert(entry.session.id).inserted {
                owners.append(entry.session.id)
                attachments.append(entry)
            }
        }
        return attachments
    }

    private func resolveForks(in indexed: [Entry]) async throws -> ([Entry], Set<Session.ID>?) {
        let pending = indexed.compactMap(\.pendingFork)
        var origins = try await forkMetadata.cachedOrigins(for: pending, in: home)
        let missing = pending.filter { origins[$0.id] == nil }
        if !missing.isEmpty {
            // The sidebar owns its loader's running batch and cache.
            let extra = try await CodexForkMetadataLoader(scratch: scratch).resolve(missing, in: home, searchPath: searchPath)
            origins.merge(extra.origins) { current, _ in current }
        }
        let resolved = indexed.map { $0.resolvingFork(with: origins[$0.session.id]) }
        if origins.count == pending.count { return (resolved, nil) }
        let unresolved = Set(pending.lazy.filter { origins[$0.id] == nil }.map(\.id))
        return (resolved, unresolved)
    }

    private func visibleSessionID(for id: Session.ID, in known: [Session.ID: Entry]) -> Session.ID? {
        var current = id
        var visited: Set<Session.ID> = []
        while visited.insert(current).inserted, let entry = known[current], !entry.isGuardianReview {
            if !entry.session.isSubAgentSession { return current }
            guard let parent = entry.session.parentID else { return nil }
            current = parent
        }
        return nil
    }

    private func sameScope(_ first: Entry, _ second: Entry) -> Bool {
        first.session.directory == second.session.directory && first.session.isArchived == second.session.isArchived
            && first.session.attachedToID == second.session.attachedToID && first.projectID == second.projectID
            && first.path == second.path && first.isGuardianReview == second.isGuardianReview
    }

    private func recordActivity(
        _ activity: Session.Activity, affecting id: Session.ID, in issues: inout [Issue: Set<Session.ID>]
    ) {
        if activity.isInUse { issues[.inUse, default: []].insert(id) }
        if activity == .unknown { issues[.activityUnconfirmed, default: []].insert(id) }
    }

    private func readProjects(
        at path: String, known: [Session.ID: Entry], affected: Set<Session.ID>
    ) async throws -> (projects: [WorkspaceCleanupPreview.Project], missingRecords: Bool) {
        let memberProjects = Set(known.values.filter { $0.session.directory == path }.compactMap(\.projectID))
        var cursor: String?
        var seenCursors: Set<String> = []
        var projects: [ProjectRecord] = []
        repeat {
            let page: ProjectPage = try await connection.request(
                "project/list", parameters: ProjectListParameters(cursor: cursor, limit: catalogReader.pageSize)
            )
            projects += page.data
            cursor = page.nextCursor
            if let cursor, !seenCursors.insert(cursor).inserted { throw AppServerError.repeatedCursor }
        } while cursor != nil
        let projectIDs = Set(projects.map(\.id))
        guard projectIDs.count == projects.count else { throw AppServerError.inconsistentCatalog }

        var records: [WorkspaceCleanupPreview.Project] = []
        for summary in projects where summary.roots.contains(where: { $0.path == path }) || memberProjects.contains(summary.id) {
            let disposition: WorkspaceCleanupPreview.Project.Disposition
            do {
                let detail: ProjectResponse = try await connection.request(
                    "project/read", parameters: ProjectReadParameters(projectId: summary.id)
                )
                guard detail.project.id == summary.id else { throw AppServerError.inconsistentCatalog }
                let members = try await catalogReader.indexedProjectMembers(of: summary.id, on: connection)
                let associated = known.values.filter { $0.projectID == summary.id }
                if detail.project.roots.contains(where: { $0.path != path }) {
                    disposition = .outsideRoot
                } else if members.contains(where: { $0.session.directory != path })
                            || associated.contains(where: { $0.session.directory != path }) {
                    disposition = .outsideMember
                } else if associated.contains(where: { !affected.contains($0.session.id) })
                            || members.contains(where: { !affected.contains($0.session.id) }) {
                    disposition = .retainedMember
                } else {
                    // Project membership queries omit persistent attachments whose owner cannot be traced.
                    // Neither supported version exposes an exhaustive membership result.
                    disposition = .unconfirmed
                }
            } catch AppServerError.rejected, AppServerError.repeatedCursor, AppServerError.inconsistentCatalog, is DecodingError {
                disposition = .unconfirmed
            }
            records.append(.init(id: summary.id, name: summary.name, disposition: disposition))
        }
        return (records, !memberProjects.isSubset(of: projectIDs))
    }
}

private struct ProjectListParameters: Encodable, Sendable {
    let cursor: String?
    let limit: Int
}

private struct ProjectReadParameters: Encodable, Sendable {
    let projectId: String
}

private struct ProjectRecord: Decodable, Sendable {
    let id: String
    let name: String
    let roots: [Root]

    struct Root: Decodable, Sendable {
        let path: String
    }
}

private struct ProjectPage: Decodable, Sendable {
    let data: [ProjectRecord]
    let nextCursor: String?
}

private struct ProjectResponse: Decodable, Sendable {
    let project: ProjectRecord
}
