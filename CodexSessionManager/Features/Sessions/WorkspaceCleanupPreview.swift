import Foundation

struct WorkspaceCleanupPreview: Sendable {
    let sessions: [Session]
    let descendants: [Session.ID: [Session]]
    let projects: [Project]
    let issues: [Issue]
    var relatedSessionsByIssue: [Issue: [Session]] = [:]

    var subAgentCount: Int { descendants.values.reduce(0) { $0 + $1.count } }

    var blockingIssue: Issue? { issues.first { $0 != .projectsUnconfirmed } }

    var removalOrder: [Session]? {
        guard !sessions.isEmpty, blockingIssue == nil else { return nil }
        var rootByID: [Session.ID: Session.ID] = [:]
        for session in sessions {
            guard rootByID.updateValue(session.id, forKey: session.id) == nil else { return nil }
            for child in descendants[session.id, default: []] {
                guard rootByID.updateValue(session.id, forKey: child.id) == nil else { return nil }
            }
        }
        var ownerByChild: [Session.ID: Session.ID] = [:]
        var childCounts: [Session.ID: Int] = [:]
        for child in sessions {
            guard let ownerID = child.attachedToID else { continue }
            guard let owner = rootByID[ownerID] else { return nil }
            ownerByChild[child.id] = owner
            childCounts[owner, default: 0] += 1
        }
        var leaves = sessions.filter { childCounts[$0.id] == nil }
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
        var next = 0
        while next < leaves.count {
            let child = leaves[next]
            next += 1
            if let owner = ownerByChild[child.id], let parent = byID[owner] {
                childCounts[owner, default: 0] -= 1
                if childCounts[owner] == 0 { leaves.append(parent) }
            }
        }
        return leaves.count == sessions.count ? leaves : nil
    }

    func matchesScope(of other: Self) -> Bool {
        Set(sessions.map(\.cleanupIdentity)) == Set(other.sessions.map(\.cleanupIdentity))
            && descendants.mapValues { Set($0.map(\.cleanupIdentity)) }
                == other.descendants.mapValues { Set($0.map(\.cleanupIdentity)) }
    }

    struct Project: Identifiable, Sendable {
        let id: String
        let name: String
        let disposition: Disposition

        enum Disposition: Sendable {
            case outsideRoot
            case outsideMember
            case retainedMember
            case unconfirmed
        }
    }

    enum Issue: CaseIterable, Hashable, Sendable {
        case workspaceChanged
        case fork
        case outsideAttachment
        case outsideCascade
        case protectedReview
        case inUse
        case activityUnconfirmed
        case relationshipsUnconfirmed
        case subAgentScopeUnconfirmed
        case projectsUnconfirmed

        var message: String {
            switch self {
            case .workspaceChanged: String(localized: "该工作区已没有可删除的会话，请刷新列表")
            case .fork: String(localized: "待删会话或其子代理仍有分叉")
            case .outsideAttachment: String(localized: "待删范围涉及其他工作区的附属会话")
            case .outsideCascade: String(localized: "删除会连带影响其他工作区的子代理")
            case .protectedReview: String(localized: "待删会话关联 Codex 自动审批记录")
            case .inUse: String(localized: "待删范围内有会话或子代理仍在使用")
            case .activityUnconfirmed: String(localized: "部分会话或子代理的使用状态无法确认")
            case .relationshipsUnconfirmed: String(localized: "部分会话的关联关系无法确认")
            case .subAgentScopeUnconfirmed: String(localized: "部分子代理的清理范围无法确认")
            case .projectsUnconfirmed: String(localized: "归属无法确认的 Codex 项目记录会保留")
            }
        }
    }
}

struct WorkspaceCleanupRequest: Sendable {
    let path: String
    let preview: WorkspaceCleanupPreview
}

struct WorkspaceCleanupResult: Sendable {
    struct Item: Identifiable, Sendable {
        let session: Session
        let status: Status

        var id: Session.ID { session.id }
    }

    enum Status: Sendable {
        case removed, remaining, unconfirmed
    }

    let items: [Item]
    let stopReason: String?

    var disambiguatingIDs: [Session.ID: String] {
        let visible = items.filter { !$0.session.isSubAgentSession }
        let byTitle = Dictionary(grouping: visible, by: \.session.displayTitle)
        var labels: [Session.ID: String] = [:]
        for group in byTitle.values where group.count > 1 {
            let allowsShortIDs = Set(group.map { $0.id.suffix(8) }).count == group.count
            for item in group {
                labels[item.id] = allowsShortIDs && item.id.count > 8 ? "…\(item.id.suffix(8))" : item.id
            }
        }
        return labels
    }
}

protocol WorkspaceCleanupSource: Sendable {
    func previewWorkspaceCleanup(at path: String) async throws -> WorkspaceCleanupPreview
    func cleanupWorkspace(_ request: WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult
}

extension Session {
    struct CleanupIdentity: Hashable {
        let id: ID
        let directory: String
        let archived: Bool
        let owner: ID?
        let isSubAgent: Bool
    }

    var cleanupIdentity: CleanupIdentity {
        CleanupIdentity(id: id, directory: directory, archived: isArchived, owner: attachedToID,
                        isSubAgent: isSubAgentSession)
    }
}
