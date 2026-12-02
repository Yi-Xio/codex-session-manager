public enum SessionOperationPolicy {
    public enum Restriction: Equatable, Sendable {
        case readOnly
        case activityUnconfirmed
        case inUse
        case stillLoaded
        case hasForks
        case protectedReview
        case hasAttachments
        case subAgentInUse
        case subAgentActivityUnconfirmed
        case notInIndex
        case resolvingRelationships
        case archived
        case migrating
        case deleting
        case cleaningWorkspace
    }

    public static func restrictions(
        for session: Session, in catalog: SessionCatalog, canMigrate: Bool, canDelete: Bool,
        resolvingForks: Bool, activity: (Session) -> Session.Activity
    ) -> (migration: Restriction?, deletion: Restriction?) {
        let statusRestriction = activityRestriction(for: activity(session))
        let migration: Restriction? = if let statusRestriction {
            statusRestriction
        } else if !canMigrate {
            .readOnly
        } else if session.isArchived {
            .archived
        } else {
            nil
        }
        let deletion = statusRestriction ?? deletionRestriction(
            for: session.id, in: catalog, canDelete: canDelete, resolvingForks: resolvingForks, activity: activity
        )
        return (migration, deletion)
    }

    private static func deletionRestriction(
        for id: Session.ID, in catalog: SessionCatalog, canDelete: Bool, resolvingForks: Bool,
        activity: (Session) -> Session.Activity
    ) -> Restriction? {
        if catalog.hasForkInDeletionScope(of: id) { return .hasForks }
        guard canDelete else { return .readOnly }
        let subAgents = catalog.subAgents(descendingFrom: id)
        if catalog.hasProtectedReview(of: id) || subAgents.contains(where: { catalog.hasProtectedReview(of: $0.id) }) {
            return .protectedReview
        }
        if catalog.hasAttachments(of: id) || subAgents.contains(where: { catalog.hasAttachments(of: $0.id) }) {
            return .hasAttachments
        }
        let activities = subAgents.map(activity)
        if activities.contains(where: \.isInUse) { return .subAgentInUse }
        if activities.contains(.unknown) { return .subAgentActivityUnconfirmed }
        return resolvingForks ? .resolvingRelationships : nil
    }

    private static func activityRestriction(for activity: Session.Activity) -> Restriction? {
        // Display state is local to the connected server. Codex checks the writer at execution.
        switch activity {
        case .running: .inUse
        case .occupied: .stillLoaded
        case .notLoaded: nil
        case .unknown: .activityUnconfirmed
        }
    }
}
