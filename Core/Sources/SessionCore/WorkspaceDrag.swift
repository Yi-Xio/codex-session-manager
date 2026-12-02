import Foundation

public struct WorkspaceDrag: Sendable {
    public static let previewOpacity = 0.72

    public enum Item: Equatable, Sendable {
        case workspace(String)
        case category(WorkspaceCategory.ID)
    }

    public struct Insertion: Equatable, Sendable {
        public let target: Item
        public let placement: WorkspaceSidebarLayout.Placement

        public init(target: Item, placement: WorkspaceSidebarLayout.Placement) {
            self.target = target
            self.placement = placement
        }
    }

    public let source: Item
    public let token: UUID
    public let directories: [SessionCatalog.Directory]
    public let layout: WorkspaceSidebarLayout
    public let collapsedBranches: Set<SessionCatalog.Directory.TreeRow.ID>
    public var insertion: Insertion?

    public init(
        source: Item, token: UUID, directories: [SessionCatalog.Directory], layout: WorkspaceSidebarLayout,
        collapsedBranches: Set<SessionCatalog.Directory.TreeRow.ID>, insertion: Insertion? = nil
    ) {
        self.source = source
        self.token = token
        self.directories = directories
        self.layout = layout
        self.collapsedBranches = collapsedBranches
        self.insertion = insertion
    }

    public var payload: Data { Data(token.uuidString.utf8) }

    public var workspaceID: String? {
        if case .workspace(let id) = source { id } else { nil }
    }

    public var categoryID: WorkspaceCategory.ID? {
        if case .category(let id) = source { id } else { nil }
    }

    public func accepts(_ target: Item, in layout: WorkspaceSidebarLayout) -> Bool {
        switch (source, target) {
        case (.workspace(let from), .workspace(let to)):
            layout.categoryID(for: from) == layout.categoryID(for: to)
        case (.category, .category):
            true
        default:
            false
        }
    }

    public func apply(to layout: inout WorkspaceSidebarLayout, in directories: [SessionCatalog.Directory]) {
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

    public var preview: WorkspaceSidebarLayout {
        var preview = layout
        if workspaceID != nil { apply(to: &preview, in: directories) }
        return preview
    }
}
