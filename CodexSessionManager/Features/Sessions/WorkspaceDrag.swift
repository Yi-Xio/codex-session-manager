import Foundation

struct WorkspaceDrag: Sendable {
    static let previewOpacity = 0.72

    enum Item: Equatable, Sendable {
        case workspace(String)
        case category(WorkspaceCategory.ID)
    }

    struct Insertion: Equatable, Sendable {
        let target: Item
        let placement: WorkspaceSidebarLayout.Placement
    }

    let source: Item
    let token: UUID
    let directories: [SessionCatalog.Directory]
    let layout: WorkspaceSidebarLayout
    let collapsedBranches: Set<SessionCatalog.Directory.TreeRow.ID>
    var insertion: Insertion?

    var payload: Data { Data(token.uuidString.utf8) }

    var workspaceID: String? {
        if case .workspace(let id) = source { id } else { nil }
    }

    var categoryID: WorkspaceCategory.ID? {
        if case .category(let id) = source { id } else { nil }
    }

    func accepts(_ target: Item, in layout: WorkspaceSidebarLayout) -> Bool {
        switch (source, target) {
        case (.workspace(let from), .workspace(let to)):
            layout.categoryID(for: from) == layout.categoryID(for: to)
        case (.category, .category):
            true
        default:
            false
        }
    }

    func apply(to layout: inout WorkspaceSidebarLayout, in directories: [SessionCatalog.Directory]) {
        guard let insertion, accepts(insertion.target, in: layout) else { return }
        switch (source, insertion.target) {
        case (.workspace(let from), .workspace(let to)):
            layout.move(from, to: to, placement: insertion.placement, in: directories)
        case (.category(let from), .category(let to)):
            layout.moveCategory(from, to: to, placement: insertion.placement)
        default:
            break
        }
    }

    var preview: WorkspaceSidebarLayout {
        var preview = layout
        if workspaceID != nil { apply(to: &preview, in: directories) }
        return preview
    }
}
