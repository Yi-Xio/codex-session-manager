import Foundation
import Testing
@testable import CodexSessionManager
import SessionCore

@MainActor
@Test func openingReusesInitialLoadAndAnInFlightRefresh() async throws {
    let demo = try await DemoSessionSource().loadCatalog()
    let child = try #require(demo.sessionsByID["demo-missing"])
    let catalog = SessionCatalog(sessions: [child]) { _ in .present }
    let model = SessionBrowserModel(source: MutableSessionSource(catalog: catalog))

    let initialRequest = model.refreshRequest
    model.refreshForOpening()
    #expect(model.refreshRequest == initialRequest)
    await model.load(request: initialRequest)
    guard case .loaded(let loaded) = model.content else {
        Issue.record("The catalog should be available with no selection")
        return
    }
    #expect(loaded.sessionsByID[child.id] != nil)
    #expect(model.selection == nil)

    model.refreshForOpening()
    #expect(model.isRefreshing)
    model.refreshForOpening()
    #expect(model.refreshRequest == initialRequest + 1)
    await model.load(request: model.refreshRequest)
    #expect(model.selection == nil)
}

@MainActor
@Test func refreshKeepsSelectionUntilTheSessionDisappears() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let source = MutableSessionSource(catalog: catalog)
    let model = SessionBrowserModel(source: source)
    await model.load(request: model.refreshRequest)
    #expect(model.catalogScope == .demo)
    model.selection = .tree(.session("demo-child"))

    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.selection == .tree(.session("demo-child")))

    let remaining = catalog.sessionsByID.values.filter { $0.id != "demo-child" }
    await source.replace(with: SessionCatalog(sessions: remaining) { _ in .present })
    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.selection == nil)
}

@MainActor
@Test func refreshKeepsWorkspaceSelectionByFullPath() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let workspace = try #require(catalog.sessionsByID["demo-main"]?.directory)
    let source = MutableSessionSource(catalog: catalog)
    let model = SessionBrowserModel(source: source)
    await model.load(request: model.refreshRequest)
    model.selection = .workspace(workspace)

    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.selection == .workspace(workspace))

    let remaining = catalog.sessionsByID.values.filter { $0.directory != workspace }
    await source.replace(with: SessionCatalog(sessions: remaining) { _ in .present })
    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.selection == nil)
}

@MainActor
@Test func dismissedWorkspaceCheckCannotReplaceANewerBlockedDialog() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let first = try #require(catalog.sessionsByID["demo-missing"])
    let second = try #require(catalog.sessionsByID["demo-main"])
    let (started, announceStart) = AsyncStream.makeStream(of: Void.self)
    let (release, allowReply) = AsyncStream.makeStream(of: Void.self)
    let source = WorkspaceCleanupFixtureSource(catalogSource: MutableSessionSource(catalog: catalog)) { path in
        if path == first.directory {
            announceStart.yield(())
            for await _ in release { break }
            return WorkspaceCleanupPreview(sessions: [first], descendants: [:], projects: [], issues: [])
        }
        return WorkspaceCleanupPreview(
            sessions: [second], descendants: [:], projects: [], issues: [.fork],
            relatedSessionsByIssue: [.fork: [second]]
        )
    }
    let model = SessionBrowserModel(source: source)
    defer {
        announceStart.finish()
        allowReply.finish()
    }
    await model.load(request: model.refreshRequest)
    model.selection = .workspace(first.directory)
    model.requestWorkspaceCleanup(at: first.directory)
    let firstID = try #require(model.workspaceCleanup?.checkID)
    let pending = Task { await model.checkWorkspaceCleanup(id: firstID) }
    var starts = started.makeAsyncIterator()
    await starts.next()

    model.dismissWorkspaceCleanup()
    model.selection = .workspace(second.directory)
    model.requestWorkspaceCleanup(at: second.directory)
    let secondID = try #require(model.workspaceCleanup?.checkID)
    await model.checkWorkspaceCleanup(id: secondID)
    allowReply.yield(())
    await pending.value
    model.confirmWorkspaceCleanup()

    guard case .blocked(let path, let reasons, _) = model.workspaceCleanup else {
        Issue.record("The later workspace should retain its blocked dialog")
        return
    }
    #expect(path == second.directory)
    #expect(reasons.map(\.message) == [WorkspaceCleanupPreview.Issue.fork.message])
    #expect(reasons.flatMap(\.sessions).map(\.id) == [second.id])
}

@MainActor
@Test func migrationRejectsASelectionMadeBeforeTheSessionMoved() async throws {
    func session(in directory: String) -> Session {
        Session(
            id: "migration-fixture", directory: directory, title: nil, preview: "", updatedAt: .now,
            isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
        )
    }
    let selected = session(in: "/fixture/original")
    let source = MutableSessionSource(catalog: SessionCatalog(sessions: [selected]) { _ in .present },
                                      supportsMigration: true)
    let model = SessionBrowserModel(source: source)
    await model.load(request: model.refreshRequest)
    model.selection = .tree(.session(selected.id))
    #expect(model.operationRestrictions(for: selected.id).migration == nil)

    await source.replace(with: SessionCatalog(sessions: [session(in: "/fixture/relocated")]) { _ in .present })
    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.operationRestrictions(for: selected.id).migration == nil)
    model.migrate(selected, to: URL(fileURLWithPath: "/fixture/proposed", isDirectory: true))

    #expect(model.migratingSessionID == nil)
    #expect(model.operationNotice?.operation == .migration)
    #expect(model.selection == .tree(.session(selected.id)))
}

@MainActor
@Test func deletionRequiresReconfirmationIfTheSelectedSessionIsArchived() async throws {
    func session(archived: Bool) -> Session {
        Session(
            id: "deletion-fixture", directory: "/fixture/workspace", title: nil, preview: "", updatedAt: .now,
            isArchived: archived, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
        )
    }
    let selected = session(archived: false)
    let mutable = MutableSessionSource(catalog: SessionCatalog(sessions: [selected]) { _ in .present })
    let model = SessionBrowserModel(source: DeletionFixtureSource(catalogSource: mutable))
    await model.load(request: model.refreshRequest)
    #expect(model.operationRestrictions(for: selected.id).deletion == nil)

    await mutable.replace(with: SessionCatalog(sessions: [session(archived: true)]) { _ in .present })
    model.refresh()
    await model.load(request: model.refreshRequest)
    #expect(model.operationRestrictions(for: selected.id).deletion == nil)
    model.delete(selected)

    #expect(model.activeDeletionID == nil)
    #expect(model.operationNotice?.operation == .deletion)
    #expect(model.operationNotice?.outcome == .failed)
}

private enum DeletionRefreshOutcome: CaseIterable {
    case success, refreshFailure, unconfirmedCascade
}

@MainActor
@Test(arguments: DeletionRefreshOutcome.allCases)
private func deletionResultIsPresentedWhenTheRefreshResolves(_ outcome: DeletionRefreshOutcome) async throws {
    let session = Session(
        id: "deletion-refresh", directory: "/fixture/workspace", title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let agent = Session(
        id: "agent", directory: session.directory, title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: nil, parentID: session.id, attachedToID: nil, activity: .notLoaded
    )
    let catalog = SessionCatalog(sessions: [session, agent]) { _ in .present }
    let refreshed = SessionCatalog(sessions: outcome == .unconfirmedCascade ? [agent] : []) { _ in .present }
    let refreshFails = outcome == .refreshFailure
    let mutable = MutableSessionSource(catalog: catalog)
    let model = SessionBrowserModel(source: DeletionFixtureSource(catalogSource: mutable, onDelete: { _ in
        if refreshFails {
            await mutable.fail()
        } else {
            await mutable.replace(with: refreshed)
        }
        if outcome == .unconfirmedCascade { throw SessionDeletionError.resultUnconfirmed }
    }))
    await model.load(request: model.refreshRequest)
    model.selection = .tree(.session(session.id))
    let initialRequest = model.refreshRequest
    #expect(model.sessionOperationProgress == nil)
    model.requestDeletion(session)
    #expect(model.deletionConfirmation?.id == session.id)
    #expect(!model.isCompletingOperation)
    model.refreshForOpening()
    #expect(model.refreshRequest == initialRequest)
    model.deletionConfirmation = nil
    model.delete(session)
    #expect(model.sessionOperationProgress == .deleting)
    #expect(model.isCompletingOperation)

    try await waitForOperationRefresh(model, after: initialRequest)
    model.refreshForOpening()
    #expect(model.isCompletingOperation)
    #expect(model.refreshRequest == initialRequest + 1)
    #expect(model.operationNotice == nil)
    #expect(model.sessionOperationProgress == .deleting)
    #expect(model.operationRestrictions(for: session.id).deletion == .deleting)

    await model.load(request: model.refreshRequest)
    #expect(model.sessionOperationProgress == nil)
    #expect(!model.isCompletingOperation)
    #expect(model.operationNotice?.operation == .deletion)
    #expect(model.operationNotice?.outcome == (outcome == .unconfirmedCascade ? .unconfirmed : .succeeded))
    #expect(model.selection == .tree(.session(session.id)))
    #expect(model.operationLayoutRevision == 0)
    #expect((model.operationNotice?.message.contains(SessionBrowserModel.operationRefreshWarning) == true) == refreshFails)

    model.showOperationUpdate()
    #expect(model.selection == (refreshFails ? .tree(.session(session.id)) : nil))
    #expect(model.operationLayoutRevision == (refreshFails ? 0 : 1))
    #expect((model.catalogWarning != nil) == refreshFails)
    if outcome == .unconfirmedCascade {
        guard case .loaded(let current) = model.content else {
            Issue.record("The refreshed catalog must retain the remaining child for verification")
            return
        }
        #expect(current.sessionsByID[agent.id] != nil)
        #expect(current.directories.isEmpty)
    }
}

@MainActor
@Test(arguments: [false, true])
private func migrationResultWaitsForTheRefreshedCatalog(refreshFails: Bool) async throws {
    let original = operationFixtureSession("move", in: "/fixture/original")
    let moved = operationFixtureSession(original.id, in: "/fixture/destination")
    let catalog = SessionCatalog(sessions: [original]) { _ in .present }
    let mutable = MutableSessionSource(catalog: catalog, supportsMigration: true) { _, _ in
        moved.directory
    }
    let model = SessionBrowserModel(source: mutable)
    await model.load(request: model.refreshRequest)
    model.selection = .tree(.session(original.id))
    let initialRequest = model.refreshRequest
    model.migrate(original, to: URL(fileURLWithPath: moved.directory, isDirectory: true))
    #expect(model.isCompletingOperation)
    try await waitForOperationRefresh(model, after: initialRequest)
    #expect(model.sessionOperationProgress == .migrating)
    #expect(model.operationNotice == nil)

    if refreshFails {
        await mutable.fail()
    } else {
        await mutable.replace(with: SessionCatalog(sessions: [moved]) { _ in .present })
    }
    await model.load(request: model.refreshRequest)
    #expect(model.operationNotice?.outcome == .succeeded)
    #expect(!model.isCompletingOperation)
    #expect(model.sessionOperationProgress == nil)
    #expect(model.operationLayoutRevision == 0)
    #expect((model.operationNotice?.message.contains(SessionBrowserModel.operationRefreshWarning) == true) == refreshFails)

    model.showOperationUpdate()
    model.showOperationUpdate()
    guard case .loaded(let displayed) = model.content else {
        Issue.record("Migration must keep the last readable catalog")
        return
    }
    #expect(displayed.sessionsByID[original.id]?.directory == (refreshFails ? original.directory : moved.directory))
    #expect(model.selection == .tree(.session(original.id)))
    #expect(model.operationLayoutRevision == (refreshFails ? 0 : 1))
}

private enum WorkspaceRefreshOutcome: CaseIterable {
    case success, partial, refreshFailure
}

@MainActor
@Test(arguments: WorkspaceRefreshOutcome.allCases)
private func workspaceResultAppliesTheRefreshedCatalogBeforeItCanBeDismissed(
    _ outcome: WorkspaceRefreshOutcome
) async throws {
    let removed = operationFixtureSession("removed", in: "/fixture/workspace")
    let remaining = operationFixtureSession("remaining", in: removed.directory)
    let catalog = SessionCatalog(sessions: [removed, remaining]) { _ in .present }
    let mutable = MutableSessionSource(catalog: catalog)
    let source = WorkspaceCleanupFixtureSource(catalogSource: mutable) { _ in
        WorkspaceCleanupPreview(sessions: [removed, remaining], descendants: [:], projects: [], issues: [])
    } cleanup: { _ in
        WorkspaceCleanupResult(
            items: [.init(session: removed, status: .removed),
                    .init(session: remaining, status: outcome == .partial ? .remaining : .removed)],
            stopReason: outcome == .partial ? "Blocked during cleanup" : nil
        )
    }
    let model = SessionBrowserModel(source: source)
    await model.load(request: model.refreshRequest)
    model.selection = .workspace(removed.directory)
    model.requestWorkspaceCleanup(at: removed.directory)
    let checkID = try #require(model.workspaceCleanup?.checkID)
    await model.checkWorkspaceCleanup(id: checkID)
    let initialRequest = model.refreshRequest
    model.confirmWorkspaceCleanup()
    #expect(model.isCompletingOperation)
    try await waitForOperationRefresh(model, after: initialRequest)
    #expect(model.workspaceCleanup?.isRunning == true)
    model.dismissWorkspaceCleanup()
    #expect(model.workspaceCleanup?.isRunning == true)

    if outcome == .refreshFailure {
        await mutable.fail()
    } else {
        let survivors = outcome == .partial ? [remaining] : []
        await mutable.replace(with: SessionCatalog(sessions: survivors) { _ in .present })
    }
    await model.load(request: model.refreshRequest)
    guard case let .finished(path, result, catalogRefreshFailed) = model.workspaceCleanup,
          case .loaded(let displayed) = model.content else {
        Issue.record("Present the cleanup result with the refreshed or last readable catalog")
        return
    }
    #expect(path == removed.directory)
    #expect(!model.isCompletingOperation)
    #expect(catalogRefreshFailed == (outcome == .refreshFailure))
    #expect((result.items.last?.status == .remaining) == (outcome == .partial))
    #expect((displayed.sessionsByID[removed.id] != nil) == (outcome == .refreshFailure))
    #expect(model.selection == (outcome == .success ? nil : .workspace(path)))
    let layoutRevision = outcome == .refreshFailure ? 0 : 1
    #expect(model.operationLayoutRevision == layoutRevision)

    model.dismissWorkspaceCleanup()
    #expect(model.workspaceCleanup == nil)
    #expect(model.operationLayoutRevision == layoutRevision)
    #expect(model.refreshRequest == initialRequest + 1)
}

@MainActor
private func waitForOperationRefresh(_ model: SessionBrowserModel, after request: Int) async throws {
    let limit = ContinuousClock.now.advanced(by: .seconds(5))
    while model.refreshRequest == request, ContinuousClock.now < limit {
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(model.refreshRequest == request + 1)
}

private func operationFixtureSession(_ id: Session.ID, in directory: String, activity: Session.Activity = .notLoaded) -> Session {
    Session(id: id, directory: directory, title: nil, preview: "", updatedAt: .now, isArchived: false,
            forkedFromID: nil, parentID: nil, attachedToID: nil, activity: activity)
}

@MainActor
@Test func failedRefreshPreservesTheLastCatalogAndSelection() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let source = MutableSessionSource(catalog: catalog)
    let model = SessionBrowserModel(source: source)
    await model.load(request: model.refreshRequest)
    model.selection = .tree(.session("demo-child"))

    await source.fail()
    model.refresh()
    await model.load(request: model.refreshRequest)

    guard case .loaded(let retained) = model.content else {
        Issue.record("The last loaded catalog should stay visible")
        return
    }
    #expect(retained.sessionsByID.keys == catalog.sessionsByID.keys)
    #expect(model.selection == .tree(.session("demo-child")))
    #expect(model.catalogWarning?.lostConnection == false)
    #expect(!model.isRefreshing)

    await source.replace(with: catalog)
    model.refreshForOpening()
    #expect(model.isRefreshing)
    #expect(model.catalogWarning == nil)
    await model.load(request: model.refreshRequest)
    #expect(model.catalogWarning == nil)
}

@MainActor
@Test func disconnectClearsLiveActivityWhileRetainingTheCatalogAndSelection() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let session = try #require(catalog.sessionsByID["demo-main"])
    let leaf = try #require(catalog.sessionsByID["demo-grandchild"])
    let (updates, sender) = AsyncThrowingStream.makeStream(of: SessionCatalogUpdate.self)
    let (received, acknowledgement) = AsyncStream.makeStream(of: Void.self)
    let source = LiveFixtureSource(catalog: catalog, updates: updates, acknowledgement: acknowledgement)
    let model = SessionBrowserModel(source: source)
    let load = Task { await model.load(request: model.loadRequest) }
    var acknowledgements = received.makeAsyncIterator()

    #expect(model.catalogScope == .indexed)
    sender.yield(.catalog(catalog, request: 0, resolvingForks: true))
    await acknowledgements.next()
    #expect(model.selection == nil)
    #expect(model.activity(for: session) == .running)
    #expect(model.activity(for: session).isInUse)
    #expect(!model.isRefreshing)
    #expect(model.isResolvingForks)
    #expect(model.operationRestrictions(for: session.id).migration == .inUse)
    #expect(model.operationRestrictions(for: session.id).deletion == .inUse)
    #expect(model.operationRestrictions(for: leaf.id).deletion == .activityUnconfirmed)
    sender.yield(.activity(SessionActivityUpdate(id: session.id, activity: .occupied)))
    await acknowledgements.next()
    #expect(model.activity(for: session) == .occupied)
    sender.yield(.forkMetadata(catalog, request: 0, resolvingForks: true))
    await acknowledgements.next()
    #expect(model.isResolvingForks)
    #expect(model.selection == nil)
    #expect(model.activity(for: session) == .occupied)
    model.selection = .tree(.session(session.id))
    sender.yield(.forkMetadata(catalog, request: 0))
    await acknowledgements.next()
    #expect(!model.isResolvingForks)
    #expect(model.selection == .tree(.session(session.id)))
    #expect(model.activity(for: session) == .occupied)
    #expect(model.activity(for: session).isInUse)
    #expect(model.operationRestrictions(for: leaf.id).deletion == .activityUnconfirmed)

    sender.yield(.activity(SessionActivityUpdate(id: leaf.id, activity: .notLoaded)))
    await acknowledgements.next()
    #expect(model.activity(for: leaf) == .notLoaded)
    #expect(!model.activity(for: leaf).isInUse)
    #expect(model.operationRestrictions(for: leaf.id).migration == .readOnly)
    #expect(model.operationRestrictions(for: leaf.id).deletion == nil)

    let incomplete = catalog.applyingForkOrigins([:], isIncomplete: true)
    sender.yield(.forkMetadata(incomplete, request: 0))
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: leaf.id).deletion == nil)
    #expect(model.operationRestrictions(for: leaf.id).rechecksIncompleteRelationships)
    model.requestDeletion(leaf)
    #expect(model.deletionConfirmation?.id == leaf.id)
    model.deletionConfirmation = nil

    model.refresh()
    #expect(model.isRefreshing)
    sender.finish(throwing: AppServerError.disconnected)
    await load.value
    #expect(model.activity(for: session) == .unknown)
    #expect(!model.activity(for: session).isInUse)
    #expect(model.operationRestrictions(for: session.id).migration == .activityUnconfirmed)
    #expect(model.operationRestrictions(for: session.id).deletion == .activityUnconfirmed)
    #expect(model.activity(for: leaf) == .unknown)
    #expect(model.operationRestrictions(for: leaf.id).deletion == .activityUnconfirmed)
    #expect(model.selection == .tree(.session(session.id)))
    #expect(model.catalogWarning?.lostConnection == true)
    if case .loaded(let retained) = model.content {
        #expect(retained.sessionsByID.keys == catalog.sessionsByID.keys)
    } else {
        Issue.record("Disconnect should preserve the catalog")
    }
}

@MainActor
@Test func cancelledLoadCannotClearItsReplacementWithoutAManualRefresh() async throws {
    let catalog = try await DemoSessionSource().loadCatalog()
    let session = try #require(catalog.sessionsByID["demo-main"])
    let (starts, reportStart) = AsyncStream<Int>.makeStream()
    let source = RestartableLiveSource(catalog: catalog, reportStart: reportStart)
    let model = SessionBrowserModel(source: source)
    let request = model.loadRequest
    var launches = starts.makeAsyncIterator()

    let previous = Task { await model.load(request: request) }
    #expect(await launches.next() == 0)
    model.selection = .tree(.session(session.id))
    previous.cancel()
    let current = Task { await model.load(request: request) }
    #expect(await launches.next() == 1)
    await source.send(.activity(SessionActivityUpdate(id: session.id, activity: .unknown)), for: 0)
    await source.finish(0)
    await previous.value

    let currentActivity = model.activity(for: session)
    let resolvingForks = model.isResolvingForks
    #expect(model.selection == .tree(.session(session.id)))
    #expect(currentActivity.isInUse)
    #expect(resolvingForks)
    #expect(model.catalogWarning == nil)

    await source.finish(1)
    await current.value
    #expect(!model.activity(for: session).isInUse)
}

@MainActor
@Test func openingRefreshAppliesLiveActivityBeforeItsCatalogArrives() async throws {
    let session = operationFixtureSession("open", in: "/fixture/workspace", activity: .occupied)
    let catalog = SessionCatalog(sessions: [session]) { _ in .present }
    let (updates, sender) = AsyncThrowingStream.makeStream(of: SessionCatalogUpdate.self)
    let (received, acknowledgement) = AsyncStream.makeStream(of: Void.self)
    let source = LiveFixtureSource(catalog: catalog, updates: updates, acknowledgement: acknowledgement)
    let model = SessionBrowserModel(source: source)
    let load = Task { await model.load(request: model.loadRequest) }
    defer { sender.finish() }
    var acknowledgements = received.makeAsyncIterator()

    sender.yield(.catalog(catalog, request: 0))
    await acknowledgements.next()
    model.selection = .tree(.session(session.id))
    let connectionRequest = model.loadRequest
    model.refreshForOpening()
    model.refreshForOpening()
    #expect(model.isRefreshing)
    #expect(model.loadRequest == connectionRequest)
    #expect(model.refreshRequest == 1)
    #expect(model.operationRestrictions(for: session.id).deletion == .stillLoaded)

    sender.yield(.readingCatalog(model.refreshRequest))
    sender.yield(.activity(SessionActivityUpdate(id: session.id, activity: .notLoaded)))
    await acknowledgements.next()
    await acknowledgements.next()
    #expect(model.isRefreshing)
    #expect(!model.activity(for: session).isInUse)
    #expect(model.operationRestrictions(for: session.id).deletion == nil)

    sender.yield(.catalog(catalog, request: model.refreshRequest))
    await acknowledgements.next()
    #expect(!model.isRefreshing)
    #expect(model.activity(for: session) == .notLoaded)
    #expect(model.operationRestrictions(for: session.id).deletion == nil)
    #expect(model.selection == .tree(.session(session.id)))

    model.refresh()
    sender.yield(.readingCatalog(model.refreshRequest))
    sender.yield(.catalog(catalog, request: model.refreshRequest))
    await acknowledgements.next()
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: session.id).deletion == .stillLoaded)
    sender.finish()
    await load.value
}

@MainActor
@Test func operationRefreshKeepsLiveActivityForNewlyListedSessions() async throws {
    let deleted = operationFixtureSession("delete", in: "/fixture/workspace")
    let added = operationFixtureSession("added", in: deleted.directory)
    let original = SessionCatalog(sessions: [deleted]) { _ in .present }
    let refreshed = SessionCatalog(sessions: [added]) { _ in .present }
    let (updates, sender) = AsyncThrowingStream.makeStream(of: SessionCatalogUpdate.self)
    let (received, acknowledgement) = AsyncStream.makeStream(of: Void.self)
    let source = LiveFixtureSource(catalog: original, updates: updates, acknowledgement: acknowledgement) { session in
        #expect(session.id == deleted.id)
    }
    let model = SessionBrowserModel(source: source)
    let load = Task { await model.load(request: model.loadRequest) }
    defer { sender.finish() }
    var acknowledgements = received.makeAsyncIterator()

    sender.yield(.catalog(original, request: 0))
    await acknowledgements.next()
    model.selection = .tree(.session(deleted.id))
    let initialRequest = model.refreshRequest
    model.delete(deleted)
    try await waitForOperationRefresh(model, after: initialRequest)
    #expect(model.loadRequest == 0)
    sender.yield(.catalog(original, request: initialRequest))
    await acknowledgements.next()
    #expect(model.operationNotice == nil)

    let request = model.refreshRequest
    sender.yield(.readingCatalog(request))
    // A new session can send activity before the updated list and result alert arrive.
    sender.yield(.activity(SessionActivityUpdate(id: added.id, activity: .occupied)))
    sender.yield(.catalog(refreshed, request: request))
    await acknowledgements.next()
    await acknowledgements.next()
    await acknowledgements.next()
    #expect(model.operationNotice?.outcome == .succeeded)
    #expect(model.operationLayoutRevision == 0)

    sender.yield(.forkMetadata(refreshed, request: request))
    await acknowledgements.next()
    model.showOperationUpdate()
    model.operationNotice = nil
    #expect(model.activity(for: added) == .occupied)
    #expect(model.operationRestrictions(for: added.id).deletion == .stillLoaded)

    sender.finish()
    await load.value
}

@MainActor
@Test func selectedMissingParentFollowsTheVerifiedCatalog() async throws {
    let demo = try await DemoSessionSource().loadCatalog()
    let child = try #require(demo.sessionsByID["demo-missing"])
    let parentID = try #require(child.forkedFromID)
    let rowID = SessionCatalog.Directory.TreeRow.ID.missingParent(workspace: child.directory, parent: parentID)
    let missingParent = SessionCatalog(sessions: [child]) { _ in .present }
    let unresolvedChild = Session(
        id: child.id, directory: child.directory, title: child.title, preview: "", updatedAt: child.updatedAt,
        isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let pendingForks = SessionCatalog(sessions: [unresolvedChild]) { _ in .present }
    let parent = Session(
        id: parentID, directory: child.directory, title: "Indexed parent", preview: "", updatedAt: child.updatedAt,
        isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let withParent = SessionCatalog(sessions: [parent, child]) { _ in .present }
    let (updates, sender) = AsyncThrowingStream.makeStream(of: SessionCatalogUpdate.self)
    let (received, acknowledgement) = AsyncStream.makeStream(of: Void.self)
    let source = LiveFixtureSource(catalog: missingParent, updates: updates, acknowledgement: acknowledgement)
    let model = SessionBrowserModel(source: source)
    let load = Task { await model.load(request: model.loadRequest) }
    defer { sender.finish() }
    var acknowledgements = received.makeAsyncIterator()

    sender.yield(.catalog(missingParent, request: 0))
    await acknowledgements.next()
    model.selection = .tree(rowID)
    #expect(missingParent.directChildren(of: rowID, in: child.directory).map(\.id) == [child.id])
    #expect(model.operationRestrictions(for: rowID).migration == .notInIndex)
    #expect(model.operationRestrictions(for: rowID).deletion == .hasForks)

    sender.yield(.catalog(pendingForks, request: 0, resolvingForks: true))
    await acknowledgements.next()
    #expect(model.selection == .tree(rowID))
    #expect(model.operationRestrictions(for: rowID).deletion == .notInIndex)
    sender.yield(.forkMetadata(pendingForks, request: 0))
    await acknowledgements.next()
    #expect(model.selection == nil)

    sender.yield(.catalog(missingParent, request: 0))
    await acknowledgements.next()
    model.selection = .tree(rowID)
    sender.yield(.catalog(withParent, request: 0))
    await acknowledgements.next()
    #expect(model.selection == .tree(.session(parentID)))
    #expect(model.operationRestrictions(for: .session(parentID)).deletion == .hasForks)
    sender.finish()
    await load.value
}

@MainActor
@Test func aNewForkOfAHiddenDescendantInvalidatesDeletionConfirmation() async throws {
    let workspace = "/fixture/workspace"
    let parent = Session(
        id: "parent", directory: workspace, title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let agent = Session(
        id: "agent", directory: workspace, title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: parent.id, parentID: parent.id, attachedToID: nil, activity: .notLoaded
    )
    let nested = Session(
        id: "nested", directory: workspace, title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: nil, parentID: agent.id, attachedToID: nil, activity: .notLoaded
    )
    let fork = Session(
        id: "fork", directory: "/fixture/other", title: nil, preview: "", updatedAt: .now,
        isArchived: true, forkedFromID: nested.id, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let sessions = [parent, agent, nested]
    let catalogSource = MutableSessionSource(catalog: SessionCatalog(sessions: sessions) { _ in .present })
    let model = SessionBrowserModel(source: DeletionFixtureSource(catalogSource: catalogSource))
    await model.load(request: model.refreshRequest)
    #expect(model.operationRestrictions(for: parent.id).deletion == nil)
    model.requestDeletion(parent)
    let confirmation = try #require(model.deletionConfirmation)
    model.deletionConfirmation = nil
    await catalogSource.replace(with: SessionCatalog(sessions: sessions + [fork]) { _ in .present })
    await model.load(request: model.refreshRequest)
    #expect(model.operationRestrictions(for: parent.id).deletion == .hasForks)
    #expect(model.operationRestrictions(for: fork.id).deletion == nil)
    model.delete(confirmation)
    #expect(model.activeDeletionID == nil)
    #expect(model.operationNotice?.operation == .deletion)
    #expect(model.operationNotice?.outcome == .failed)
}

@MainActor
@Test func knownDependenciesAndSubAgentActivityBlockOnlyTheAffectedDeletion() async throws {
    func session(_ id: String, parent: Session.ID? = nil, attachedTo: Session.ID? = nil) -> Session {
        Session(
            id: id, directory: "/fixture/workspace", title: nil, preview: "", updatedAt: .now,
            isArchived: attachedTo != nil, forkedFromID: nil, parentID: parent, attachedToID: attachedTo,
            activity: .notLoaded
        )
    }
    let parent = session("parent")
    let child = session("child", parent: parent.id)
    let nested = session("nested", parent: child.id)
    let unrelated = session("unrelated")
    let sessions = [parent, child, nested, unrelated]
    let catalog = SessionCatalog(sessions: sessions) { _ in .present }
    let (updates, sender) = AsyncThrowingStream.makeStream(of: SessionCatalogUpdate.self)
    let (received, acknowledgement) = AsyncStream.makeStream(of: Void.self)
    let source = LiveFixtureSource(catalog: catalog, updates: updates, acknowledgement: acknowledgement)
    let model = SessionBrowserModel(source: source)
    let load = Task { await model.load(request: model.loadRequest) }
    defer { sender.finish() }
    var acknowledgements = received.makeAsyncIterator()
    sender.yield(.catalog(catalog, request: 0))
    await acknowledgements.next()

    model.requestDeletion(parent)
    let confirmation = try #require(model.deletionConfirmation)
    model.deletionConfirmation = nil
    sender.yield(.activity(SessionActivityUpdate(id: nested.id, activity: .occupied)))
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: parent.id).deletion == .subAgentInUse)
    #expect(model.operationRestrictions(for: unrelated.id).deletion == nil)
    model.requestDeletion(parent)
    #expect(model.deletionConfirmation == nil)
    model.delete(confirmation)
    #expect(model.activeDeletionID == nil)
    #expect(model.operationNotice?.outcome == .failed)
    #expect(model.operationNotice?.message == String(localized: SessionBrowserModel.OperationRestriction.subAgentInUse.message))
    model.operationNotice = nil

    sender.yield(.activity(SessionActivityUpdate(id: nested.id, activity: .unknown)))
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: parent.id).deletion == .subAgentActivityUnconfirmed)
    sender.yield(.activity(SessionActivityUpdate(id: nested.id, activity: .notLoaded)))
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: parent.id).deletion == nil)

    for owner in [parent.id, nested.id] {
        let attached = session("attached", attachedTo: owner)
        let catalog = SessionCatalog(sessions: sessions + [attached]) { _ in .present }
        sender.yield(.catalog(catalog, request: 0))
        await acknowledgements.next()
        #expect(model.operationRestrictions(for: parent.id).deletion == .hasAttachments)
        #expect(model.operationRestrictions(for: attached.id).deletion == nil)
        #expect(model.operationRestrictions(for: unrelated.id).deletion == nil)
    }
    sender.yield(.catalog(catalog, request: 0))
    await acknowledgements.next()
    model.requestDeletion(parent)
    let reviewConfirmation = try #require(model.deletionConfirmation)
    #expect(reviewConfirmation.id == parent.id)
    let withProtectedReview = SessionCatalog(
        sessions: sessions, hiddenSessionIDs: ["review"], protectedReviewOwnerIDs: [nested.id]
    ) { _ in .present }
    sender.yield(.catalog(withProtectedReview, request: 0))
    await acknowledgements.next()
    #expect(model.operationRestrictions(for: parent.id).deletion == .protectedReview)
    #expect(model.operationRestrictions(for: unrelated.id).deletion == nil)
    model.deletionConfirmation = nil
    model.delete(reviewConfirmation)
    #expect(model.activeDeletionID == nil)
    #expect(model.operationNotice?.message == String(localized: SessionBrowserModel.OperationRestriction.protectedReview.message))

    sender.finish()
    await load.value
}

private actor RestartableLiveSource: LiveSessionSource {
    nonisolated let catalogScope: SessionCatalogScope = .indexed
    private let catalog: SessionCatalog
    let reportStart: AsyncStream<Int>.Continuation
    private var nextRun = 0
    private var receivers: [Int: @Sendable (SessionCatalogUpdate) async -> Void] = [:]
    private var exits: [Int: CheckedContinuation<Void, Never>] = [:]

    init(catalog: SessionCatalog, reportStart: AsyncStream<Int>.Continuation) {
        self.catalog = catalog
        self.reportStart = reportStart
    }

    func loadCatalog() async throws -> SessionCatalog { catalog }

    func observeCatalog(
        refreshes: AsyncStream<Int>, receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async throws {
        var requests = refreshes.makeAsyncIterator()
        guard let request = await requests.next() else { return }
        let run = nextRun
        nextRun += 1
        receivers[run] = receive
        await receive(.catalog(catalog, request: request, resolvingForks: true))
        // A cancelled connection can still be waiting for its worker to exit.
        await withCheckedContinuation { exit in
            exits[run] = exit
            reportStart.yield(run)
        }
    }

    func send(_ update: SessionCatalogUpdate, for run: Int) async {
        await receivers[run]?(update)
    }

    func finish(_ run: Int) {
        receivers.removeValue(forKey: run)
        exits.removeValue(forKey: run)?.resume()
    }
}

private struct LiveFixtureSource: LiveSessionSource, SessionDeletionSource {
    let catalogScope: SessionCatalogScope = .indexed
    let catalog: SessionCatalog
    let updates: AsyncThrowingStream<SessionCatalogUpdate, any Error>
    let acknowledgement: AsyncStream<Void>.Continuation
    var onDelete: (@Sendable (Session) async throws -> Void)? = nil

    func loadCatalog() async throws -> SessionCatalog { catalog }

    func delete(_ session: Session) async throws {
        guard let onDelete else {
            Issue.record("Catalog and activity updates must not submit a deletion")
            return
        }
        try await onDelete(session)
    }

    func observeCatalog(
        refreshes _: AsyncStream<Int>, receive: @escaping @Sendable (SessionCatalogUpdate) async -> Void
    ) async throws {
        defer { acknowledgement.finish() }
        for try await update in updates {
            await receive(update)
            acknowledgement.yield(())
        }
    }
}

struct DeletionFixtureSource: SessionSource, SessionDeletionSource {
    let catalogScope: SessionCatalogScope = .indexed
    let catalogSource: MutableSessionSource
    var onDelete: (@Sendable (Session) async throws -> Void)?

    func loadCatalog() async throws -> SessionCatalog { try await catalogSource.loadCatalog() }

    func delete(_ session: Session) async throws {
        guard let onDelete else {
            Issue.record("A stale deletion confirmation must not reach the data source")
            return
        }
        try await onDelete(session)
    }

}

private struct WorkspaceCleanupFixtureSource: SessionSource, WorkspaceCleanupSource {
    let catalogScope: SessionCatalogScope = .indexed
    let catalogSource: MutableSessionSource
    let preview: @Sendable (String) async throws -> WorkspaceCleanupPreview
    var cleanup: (@Sendable (WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult)?

    func loadCatalog() async throws -> SessionCatalog { try await catalogSource.loadCatalog() }

    func previewWorkspaceCleanup(at path: String) async throws -> WorkspaceCleanupPreview {
        try await preview(path)
    }

    func cleanupWorkspace(_ request: WorkspaceCleanupRequest) async throws -> WorkspaceCleanupResult {
        guard let cleanup else {
            Issue.record("The blocked dialog must not submit deletion")
            return WorkspaceCleanupResult(items: [], stopReason: nil)
        }
        return try await cleanup(request)
    }
}

actor MutableSessionSource: SessionSource, SessionMigrationSource {
    nonisolated let catalogScope: SessionCatalogScope = .demo
    nonisolated let supportsMigration: Bool
    private let onMigration: (@Sendable (Session, URL) async throws -> String)?
    private var catalog: SessionCatalog
    private var shouldFail = false

    enum Failure: Error { case refresh }

    init(catalog: SessionCatalog, supportsMigration: Bool = false,
         onMigration: (@Sendable (Session, URL) async throws -> String)? = nil) {
        self.catalog = catalog
        self.supportsMigration = supportsMigration
        self.onMigration = onMigration
    }

    func replace(with catalog: SessionCatalog) {
        self.catalog = catalog
        shouldFail = false
    }

    func fail() {
        shouldFail = true
    }

    func loadCatalog() async throws -> SessionCatalog {
        if shouldFail { throw Failure.refresh }
        return catalog
    }

    func migrate(_ session: Session, to directory: URL) async throws -> String {
        guard let onMigration else {
            Issue.record("A stale migration selection must not reach the data source")
            throw Failure.refresh
        }
        return try await onMigration(session, directory)
    }
}
