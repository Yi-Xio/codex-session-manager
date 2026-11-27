import Foundation
import Testing
@testable import CodexSessionManager

@Test func keepsLegacyOrderAndFoldingInTheDefaultCategory() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let original = catalog.directories.map(\.id)
    let first = try #require(original.first)
    let last = try #require(original.last)
    let encoded = try JSONEncoder().encode(LegacyWorkspaceLayout(order: [last, first], collapsed: [last]))
    let layout = try JSONDecoder().decode(WorkspaceSidebarLayout.self, from: encoded)
    let sidebar = SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: [])

    #expect(layout.categories == [.standard])
    #expect(sidebar.rows.first?.id == .category(.standard))
    #expect(sidebar.workspacesByCategory[.standard]?.map(\.id) == [last, first] + original.dropFirst().dropLast())
    #expect(sidebar.rows.filter { $0.workspace == last }.map(\.id) == [.item(.workspace(last))])
}

@Test func createsAndRestoresCategoriesByFullWorkspacePath() async throws {
    let directories = try await DemoSessionSource().loadCatalog().directories
    let sameName = directories.filter { $0.name == "SwiftUI" }
    let workspace = try #require(sameName.first)
    let other = try #require(sameName.last)
    var layout = WorkspaceSidebarLayout()
    layout.toggle(workspace.id)
    layout.createCategory(named: " 交付\n", assigning: workspace.id, in: directories)
    let category = try #require(layout.categories.last)
    let creation = layout
    layout.createCategory(named: "交付", assigning: other.id, in: directories)
    layout.createCategory(named: "默认", assigning: other.id, in: directories)
    layout.createCategory(named: "预研", assigning: "/absent", in: directories)
    #expect(layout == creation)
    #expect(category.name == "交付")
    #expect(layout.categoryID(for: workspace.id) == category.id)
    #expect(layout.categoryID(for: other.id) == .standard)

    layout.toggleCategory(category.id)
    layout.moveCategory(category.id, to: .standard, placement: .before)
    let encoded = try JSONEncoder().encode(layout)
    var reopened = try JSONDecoder().decode(WorkspaceSidebarLayout.self, from: encoded)
    let absent = SidebarRows(
        directories: directories.filter { $0.id != workspace.id }, layout: reopened, collapsedBranches: []
    )
    #expect(absent.rows.first?.id == .category(category.id))
    #expect(absent.workspacesByCategory[category.id] == nil)
    #expect(reopened.categoryID(for: workspace.id) == category.id)
    #expect(reopened.collapsedCategories == [category.id])
    #expect(reopened.collapsed == [workspace.id])

    reopened.assign(workspace.id, to: .standard, in: directories)
    let reunited = SidebarRows(directories: directories, layout: reopened, collapsedBranches: [])
    #expect(reunited.workspacesByCategory[.standard]?.last?.id == workspace.id)
    #expect(reopened.categories == [category, .standard])
    #expect(reopened.collapsed == [workspace.id])
}

@Test func renamesCustomCategoriesWithoutChangingTheirLayoutOrMembership() async throws {
    let directories = try await DemoSessionSource().loadCatalog().directories
    let workspace = try #require(directories.first).id
    let otherWorkspace = try #require(directories.last).id
    var layout = WorkspaceSidebarLayout()
    layout.createCategory(named: "开发", assigning: workspace, in: directories)
    layout.createCategory(named: "Release", assigning: otherWorkspace, in: directories)
    let categoryID = layout.categoryID(for: workspace)
    layout.moveCategory(categoryID, to: .standard, placement: .before)
    layout.toggleCategory(categoryID)
    layout.toggle(workspace)
    let original = layout

    layout.renameCategory(.standard, to: "其他")
    layout.renameCategory(categoryID, to: "  ")
    layout.renameCategory(categoryID, to: " release ")
    layout.renameCategory(categoryID, to: WorkspaceCategory.standard.name)
    #expect(layout == original)

    layout.renameCategory(categoryID, to: "  项目  ")
    let reopened = try JSONDecoder().decode(WorkspaceSidebarLayout.self, from: JSONEncoder().encode(layout))
    #expect(reopened.categoryName(for: workspace) == "项目")
    #expect(reopened.categoryID(for: workspace) == categoryID)
    #expect(reopened.categories.map(\.id) == original.categories.map(\.id))
    #expect(reopened.collapsedCategories == original.collapsedCategories)
    #expect(reopened.collapsed == original.collapsed)
    #expect(reopened.order == original.order)
    #expect(reopened.categoryName(for: otherWorkspace) == "Release")
}

@Test func keepsWorkspaceDragInItsCategoryAfterTheLayoutChanges() async throws {
    let directories = try await DemoSessionSource().loadCatalog().directories
    let first = try #require(directories.first).id
    let second = try #require(directories.dropFirst().first).id
    let last = try #require(directories.last).id
    var layout = WorkspaceSidebarLayout()
    layout.createCategory(named: "交付", assigning: last, in: directories)
    let category = layout.categoryID(for: last)
    let drag = WorkspaceDrag(
        source: .workspace(first), token: UUID(), directories: directories, layout: layout,
        collapsedBranches: [], insertion: .init(target: .workspace(second), placement: .after)
    )
    let preview = SidebarRows(directories: directories, layout: drag.preview, collapsedBranches: [])
    #expect(preview.workspacesByCategory[.standard]?.map(\.id) == [second, first])
    #expect(preview.workspacesByCategory[category]?.map(\.id) == [last])
    #expect(!drag.accepts(.workspace(last), in: layout))
    layout.assign(second, to: category, in: directories)
    let updated = layout
    drag.apply(to: &layout, in: directories)
    #expect(layout == updated)

    layout.moveCategory(.standard, to: category, placement: .after)
    let reordered = SidebarRows(directories: directories, layout: layout, collapsedBranches: [])
    #expect(reordered.rows.first?.id == .category(category))
    #expect(reordered.workspacesByCategory[category]?.map(\.id) == [last, second])
}

@Test func matchesCategoryDropIndicatorsToChangesInOrder() async throws {
    let directories = try await DemoSessionSource().loadCatalog().directories
    var layout = WorkspaceSidebarLayout()
    layout.createCategory(named: "开发", assigning: try #require(directories.first?.id), in: directories)
    layout.createCategory(named: "交付", assigning: try #require(directories.last?.id), in: directories)
    let start = layout.categories.map(\.id)
    let middle = start[1]
    let last = start[2]

    #expect(!layout.canMoveCategory(middle, to: .standard, placement: .after))
    #expect(!layout.canMoveCategory(middle, to: last, placement: .before))
    layout.moveCategory(middle, to: .standard, placement: .after)
    layout.moveCategory(middle, to: last, placement: .before)
    #expect(layout.categories.map(\.id) == start)

    #expect(layout.canMoveCategory(middle, to: last, placement: .after))
    layout.moveCategory(middle, to: last, placement: .after)
    #expect(layout.categories.map(\.id) == [.standard, last, middle])
}

@Test func expandsTheDestinationCategoryWithoutChangingSessionIdentity() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let origin = try #require(catalog.sessionsByID["demo-main"])
    let fork = try #require(catalog.sessionsByID["demo-archived"])
    var layout = WorkspaceSidebarLayout()
    layout.createCategory(named: "归档", assigning: fork.directory, in: catalog.directories)
    let category = layout.categoryID(for: fork.directory)
    layout.toggle(fork.directory)
    layout.toggleCategory(category)
    let hidden = SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: [])
    let linkID = SidebarRow.ID.item(.tree(.forkLink(fork.id)))
    let realID = SidebarRow.ID.item(.tree(.session(fork.id)))
    #expect(hidden.rows.first { $0.id == linkID }?.workspace == origin.directory)
    #expect(!hidden.rows.contains { $0.id == realID })

    layout.expandCategory(containing: fork.directory)
    layout.expand(fork.directory)
    let revealed = SidebarRows(directories: catalog.directories, layout: layout, collapsedBranches: [])
    #expect(revealed.rows.first { $0.id == realID }?.category == category)
    #expect(revealed.rows.first { $0.id == realID }?.workspace == fork.directory)
    #expect(revealed.rows.first { $0.id == linkID }?.workspace == origin.directory)
}

private struct LegacyWorkspaceLayout: Encodable {
    let order: [String]
    let collapsed: Set<String>
}
