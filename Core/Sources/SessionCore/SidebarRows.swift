import Foundation

public struct SidebarRow: Identifiable {
    public enum ID: Hashable {
        case category(WorkspaceCategory.ID)
        case item(SessionCatalog.SidebarItemID)
    }

    public enum Content {
        case category(WorkspaceCategory)
        case workspace(SessionCatalog.Directory, hasDivider: Bool)
        case session(SessionCatalog.Directory, SessionCatalog.Directory.TreeRow)
    }

    public let id: ID
    public let category: WorkspaceCategory.ID
    public let content: Content

    public var workspace: String? {
        switch content {
        case .category: nil
        case .workspace(let directory, _), .session(let directory, _): directory.id
        }
    }

    public var isSelectable: Bool {
        switch id {
        case .category, .item(.tree(.forkLink)): false
        default: true
        }
    }
}

public struct SidebarRows {
    public let workspacesByCategory: [WorkspaceCategory.ID: [SessionCatalog.Directory]]
    public let rows: [SidebarRow]

    public init(
        directories: [SessionCatalog.Directory], layout: WorkspaceSidebarLayout,
        collapsedBranches: Set<SessionCatalog.Directory.TreeRow.ID>
    ) {
        let workspaces = Dictionary(grouping: layout.arranged(directories)) { layout.categoryID(for: $0.id) }
        workspacesByCategory = workspaces
        rows = layout.categories.flatMap { category -> [SidebarRow] in
            let header = SidebarRow(id: .category(category.id), category: category.id, content: .category(category))
            guard !layout.collapsedCategories.contains(category.id) else { return [header] }

            return [header] + workspaces[category.id, default: []].enumerated().flatMap { index, directory in
                let header = SidebarRow(
                    id: .item(.workspace(directory.id)), category: category.id,
                    content: .workspace(directory, hasDivider: index > 0)
                )
                guard !layout.collapsed.contains(directory.id) else { return [header] }
                return [header] + directory.visibleTreeRows(collapsing: collapsedBranches).map { row in
                    SidebarRow(id: .item(.tree(row.id)), category: category.id, content: .session(directory, row))
                }
            }
        }
    }
}
