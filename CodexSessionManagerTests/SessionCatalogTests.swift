import Foundation
import Testing
@testable import CodexSessionManager

@Test func workspaceCleanupOrdersAttachmentsBeforeTheRootThatWouldCascadeTheirOwner() {
    func session(_ id: String, attachedTo: String? = nil, parent: String? = nil) -> Session {
        Session(id: id, directory: "/fixture/workspace", title: nil, preview: "", updatedAt: .now,
                isArchived: false, forkedFromID: nil, parentID: parent, attachedToID: attachedTo, activity: .notLoaded)
    }
    let root = session("root")
    let agent = session("agent", parent: root.id)
    let attached = session("attached", attachedTo: agent.id)
    let nested = session("nested", attachedTo: attached.id)
    let preview = WorkspaceCleanupPreview(
        sessions: [root, attached, nested], descendants: [root.id: [agent]], projects: [], issues: [.projectsUnconfirmed]
    )
    #expect(preview.removalOrder?.map(\.id) == [nested.id, attached.id, root.id])
    let outside = WorkspaceCleanupPreview(
        sessions: [root, attached, nested], descendants: [:], projects: [], issues: []
    )
    #expect(outside.removalOrder == nil)
}

@Test func workspaceCleanupResultDistinguishesSameTitlesAcrossStatuses() {
    func item(
        _ id: String, _ title: String, _ status: WorkspaceCleanupResult.Status, parent: String? = nil
    ) -> WorkspaceCleanupResult.Item {
        let session = Session(
            id: id, directory: "/fixture/workspace", title: title, preview: "", updatedAt: .now,
            isArchived: false, forkedFromID: nil, parentID: parent, attachedToID: nil, activity: .notLoaded
        )
        return .init(session: session, status: status)
    }
    let result = WorkspaceCleanupResult(items: [
        item("removed-00000001", "Repeated", .removed),
        item("remaining-00000002", "Repeated", .remaining),
        item("unconfirmed-00000003", "Repeated", .unconfirmed),
        item("older-abcd1234", "Same suffix", .removed),
        item("newer-abcd1234", "Same suffix", .remaining),
        item("solo", "Unique in detail", .remaining),
        item("agent", "Unique in detail", .remaining, parent: "solo"),
    ], stopReason: "Cleanup stopped")

    #expect(result.disambiguatingIDs == [
        "removed-00000001": "…00000001",
        "remaining-00000002": "…00000002",
        "unconfirmed-00000003": "…00000003",
        "older-abcd1234": "older-abcd1234",
        "newer-abcd1234": "newer-abcd1234",
    ])
}

@Test func copiedAgentContextAndAttachmentsKeepTheirOwnRelationships() {
    let ids = ["root", "fork", "agent", "attachment", "owner"]
    let sessions = ids.map { id in
        Session(
            id: id, directory: "/fixtures", title: nil, preview: "", updatedAt: Date(timeIntervalSince1970: 0),
            isArchived: false, forkedFromID: nil, parentID: nil,
            attachedToID: id == "attachment" ? "owner" : nil, activity: .unknown
        )
    }
    let base = SessionCatalog(sessions: sessions) { _ in .present }
    let complete = base.applyingForkOrigins([
        "fork": ForkOrigin(id: "root"),
        "agent": ForkOrigin(id: "root", isSubAgent: true, parentID: "root"),
        "attachment": ForkOrigin(id: "fork")
    ], isIncomplete: false)

    #expect(complete.forkChildrenByID["root"]?.map(\.id) == ["fork"])
    #expect(complete.sessionsByID["agent"]?.parentID == "root")
    #expect(complete.sessionsByID["attachment"]?.attachedToID == "owner")
    #expect(complete.directories.first?.treeRows.filter { $0.depth > 0 }.compactMap { $0.session?.id } == ["fork"])
    #expect(!complete.hasForkInDeletionScope(of: "owner"))
    #expect(!complete.hasForkInDeletionScope(of: "fork"))
}

@Test func groupsSameNamedWorkspacesSeparatelyAndKeepsUnavailableWorkspaces() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()

    #expect(catalog.directories.filter { $0.name == "SwiftUI" }.count == 2)
    #expect(catalog.directories.contains { $0.availability == .missing && $0.sessions.count == 1 })
}

@Test func showsNestedForksAndKeepsCrossWorkspaceForksInTheirOwnGroup() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let directory = try #require(catalog.directories.first)
    #expect(directory.treeRows.compactMap { $0.session?.id } == ["demo-main", "demo-child", "demo-grandchild", "demo-sibling"])
    #expect(directory.treeRows.map(\.depth) == [0, 1, 2, 1, 1])
    #expect(directory.treeRows.map(\.childCount) == [3, 1, 0, 0, 0])
    #expect(directory.treeRows[2].continuingLevels == IndexSet(integer: 0))
    #expect(directory.visibleTreeRows(collapsing: [.session("demo-child")]).compactMap { $0.session?.id } ==
        ["demo-main", "demo-child", "demo-sibling"])
    #expect(directory.visibleTreeRows(collapsing: [.session("demo-main")]).map(\.id) == [.session("demo-main")])
    #expect(catalog.forkChildrenByID["demo-main"]?.map(\.id) == ["demo-child", "demo-sibling", "demo-archived"])

    let root = try #require(catalog.sessionsByID["demo-main"])
    let branch = try #require(catalog.sessionsByID["demo-archived"])
    let crossWorkspace = SessionCatalog(sessions: [root, branch]) { _ in .present }
    #expect(crossWorkspace.hasForkInDeletionScope(of: root.id))
    #expect(!crossWorkspace.hasForkInDeletionScope(of: branch.id))
    let sourceGroup = try #require(crossWorkspace.workspace(withID: root.directory))
    #expect(sourceGroup.sessions.map(\.id) == [root.id])
    #expect(sourceGroup.treeRows.map(\.id) == [.session(root.id), .forkLink(branch.id)])
    let link = try #require(sourceGroup.treeRows.last)
    #expect(link.depth == 1 && link.childCount == 0 && link.parentRowID == .session(root.id))
    #expect(crossWorkspace.entry(for: link.id) == nil)
    #expect(sourceGroup.visibleTreeRows(collapsing: [.session(root.id)]).map(\.id) == [.session(root.id)])
    let crossRow = try #require(crossWorkspace.directories.first { $0.id == branch.directory }?.treeRows.first)
    #expect(crossRow.id == .session(branch.id))
    #expect(crossRow.depth == 0)
    #expect(crossRow.crossWorkspaceForkSource?.id == root.id)
    #expect(crossRow.crossWorkspaceForkSource?.directory == root.directory)
    let missingOrigin = SessionCatalog(sessions: [branch]) { _ in .present }
    let missingRows = try #require(missingOrigin.directories.first?.treeRows)
    #expect(missingRows.map(\.id) == [.missingParent(workspace: branch.directory, parent: root.id), .session(branch.id)])
    #expect(missingRows.map(\.depth) == [0, 1])
    #expect(missingRows[1].crossWorkspaceForkSource == nil)

    let hiddenOrigin = SessionCatalog(sessions: [branch], hiddenSessionIDs: [root.id]) { _ in .present }
    #expect(hiddenOrigin.directories.first?.treeRows.map(\.id) == [.session(branch.id)])
    #expect(hiddenOrigin.directories.first?.treeRows.first?.crossWorkspaceForkSource == nil)
}

@Test func hidesAgentsAndTheirEmptyGroupsWhileKeepingVisibleRelations() throws {
    typealias RowID = SessionCatalog.Directory.TreeRow.ID
    let definitions: [(String, String, String?, String?, String?)] = [
        ("other", "/second", nil, "missing", nil),
        ("agent", "/first", nil, "missing", nil),
        ("attached", "/first", nil, nil, "agent"),
        ("grandchild", "/first", nil, "agent", nil),
        ("fork", "/first", "missing", nil, nil),
        ("unrelated", "/first", nil, nil, nil)
    ]
    let sessions = definitions.enumerated().map { index, tuple in
        let (id, directory, forkedFrom, parent, attachedTo) = tuple
        return Session(
            id: id, directory: directory, title: nil, preview: "", updatedAt: Date(timeIntervalSince1970: Double(-index)),
            isArchived: false, forkedFromID: forkedFrom, parentID: parent, attachedToID: attachedTo,
            activity: .unknown, isSubAgent: parent != nil
        )
    }
    let catalog = SessionCatalog(sessions: sessions) { _ in .present }
    let first = try #require(catalog.directories.first)
    let missing: RowID = .missingParent(workspace: first.id, parent: "missing")
    #expect(catalog.directories.map(\.id) == ["/first"])
    #expect(first.sessions.map(\.id) == ["attached", "fork", "unrelated"])
    #expect(first.treeRows.map(\.id) == [
        .session("attached"), missing, .session("fork"), .session("unrelated")
    ])
    #expect(first.visibleTreeRows(collapsing: [missing]).map(\.id) == [.session("attached"), missing, .session("unrelated")])
    #expect(catalog.entry(for: .session("agent")) == nil)
    #expect(catalog.sessionsByID["grandchild"]?.parentID == "agent")
    #expect(!catalog.showsReference(to: "agent"))
    #expect(catalog.forkChildrenByID["missing"]?.map(\.id) == ["fork"])
    #expect(catalog.hasForkInDeletionScope(of: "missing"))
}

@Test func restoresEncodedWorkspaceLayoutAndKeepsAbsentWorkspaces() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let directories = catalog.directories
    let original = directories.map(\.id)
    let first = try #require(original.first)
    let last = try #require(original.last)
    var layout = WorkspaceSidebarLayout()

    #expect(layout.arranged(directories).map(\.id) == original)
    layout.toggle(last)
    layout.move(last, to: first, in: directories)
    let moved = [last] + original.dropLast()
    #expect(layout.arranged(directories).map(\.id) == moved)
    #expect(layout.collapsed == [last])

    var restored = try JSONDecoder().decode(WorkspaceSidebarLayout.self, from: JSONEncoder().encode(layout))
    let firstArrival = SessionCatalog.Directory(path: "/z", availability: .present, sessions: [])
    let secondArrival = SessionCatalog.Directory(path: "/a", availability: .present, sessions: [])
    #expect(restored.collapsed == [last])
    restored.appendNewWorkspaces(original + [firstArrival.id])
    let afterSecondRefresh = [secondArrival, firstArrival] + directories
    restored.appendNewWorkspaces(afterSecondRefresh.map(\.id))
    let reopened = try JSONDecoder().decode(WorkspaceSidebarLayout.self, from: JSONEncoder().encode(restored))
    #expect(reopened.arranged(afterSecondRefresh).map(\.id) == moved + [firstArrival.id, secondArrival.id])
    #expect(reopened.collapsed == [last])

    let temporarilyAbsent = directories.filter { $0.id != last }
    let second = try #require(original.dropFirst().first)
    layout.move(first, to: second, in: temporarilyAbsent)
    #expect(layout.arranged(directories).map(\.id) == [last, second, first])
    layout.expand(last)
    #expect(layout.collapsed.isEmpty)
}

@Test(arguments: [false, true])
func workspaceDropCommitsAtThePreviewedBoundary(draggingDown: Bool) async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let directories = catalog.directories
    let order = directories.map(\.id)
    let from = draggingDown ? 0 : order.count - 1
    let to = draggingDown ? order.count - 1 : 0
    let placement = try #require(WorkspaceSidebarLayout.Placement(sourceIndex: from, targetIndex: to))
    let boundary = placement.insertionIndex(relativeTo: to)
    #expect(boundary == (draggingDown ? order.count : 0))
    #expect(WorkspaceSidebarLayout.Placement(sourceIndex: from, targetIndex: from) == nil)

    var expected = order
    expected.insert(order[from], at: boundary)
    expected.remove(at: boundary < from ? from + 1 : from)
    var layout = WorkspaceSidebarLayout()
    layout.move(order[from], to: order[to], in: directories)
    #expect(layout.arranged(directories).map(\.id) == expected)
}

@Test func previewsSuccessiveWorkspaceMovesFromTheSavedOrder() async throws {
    let directories = try await DemoSessionSource().loadCatalog().directories
    let original = directories.map(\.id)
    let source = original[0]
    let next = original[1]
    let last = original[2]
    let saved = WorkspaceSidebarLayout()

    var preview = saved
    preview.move(source, to: next, placement: .after, in: directories)
    #expect(preview.arranged(directories).map(\.id) == [next, source, last])

    preview = saved
    preview.move(source, to: last, placement: .after, in: directories)
    #expect(preview.arranged(directories).map(\.id) == [next, last, source])

    preview = saved
    preview.move(source, to: next, placement: .before, in: directories)
    #expect(preview == saved)
    #expect(saved.arranged(directories).map(\.id) == original)
}
