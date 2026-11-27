import Foundation

struct SidebarRow: Identifiable {
    enum ID: Hashable {
        case category(WorkspaceCategory.ID)
        case item(SessionCatalog.SidebarItemID)
    }

    enum Content {
        case category(WorkspaceCategory)
        case workspace(SessionCatalog.Directory, hasDivider: Bool)
        case session(SessionCatalog.Directory, SessionCatalog.Directory.TreeRow)
    }

    let id: ID
    let category: WorkspaceCategory.ID
    let content: Content

    var workspace: String? {
        switch content {
        case .category: nil
        case .workspace(let directory, _), .session(let directory, _): directory.id
        }
    }

    var isSelectable: Bool {
        switch id {
        case .category, .item(.tree(.forkLink)): false
        default: true
        }
    }
}

struct SidebarRows {
    let workspacesByCategory: [WorkspaceCategory.ID: [SessionCatalog.Directory]]
    let rows: [SidebarRow]

    init(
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
