import Foundation
import Testing
@testable import CodexSessionManager
import SessionCore

@Test func reassemblesUTF8AcrossReadsAndSeparatesJSONLines() throws {
    var framer = JSONLineFramer()
    let payload = Data(#"{"id":1,"result":"会话"}"#.utf8)
    let split = try #require(payload.firstIndex(of: 0xE4))

    #expect(try framer.append(payload.prefix(split + 1)).isEmpty)
    var tail = payload.suffix(from: split + 1)
    tail.append(contentsOf: "\n{\"id\":2}\n{\"id\"".utf8)
    #expect(try framer.append(tail) == [payload, Data(#"{"id":2}"#.utf8)])
    #expect(try framer.append(Data(":3}\n".utf8)) == [Data(#"{"id":3}"#.utf8)])
}

@Test(arguments: ["0.170.0", "0.171.0-beta.1"])
func rejectsVersionsOlderThanIndexedListBaseline(version: String) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let connection = AppServerConnection()
    let script = #"""
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"codex-tui/%s (fixture)"}}\n' "$CODEX_HOME" "$FIXTURE_VERSION"
    read -r next
    """#
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        directory: root,
        environment: ["CODEX_HOME": root.path, "FIXTURE_VERSION": version]
    )
    do {
        try await CodexCatalogReader().initialize(connection, expectedHome: root)
        Issue.record("Expected the version check to reject the connection")
    } catch AppServerError.unsupportedVersion(let reported, let minimum) {
        #expect(reported == version)
        #expect(minimum == CodexCatalogReader.minimumIndexedListVersion)
    } catch {
        await connection.closeAndWait()
        throw error
    }
    await connection.closeAndWait()
}

@Test func openingWithoutALocalServiceLeavesTheCodexHomeUntouched() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appending(path: "missing-codex-home", directoryHint: .isDirectory)
    let launch = SessionBrowserLaunch(arguments: ["app"], environment: ["CODEX_HOME": home.path])

    #expect(launch.source.catalogScope == .indexed)
    await #expect(throws: CodexSharedSessionSource.ConnectionError.socketUnavailable) {
        _ = try await launch.source.loadCatalog()
    }
    #expect(!FileManager.default.fileExists(atPath: home.path))
}

@Test func workspacePreflightFindsAncestorOnlyDependenciesWhenProjectsCannotBeRead() async throws {
    let home = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let connection = AppServerConnection(requestTimeout: .seconds(2))
    let script = #"""
    response_id=0
    while read -r request; do
        response_id=$((response_id + 1))
        case "$request" in
        *'"method":"project/list"'*|*'"method":"project\/list"'*)
            printf '{"id":%d,"error":{"code":-32601,"message":"unavailable"}}\n' "$response_id"
            continue ;;
        *'"method":"thread/list"'*|*'"method":"thread\/list"'*) ;;
        *) exit 1 ;;
        esac
        case "$request" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
        case "$request" in
        *'"archived":true'*) data='[]' ;;
        *'"ancestorThreadId":"root"'*)
            data='[
                {"id":"agent","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"idle"},"parentThreadId":"root"},
                {"id":"review","cwd":"/fixture/other","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"source":{"subAgent":{"other":"guardian"}}}
            ]' ;;
        *'"attachedToThreadId":"agent"'*)
            data='[{"id":"attached","cwd":"/fixture/other","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"attachedToThreadId":"agent","forkedFromId":"agent"}]' ;;
        *'"attachedToThreadId":'*) data='[]' ;;
        *'"ancestorThreadId":'*) exit 1 ;;
        *) data='[
            {"id":"root","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"historyMode":"legacy","forkedFromId":"earlier"},
            {"id":"fork","cwd":"/fixture/other","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"historyMode":"legacy","forkedFromId":"agent"},
            {"id":"unresolved","cwd":"/fixture/other","name":"Unresolved Fork","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"historyMode":"legacy"}
        ]' ;;
        esac
        data=$(printf '%s' "$data" | tr -d '\n')
        printf '{"id":%d,"result":{"data":%s}}\n' "$response_id" "$data"
    done
    """#
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
        directory: home, environment: ["PATH": "/usr/bin:/bin"]
    )
    do {
        let scratch = CodexScratch(temporaryDirectory: home)
        let preview = try await CodexWorkspaceCleanupReader(
            catalogReader: CodexCatalogReader(), connection: connection,
            forkMetadata: CodexForkMetadataLoader(scratch: scratch), scratch: scratch, home: home, searchPath: "/bin"
        ).preview(at: "/fixture/selected")
        #expect(preview.sessions.map(\.id) == ["root"])
        #expect(preview.subAgentCount == 1)
        #expect(preview.projects.isEmpty)
        #expect(Set(preview.issues) == [
            .fork, .outsideAttachment, .outsideCascade, .protectedReview, .inUse, .relationshipsUnconfirmed, .projectsUnconfirmed
        ])
        let related = preview.relatedSessionsByIssue.mapValues { $0.map(\.id) }
        #expect(related[.fork] == ["root", "fork"])
        #expect(related[.outsideAttachment] == ["root", "attached"])
        #expect(related[.outsideCascade] == ["root"])
        #expect(related[.protectedReview] == ["root"])
        #expect(related[.inUse] == ["root"])
        #expect(related[.relationshipsUnconfirmed] == ["root", "unresolved"])
        #expect(preview.relatedSessionsByIssue[.relationshipsUnconfirmed]?.last?.directory == "/fixture/other")
    } catch {
        await connection.closeAndWait()
        throw error
    }
    await connection.closeAndWait()
}

@MainActor
@Test(arguments: [false, true])
func onlyRelatedAutomaticReviewsBlockSessionAndWorkspaceDeletion(hasAttachedReview: Bool) async throws {
    let home = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let connection = AppServerConnection(requestTimeout: .seconds(2))
    let script = #"""
    response_id=0
    while read -r request; do
        response_id=$((response_id + 1))
        case "$request" in
        *'"method":"project/list"'*|*'"method":"project\/list"'*) data='[]' ;;
        *'"method":"thread/list"'*|*'"method":"thread\/list"'*)
            case "$request" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
            case "$request" in
            *'"archived":true'*|*'"ancestorThreadId":'*) data='[]' ;;
            *'"attachedToThreadId":"root"'*)
                data='[]'
                if [ "$ATTACHED_REVIEW" = yes ]; then
                    data='[{"id":"attached","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"idle"},"historyMode":"legacy","attachedToThreadId":"root","source":{"subAgent":{"other":"guardian"}}}]'
                fi ;;
            *'"attachedToThreadId":'*) exit 1 ;;
            *) data='[
                {"id":"root","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"historyMode":"paginated","forkedFromId":"earlier"},
                {"id":"unrelated","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"active"},"historyMode":"legacy","source":{"subAgent":{"other":"guardian"}}}
            ]' ;;
            esac ;;
        *) exit 1 ;;
        esac
        data=$(printf '%s' "$data" | tr -d '\n')
        printf '{"id":%d,"result":{"data":%s}}\n' "$response_id" "$data"
    done
    """#
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: home,
        environment: ["PATH": "/usr/bin:/bin", "ATTACHED_REVIEW": hasAttachedReview ? "yes" : "no"]
    )
    do {
        let scratch = CodexScratch(temporaryDirectory: home)
        let preview = try await CodexWorkspaceCleanupReader(
            catalogReader: CodexCatalogReader(), connection: connection,
            forkMetadata: CodexForkMetadataLoader(scratch: scratch), scratch: scratch, home: home, searchPath: "/bin"
        ).preview(at: "/fixture/selected")
        #expect(preview.sessions.map(\.id) == ["root"])
        #expect(preview.issues == (hasAttachedReview ? [.protectedReview] : []))
        #expect(preview.relatedSessionsByIssue[.protectedReview]?.map(\.id) == (hasAttachedReview ? ["root"] : nil))
        #expect(preview.removalOrder?.map(\.id) == (hasAttachedReview ? nil : ["root"]))

        let catalog = try await CodexCatalogReader().read(connection)
        let session = try #require(catalog.sessionsByID["root"])
        #expect(catalog.directories.first?.sessions.map(\.id) == [session.id])
        let updated = catalog.applyingForkOrigins([:], isIncomplete: true)
        let source = DeletionFixtureSource(catalogSource: MutableSessionSource(catalog: updated))
        let model = SessionBrowserModel(source: source)
        await model.load(request: model.refreshRequest)
        #expect(model.operationRestrictions(for: session.id).deletion == (hasAttachedReview ? .protectedReview : nil))
        model.requestDeletion(session)
        #expect((model.deletionConfirmation == nil) == hasAttachedReview)
    } catch {
        await connection.closeAndWait()
        throw error
    }
    await connection.closeAndWait()
}

private enum CleanupProjectResponse: String, CaseIterable {
    case repeatedCursor, invalidDetail, unrelatedDetail, disconnected
}

@Test(arguments: CleanupProjectResponse.allCases)
private func workspaceCleanupKeepsProjectsWithUnverifiedMetadata(response: CleanupProjectResponse) async throws {
    let home = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let connection = AppServerConnection(requestTimeout: .seconds(2))
    let script = #"""
    response_id=0
    project='{"id":"project","name":"Fixture project","roots":[{"path":"/fixture/selected"}]}'
    while read -r request; do
        response_id=$((response_id + 1))
        case "$request" in
        *'"method":"thread/list"'*|*'"method":"thread\/list"'*)
            case "$request" in
            *'"archived":true'*|*'"ancestorThreadId":'*) result='{"data":[]}' ;;
            *) result='{"data":[{"id":"root","cwd":"/fixture/selected","preview":"","updatedAt":1,"status":{"type":"notLoaded"},"historyMode":"legacy","forkedFromId":"earlier","projectId":"project"}]}' ;;
            esac ;;
        *'"method":"project/list"'*|*'"method":"project\/list"'*)
            case "$PROJECT_RESPONSE" in
            disconnected) exit 0 ;;
            repeatedCursor) result='{"data":['"$project"'],"nextCursor":"same-page"}' ;;
            *) result='{"data":['"$project"']}' ;;
            esac ;;
        *'"method":"project/read"'*|*'"method":"project\/read"'*)
            case "$PROJECT_RESPONSE" in
            invalidDetail) result='{"project":{"id":"project","name":"Fixture project"}}' ;;
            unrelatedDetail) result='{"project":{"id":"other","name":"Other project","roots":[]}}' ;;
            *) exit 1 ;;
            esac ;;
        *) exit 1 ;;
        esac
        printf '{"id":%d,"result":%s}\n' "$response_id" "$result"
    done
    """#
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: home,
        environment: ["PATH": "/usr/bin:/bin", "PROJECT_RESPONSE": response.rawValue]
    )
    let scratch = CodexScratch(temporaryDirectory: home)
    let reader = CodexWorkspaceCleanupReader(
        catalogReader: CodexCatalogReader(), connection: connection,
        forkMetadata: CodexForkMetadataLoader(scratch: scratch), scratch: scratch, home: home, searchPath: "/bin"
    )
    do {
        let preview = try await reader.preview(at: "/fixture/selected")
        #expect(response != .disconnected)
        #expect(preview.removalOrder?.map(\.id) == ["root"])
        switch response {
        case .repeatedCursor:
            #expect(preview.issues == [.projectsUnconfirmed])
            #expect(preview.projects.isEmpty)
        case .invalidDetail, .unrelatedDetail:
            #expect(preview.issues.isEmpty)
            #expect(preview.projects.map(\.id) == ["project"])
            #expect(preview.projects.first?.disposition == .unconfirmed)
        case .disconnected:
            break
        }
    } catch AppServerError.disconnected where response == .disconnected {
        // A lost connection invalidates the session snapshot as well.
    } catch {
        await connection.closeAndWait()
        throw error
    }
    await connection.closeAndWait()
}

@Test(arguments: [false, true])
func aLostMigrationReplyRequiresAnIndexedDestination(indexMoved: Bool) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = AppServerConnection(requestTimeout: .seconds(2))
    let observer = AppServerConnection(requestTimeout: .seconds(2))
    let original = "/fixture/source"
    let target = "/fixture/target"
    let session = Session(
        id: "migration-fixture", directory: original, title: nil, preview: "", updatedAt: .now,
        isArchived: false, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded
    )
    let shell = URL(fileURLWithPath: "/bin/sh")
    let writerScript = #"""
    read -r request || exit 1
    case "$request" in *'"method":"thread\/resume"'*|*'"method":"thread/resume"'*) ;; *) exit 1 ;; esac
    case "$request" in *'"threadId":"migration-fixture"'*) ;; *) exit 1 ;; esac
    case "$request" in *'"cwd":"\/fixture\/target"'*|*'"cwd":"/fixture/target"'*) ;; *) exit 1 ;; esac
    printf 'received' > submitted
    """#
    let observerScript = #"""
    response_id=0
    while read -r request; do
        case "$request" in *'"method":"thread\/list"'*|*'"method":"thread/list"'*) ;; *) exit 1 ;; esac
        case "$request" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
        response_id=$((response_id + 1))
        printf '{"id":%d,"result":{"data":[{"id":"migration-fixture","cwd":"%s","preview":"","updatedAt":1,"status":{"type":"notLoaded"}}]}}\n' "$response_id" "$INDEXED_CWD"
    done
    """#
    do {
        try await writer.open(executable: shell, arguments: ["-c", writerScript], directory: root, environment: [:])
        try await observer.open(
            executable: shell, arguments: ["-c", observerScript], directory: root,
            environment: ["INDEXED_CWD": indexMoved ? target : original]
        )
        if indexMoved {
            try await CodexSessionMigration.resumeAndVerify(
                session, at: target, on: writer, reader: CodexCatalogReader(), observer: observer
            )
        } else {
            await #expect(throws: SessionMigrationError.resultUnconfirmed) {
                try await CodexSessionMigration.resumeAndVerify(
                    session, at: target, on: writer, reader: CodexCatalogReader(), observer: observer
                )
            }
        }
        #expect(try String(contentsOf: root.appending(path: "submitted"), encoding: .utf8) == "received")
    } catch {
        await writer.closeAndWait()
        await observer.closeAndWait()
        throw error
    }
    await writer.closeAndWait()
    await observer.closeAndWait()
}

@Test(arguments: [false, true])
func deletionReadbackChecksHistoryEvenWithoutAttachments(hasResidualHistory: Bool) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let observer = AppServerConnection(requestTimeout: .seconds(2))
    let script = #"""
    read -r request || exit 1
    case "$request" in *'"method":"thread\/attachment\/list"'*|*'"method":"thread/attachment/list"'*) ;; *) exit 1 ;; esac
    printf '{"id":1,"result":{"data":[],"nextCursor":null}}\n'
    read -r request || exit 1
    case "$request" in *'"method":"thread\/turns\/list"'*|*'"method":"thread/turns/list"'*) ;; *) exit 1 ;; esac
    printf '{"id":2,"error":{"code":-32600,"message":"%s"}}\n' "$HISTORY_ERROR"
    """#
    let historyError = hasResidualHistory
        ? "invalid paginated history lineage for fixture: missing source rollout"
        : "thread not loaded: fixture"
    do {
        try await observer.open(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: root,
            environment: ["HISTORY_ERROR": historyError]
        )
        let state = try await CodexSessionDeletion.readRemainingRecords(for: "fixture", on: observer)
        #expect(state == (hasResidualHistory ? .partiallyRemoved : .removed))
    } catch {
        await observer.closeAndWait()
        throw error
    }
    await observer.closeAndWait()
}

private enum DeletionCompletionCase: CaseIterable {
    case alreadyRemoved, partialThenRemoved, stillPartial, indeterminate, rejectedPresent, rejectedUnconfirmed
}

@Test(arguments: DeletionCompletionCase.allCases)
private func deletionCompletionRetriesOnlyOnceForConfirmedResidue(_ scenario: DeletionCompletionCase) async throws {
    let expected: (states: [CodexSessionDeletion.Readback], retries: [Bool], succeeds: Bool) = switch scenario {
    case .alreadyRemoved: ([.removed], [false], true)
    case .partialThenRemoved: ([.partiallyRemoved, .removed], [false, true], true)
    case .stillPartial: ([.partiallyRemoved, .partiallyRemoved], [false, true], false)
    case .indeterminate: ([.unconfirmed], [false], false)
    case .rejectedPresent: ([.present], [false], false)
    case .rejectedUnconfirmed: ([.unconfirmed], [false], false)
    }
    let receipt: CodexSessionDeletion.Receipt = switch scenario {
    case .rejectedPresent, .rejectedUnconfirmed: .rejected(.busy)
    default: .missing
    }
    var states = expected.states
    var submissions: [Bool] = []
    let complete = {
        try await CodexSessionDeletion.completeRemoval(submit: { retry in
            submissions.append(retry)
            return receipt
        }, readBack: {
            guard !states.isEmpty else {
                Issue.record("Deletion read back more times than the scenario permits")
                throw SessionDeletionError.resultUnconfirmed
            }
            return states.removeFirst()
        })
    }
    if expected.succeeds {
        try await complete()
    } else if scenario == .rejectedPresent {
        await #expect(throws: CodexSessionDeletion.Failure.busy) { try await complete() }
    } else {
        await #expect(throws: SessionDeletionError.resultUnconfirmed) { try await complete() }
    }
    #expect(submissions == expected.retries)
    #expect(states.isEmpty)
}

enum DeletionIndexChange: Sendable, CaseIterable {
    case knownFork
    case unresolvedFork
}

@Test(arguments: DeletionIndexChange.allCases)
func deletionRechecksScopeAfterTheIndexSnapshotChanges(change: DeletionIndexChange) async throws {
    let home = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: home) }
    let target = UUID().uuidString
    let newcomer = UUID().uuidString
    let script = #"""
    for response_id in 1 2 3 4; do
        read -r request || exit 1
        case "$request" in *'"method":"thread/list"'*|*'"method":"thread\/list"'*) ;; *) exit 1 ;; esac
        printf '{"id":%d,"result":{"data":[' "$response_id"
        if [ "$response_id" = 1 ] || [ "$response_id" = 3 ]; then
            printf '{"id":"%s","cwd":"/fixture","preview":"","historyMode":"legacy","status":{"type":"notLoaded"},"updatedAt":1,"forkedFromId":"earlier"}' "$TARGET"
        fi
        if [ "$response_id" = 3 ]; then
            printf ',{"id":"%s","cwd":"/other","preview":"","historyMode":"legacy","status":{"type":"notLoaded"},"updatedAt":2%s}' "$NEWCOMER" "$RELATION"
        fi
        printf '],"nextCursor":null}}\n'
    done
    """#
    let relation: String
    let expected: CodexSessionDeletion.Failure
    switch change {
    case .knownFork:
        relation = #","forkedFromId":"\#(target)""#
        expected = .forkReference
    case .unresolvedFork:
        relation = ""
        expected = .relationshipsUnconfirmed
    }
    let observer = AppServerConnection()
    do {
        try await observer.open(
            executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script], directory: home,
            environment: ["TARGET": target, "NEWCOMER": newcomer, "RELATION": relation]
        )
        let reader = CodexCatalogReader()
        let metadata = CodexForkMetadataLoader(scratch: CodexScratch(temporaryDirectory: home))
        let (initial, pending) = try await reader.readIndex(observer)
        #expect(!initial.hasForkInDeletionScope(of: target))
        _ = try await metadata.resolve(pending, in: home, searchPath: "/usr/bin:/bin")
        await #expect(throws: expected) {
            try await CodexSessionDeletion.recheckDeletionScope(
                of: target, descendants: [Session.ID](), reader: reader, observer: observer, metadata: metadata, home: home
            )
        }
    } catch {
        await observer.closeAndWait()
        throw error
    }
    await observer.closeAndWait()
}

@Test(arguments: [false, true], [false, true])
func deletionAcceptsAnAdditionalRolloutUUIDWhileCheckingFileIdentity(archived: Bool, compressed: Bool) throws {
    let home = canonicalDirectoryURL(try makeTemporaryDirectory())
    defer { try? FileManager.default.removeItem(at: home) }
    let parent = home.appending(path: archived ? "archived_sessions" : "sessions/2026/11/27")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let targetID = UUID().uuidString.lowercased()
    let additionalID = UUID().uuidString.lowercased()
    func session(_ id: Session.ID) -> Session {
        Session(id: id, directory: "/fixture", title: nil, preview: "", updatedAt: .now,
                isArchived: archived, forkedFromID: nil, parentID: nil, attachedToID: nil, activity: .notLoaded)
    }
    let name = "rollout-2026-11-27T13-26-00-\(targetID)_\(additionalID).jsonl"
    let rollout = parent.appending(path: compressed ? name + ".zst" : name)
    try Data().write(to: rollout)
    let storage = CodexDeletionStorage(home: home, sqlite: home)
    let fileIdentity = try storage.rolloutIdentity(rollout, session: session(targetID))
    let identity = try #require(fileIdentity)
    #expect(identity.stillAtPath())
    #expect(throws: CodexSessionDeletion.Failure.rolloutPathUnsupported) {
        try storage.rolloutIdentity(rollout, session: session(additionalID))
    }

    let linked = parent.appending(path: "linked-rollout")
    try FileManager.default.linkItem(at: rollout, to: linked)
    #expect(throws: CodexSessionDeletion.Failure.storageUnconfirmed) {
        try storage.rolloutIdentity(rollout, session: session(targetID))
    }
}

@Test func readsEveryPageOfOrdinaryAndArchivedSessions() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let present = root.appending(path: "Present", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: present, withIntermediateDirectories: false)
    let linked = root.appending(path: "Linked", directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: present)

    let executable = root.appending(path: "fixture-codex", directoryHint: .notDirectory)
    let script = #"""
    #!/bin/sh
    set -eu
    missing_owner="00000000-0000-4000-8000-000000000001"
    read_list() {
        read -r request
        case "$request" in *'"method":"thread\/list"'*|*'"method":"thread/list"'*) ;; *) exit 1 ;; esac
        case "$request" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
    }
    read -r request
    case "$request" in *'"method":"initialize"'*) ;; *) exit 1 ;; esac
    case "$request" in *'"experimentalApi":true'*) ;; *) exit 1 ;; esac
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"codex-tui/0.171.0 (fixture)"}}\n' "$CODEX_HOME"
    read -r request
    case "$request" in *'"method":"initialized"'*) ;; *) exit 1 ;; esac
    read_list
    case "$request" in *'"archived":false'*) ;; *) exit 1 ;; esac
    case "$request" in *'"modelProviders":[]'*) ;; *) exit 1 ;; esac
    case "$request" in *'"subAgentThreadSpawn"'*) ;; *) exit 1 ;; esac
    printf '{"method":"thread/status/changed","params":{}}\n'
    printf '%s' '{"id":2,"result":{"data":['
    printf '{"id":"parent","cwd":"%s/Present","preview":"","name":"Guardian review","source":"cli","updatedAt":12,"historyMode":"paginated","status":{"type":"active"}},' "$CODEX_HOME"
    printf '{"id":"guardian","cwd":"%s/ReviewsOnly","preview":"Approval review","name":"Guardian review","source":{"subAgent":{"other":"guardian"}},"updatedAt":16,"historyMode":"legacy","status":{"type":"active"}}' "$CODEX_HOME"
    printf '%s\n' '],"nextCursor":"ordinary-next"}}'
    read_list
    case "$request" in *'"cursor":"ordinary-next"'*) ;; *) exit 1 ;; esac
    printf '%s' '{"id":3,"result":{"data":['
    printf '{"id":"child","cwd":"%s/Present","preview":"","source":{"subAgent":{"other":"fixture-helper"}},"updatedAt":9,"parentThreadId":"parent","historyMode":"legacy","status":{"type":"idle"}},' "$CODEX_HOME"
    printf '{"id":"orphan-signal","cwd":"%s/Present","preview":"","updatedAt":8,"parentThreadId":"%s","historyMode":"legacy","status":{"type":"notLoaded"}}' "$CODEX_HOME" "$missing_owner"
    printf '%s\n' '],"nextCursor":null}}'
    read_list
    case "$request" in *'"archived":true'*) ;; *) exit 1 ;; esac
    printf '%s' '{"id":4,"result":{"data":['
    printf '{"id":"archive","cwd":"%s/Absent","preview":"","updatedAt":3,"historyMode":"legacy","status":{"type":"notLoaded"}},' "$CODEX_HOME"
    printf '{"id":"archived-guardian","cwd":"%s/ReviewsOnly","preview":"","name":"Renamed review","source":{"subAgent":{"other":"guardian"}},"updatedAt":4,"historyMode":"legacy","status":{"type":"notLoaded"}}' "$CODEX_HOME"
    printf '%s\n' '],"nextCursor":"archive-next"}}'
    read_list
    case "$request" in *'"cursor":"archive-next"'*) ;; *) exit 1 ;; esac
    printf '{"id":5,"result":{"data":[{"id":"old","cwd":"%s/Linked","preview":"","source":{"subAgent":"review"},"updatedAt":2,"historyMode":"legacy","status":{"type":"systemError"}}],"nextCursor":null}}\n' "$CODEX_HOME"
    read_list
    case "$request" in *'"archived":false'*) ;; *) exit 1 ;; esac
    case "$request" in *'"attachedToThreadId":"parent"'*) ;; *) exit 1 ;; esac
    printf '%s' '{"id":6,"result":{"data":['
    printf '{"id":"attached","cwd":"%s/Present","preview":"","updatedAt":13,"attachedToThreadId":"parent","historyMode":"paginated","status":{"type":"notLoaded"}},' "$CODEX_HOME"
    printf '{"id":"attached-guardian","cwd":"%s/ReviewsOnly","preview":"","source":{"subAgent":{"other":"guardian"}},"updatedAt":17,"attachedToThreadId":"parent","historyMode":"legacy","status":{"type":"notLoaded"}}' "$CODEX_HOME"
    printf '%s\n' '],"nextCursor":null}}'
    read_list
    case "$request" in *'"archived":true'*) ;; *) exit 1 ;; esac
    case "$request" in *'"attachedToThreadId":"parent"'*) ;; *) exit 1 ;; esac
    printf '{"id":7,"result":{"data":[{"id":"archived-attachment","cwd":"%s/Linked","preview":"","updatedAt":14,"attachedToThreadId":"parent","historyMode":"paginated","status":{"type":"notLoaded"}}],"nextCursor":null}}\n' "$CODEX_HOME"
    response_id=7
    for owner in "$missing_owner" attached archived-attachment orphan-attachment; do
        for archived in false true; do
            read_list
            case "$request" in *'"attachedToThreadId":"'"$owner"'"'*) ;; *) exit 1 ;; esac
            case "$request" in *'"archived":'"$archived"*) ;; *) exit 1 ;; esac
            response_id=$((response_id + 1))
            if [ "$owner" = "$missing_owner" ] && [ "$archived" = true ]; then
                printf '{"id":%d,"result":{"data":[{"id":"orphan-attachment","cwd":"%s/Present","preview":"","updatedAt":7,"attachedToThreadId":"%s","historyMode":"paginated","status":{"type":"notLoaded"}}],"nextCursor":null}}\n' "$response_id" "$CODEX_HOME" "$missing_owner"
            else
                printf '{"id":%d,"result":{"data":[],"nextCursor":null}}\n' "$response_id"
            fi
        done
    done
    for ignored in 1 2 3 4 5 6 7 8; do
        read -r request
        case "$request" in *'"method":"thread\/read"'*|*'"method":"thread/read"'*) ;; *) exit 1 ;; esac
        case "$request" in *'"includeTurns":false'*) ;; *) exit 1 ;; esac
        response_id=$(printf '%s' "$request" | /usr/bin/sed -E 's/.*"id":([0-9]+).*/\1/')
        thread_id=$(printf '%s' "$request" | /usr/bin/sed -E 's/.*"threadId":"([^"]+)".*/\1/')
        case "$thread_id" in
            archive) printf '{"id":%s,"result":{"thread":{"id":"archive","forkedFromId":"parent"}}}\n' "$response_id" ;;
            old) printf '{"id":%s,"error":{"code":-32600,"message":"thread not loaded"}}\n' "$response_id" ;;
            parent|child|attached|archived-attachment|orphan-signal|orphan-attachment)
                printf '{"id":%s,"result":{"thread":{"id":"%s"}}}\n' "$response_id" "$thread_id" ;;
            *) exit 1 ;;
        esac
    done
    """#
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let source = CodexFixtureCopySource(executable: executable, isolatedHome: root, pageSize: 2)
    let catalog = try await source.loadCatalog()

    #expect(Set(catalog.sessionsByID.keys) == [
        "parent", "child", "archive", "old", "attached", "archived-attachment", "orphan-signal", "orphan-attachment"
    ])
    #expect(catalog.directories.allSatisfy { $0.name != "ReviewsOnly" })
    #expect(catalog.sessionsByID["parent"]?.activity == .running)
    #expect(catalog.sessionsByID["child"]?.activity == .occupied)
    #expect(catalog.sessionsByID["child"]?.parentID == "parent")
    #expect(catalog.sessionsByID["attached"]?.attachedToID == "parent")
    #expect(catalog.sessionsByID["archived-attachment"]?.attachedToID == "parent")
    #expect(catalog.sessionsByID["archived-attachment"]?.isArchived == true)
    let missingOwner = "00000000-0000-4000-8000-000000000001"
    let presentWorkspace = try #require(catalog.directories.first { $0.name == "Present" })
    let recoveredOrphan = try #require(presentWorkspace.treeRows.first { $0.id == .session("orphan-attachment") })
    #expect(recoveredOrphan.parentRowID == .missingParent(workspace: presentWorkspace.id, parent: missingOwner))
    #expect(recoveredOrphan.session?.isArchived == true)
    #expect(catalog.sessionsByID["archive"]?.activity == .notLoaded)
    #expect(catalog.sessionsByID["archive"]?.forkedFromID == "parent")
    #expect(catalog.forkChildrenByID["parent"]?.map(\.id) == ["archive"])
    #expect(catalog.hasForkInDeletionScope(of: "parent"))
    #expect(catalog.hasIncompleteForkMetadata)
    #expect(catalog.sessionsByID["old"]?.isArchived == true)
    #expect(catalog.entry(for: .session("old")) == nil)
    #expect(catalog.directories.first { $0.name == "Present" }?.availability == .present)
    #expect(catalog.directories.first { $0.name == "Linked" }?.availability == .present)
    let missing = try #require(catalog.directories.first { $0.name == "Absent" })
    #expect(missing.availability == .missing)

    try FileManager.default.createDirectory(
        at: URL(fileURLWithPath: missing.path, isDirectory: true),
        withIntermediateDirectories: false
    )
    let refreshed = try await source.loadCatalog()
    #expect(refreshed.sessionsByID.keys == catalog.sessionsByID.keys)
    let restored = try #require(refreshed.directories.first { $0.id == missing.id })
    #expect(restored.availability == .present)
    #expect(restored.sessions.map(\.id) == missing.sessions.map(\.id))
    #expect(refreshed.sessionsByID["archive"]?.isArchived == true)
}

@Test(arguments: [false, true])
func refusesInconsistentCodexCatalog(duplicateInArchive: Bool) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appending(path: "fixture-codex")
    let historyMode = duplicateInArchive ? "legacy" : "paginated"
    let thread = #"{"id":"parent","cwd":"/tmp","preview":"","updatedAt":1,"historyMode":"\#(historyMode)","status":{"type":"notLoaded"}}"#
    let archive = duplicateInArchive ? thread : ""
    let script = #"""
    #!/bin/sh
    set -eu
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"codex-tui/0.171.0 (fixture)"}}\n' "$CODEX_HOME"
    read -r initialized
    read -r ordinary
    printf '%s\n' '{"id":2,"result":{"data":[\#(thread)]}}'
    read -r archived
    printf '%s\n' '{"id":3,"result":{"data":[\#(archive)]}}'
    if read -r attachment; then
        printf '%s\n' '{"id":4,"result":{"data":[\#(thread)]}}'
    fi
    """#
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let source = CodexFixtureCopySource(executable: executable, isolatedHome: root)
    do {
        _ = try await source.loadCatalog()
        Issue.record("An inconsistent list should fail rather than replace the catalog")
    } catch AppServerError.inconsistentCatalog {
        // The caller can retain the previous successfully verified catalog.
    }
}

@Test func reportsDisconnectWhileAwaitingReply() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let connection = AppServerConnection(requestTimeout: .seconds(2))
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "read -r request; exit 0"],
        directory: root,
        environment: [:]
    )
    do {
        let _: String = try await connection.request("initialize", parameters: "")
        Issue.record("The server closed stdout before replying")
    } catch AppServerError.disconnected {
        // EOF releases the waiting request.
    }
    await connection.close()
}

@Test func timesOutAnUnansweredRequest() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let connection = AppServerConnection(requestTimeout: .milliseconds(250))
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", "read -r request; read -r next"],
        directory: root,
        environment: [:]
    )
    do {
        let _: String = try await connection.request("initialize", parameters: "")
        Issue.record("The server had no reply")
    } catch AppServerError.timedOut {
        // The timeout closes the process and releases the waiting request.
    }
    await connection.close()
}

#if DEBUG
@Test func verifiesTheUnixWebSocketUpgradeResponse() {
    let key = "dGhlIHNhbXBsZSBub25jZQ=="
    let response = [
        "HTTP/1.1 101 Switching Protocols",
        "Upgrade: websocket",
        "Connection: keep-alive, Upgrade",
        "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
    ].joined(separator: "\r\n")
    #expect(UnixWebSocketUpgrade.accepts(response, key: key))
    #expect(!UnixWebSocketUpgrade.accepts(response, key: "another-key"))
    #expect(!UnixWebSocketUpgrade.accepts(response.replacingOccurrences(of: "101", with: "200"), key: key))
    #expect(!UnixWebSocketUpgrade.accepts(response.replacingOccurrences(of: "keep-alive, Upgrade", with: "close"), key: key))
    #expect(!UnixWebSocketUpgrade.accepts(response + "\r\nSec-WebSocket-Extensions: example", key: key))
}

@Test func checksSocketAliasSeparatelyFromSharedFixtureStorage() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let fixture = root.appending(path: "fixture", directoryHint: .isDirectory)
    let socketDirectory = root.appending(path: "socket-directory", directoryHint: .isDirectory)
    let manager = FileManager.default
    for directory in [fixture, socketDirectory, fixture.appending(path: "store", directoryHint: .isDirectory),
                      fixture.appending(path: "store-sqlite", directoryHint: .isDirectory)] {
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
    }
    let endpoint = socketDirectory.appending(path: "endpoint", directoryHint: .notDirectory)
    try Data().write(to: endpoint)
    let alias = fixture.appending(path: "app.sock", directoryHint: .notDirectory)
    try manager.createSymbolicLink(at: alias, withDestinationURL: endpoint)

    let source = CodexSharedSessionSource(location: .fixture(path: fixture.path))
    await #expect(throws: CodexSharedSessionSource.ConnectionError.invalidSocket) {
        _ = try await source.loadCatalog()
    }

    let sqliteHome = fixture.appending(path: "store-sqlite", directoryHint: .isDirectory)
    try manager.removeItem(at: sqliteHome)
    try manager.createSymbolicLink(at: sqliteHome, withDestinationURL: socketDirectory)
    await #expect(throws: CodexSharedSessionSource.ConnectionError.invalidFixture) {
        _ = try await source.loadCatalog()
    }
}

@Test(arguments: ["0.171.0", "0.173.0", "0.200.0"])
func readsIndexedCatalogAndSeparatesActivityNotifications(version: String) async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let connection = AppServerConnection()
    let script = #"""
    set -eu
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"codex-tui/%s (fixture)"}}\n' "$CODEX_HOME" "$FIXTURE_VERSION"
    read -r initialized
    read -r ordinary
    case "$ordinary" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
    printf '%s\n' '{"method":"thread/status/changed","params":{"threadId":"fixture","status":{"type":"active"}}}'
    printf '%s\n' '{"id":2,"result":{"data":[{"id":"fixture","cwd":"/tmp","preview":"","updatedAt":1,"historyMode":"legacy","status":{"type":"active"}}]}}'
    read -r archived
    case "$archived" in *'"useStateDbOnly":true'*) ;; *) exit 1 ;; esac
    printf '%s\n' '{"id":3,"result":{"data":[]}}'
    printf '%s\n' '{"method":"thread/status/changed","params":{"threadId":"fixture","status":{"type":"idle"}}}'
    read -r wait_for_disconnect
    """#
    try await connection.open(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script],
        directory: root,
        environment: ["CODEX_HOME": root.path, "FIXTURE_VERSION": version]
    )
    do {
        let reader = CodexCatalogReader()
        let reportedVersion = try await reader.initialize(connection, expectedHome: root)
        #expect(reportedVersion == version)
        var updates = await connection.observeActivity().makeAsyncIterator()
        let catalog = try await reader.read(connection)
        #expect(catalog.sessionsByID["fixture"]?.activity == .running)
        #expect(catalog.hasIncompleteForkMetadata)
        let first = try await updates.next()
        #expect(first?.id == "fixture")
        #expect(first?.activity == .running)
        let last = try await updates.next()
        #expect(last?.activity == .occupied)
        await connection.closeAndWait()
    } catch {
        await connection.closeAndWait()
        throw error
    }
}

@Test func passesOpaqueFixtureFilesToCodexWithoutImportingConfiguration() async throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let sqlite = root.appending(path: "sqlite", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sqlite, withIntermediateDirectories: false)
    let database = sqlite.appending(path: "state_42.sqlite")
    let original = Data("opaque fixture data".utf8)
    try original.write(to: database)
    let sessions = root.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
    let rollout = sessions.appending(path: "rollout.jsonl")
    try Data("original".utf8).write(to: rollout)
    try Data().write(to: root.appending(path: "config.toml"))
    try Data().write(to: sqlite.appending(path: "logs_2.sqlite"))

    let executable = root.appending(path: "fixture-codex")
    let script = #"""
    #!/bin/sh
    set -eu
    test . -ef "$CODEX_HOME"
    test "$HOME" = "$CODEX_HOME"
    test "$CODEX_SQLITE_HOME" = "$CODEX_HOME"
    test ! -e "$CODEX_HOME/config.toml"
    test ! -e "$CODEX_HOME/logs_2.sqlite"
    test "$(cat "$CODEX_HOME/state_42.sqlite")" = "opaque fixture data"
    test "$(cat "$CODEX_HOME/sessions/rollout.jsonl")" = "original"
    if (printf 'forbidden' > "$(dirname "$0")/outside-marker") 2>/dev/null; then exit 1; fi
    printf 'changed' > "$CODEX_HOME/sessions/rollout.jsonl"
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"codex-tui/0.171.0 (fixture)"}}\n' "$CODEX_HOME"
    read -r initialized
    read -r ordinary
    printf '{"id":2,"result":{"data":[{"id":"fixture","cwd":"%s","name":"隔离会话标题","preview":"","updatedAt":1,"historyMode":"paginated","status":{"type":"notLoaded"}}]}}\n' "$CODEX_HOME"
    read -r archived
    printf '{"id":3,"result":{"data":[]}}\n'
    read -r attached
    printf '{"id":4,"result":{"data":[]}}\n'
    read -r archived_attachment
    printf '{"id":5,"result":{"data":[]}}\n'
    read -r metadata
    printf '%s\n' '{"id":6,"result":{"thread":{"id":"fixture"}}}'
    """#
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let scratch = CodexScratch(temporaryDirectory: root, purpose: .fixtureCopy)
    let abandoned: URL
    do {
        let lease = try #require(try scratch.acquire())
        defer { lease.release() }
        abandoned = try lease.makeBatch()
        try original.write(to: abandoned.appending(path: "state_42.sqlite"))
    }
    let wronglySelectedCopy = CodexFixtureSource(
        libraryPath: abandoned.path, executablePath: executable.path, sqlitePath: nil, scratch: scratch
    )
    await #expect(throws: CodexFixtureError.managedCopy) {
        _ = try await wronglySelectedCopy.loadCatalog()
    }
    #expect(try Data(contentsOf: abandoned.appending(path: "state_42.sqlite")) == original)

    let source = CodexFixtureSource(
        libraryPath: root.path, executablePath: executable.path, sqlitePath: sqlite.path, scratch: scratch
    )
    let catalog = try await source.loadCatalog()
    let copy = try #require(catalog.sessionsByID["fixture"]?.directory)
    #expect(copy != root.path)
    #expect(catalog.sessionsByID["fixture"]?.title == "隔离会话标题")
    #expect(try Data(contentsOf: database) == original)
    #expect(try Data(contentsOf: rollout) == Data("original".utf8))
    #expect(!FileManager.default.fileExists(atPath: root.appending(path: "outside-marker").path))
    #expect(!FileManager.default.fileExists(atPath: copy))
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root.path).isEmpty)
}

@Test func discardsAnIsolatedCopyWhenTheSourceWALGrows() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let database = root.appending(path: "state_5.sqlite")
    let wal = root.appending(path: "state_5.sqlite-wal")
    let destination = root.appending(path: "copy", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    try Data("state".utf8).write(to: database)
    try Data("before".utf8).write(to: wal)
    let snapshot = try CodexFixtureSnapshot(library: root, sqliteHome: root)

    let handle = try FileHandle(forWritingTo: wal)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(" after".utf8))

    #expect(throws: CodexFixtureError.sourceChanged) {
        try snapshot.copy(to: destination)
    }
}

@Test func detectsASourceArchiveMoveAfterMakingTheCopy() throws {
    let root = try makeTemporaryDirectory()
    defer { try? FileManager.default.removeItem(at: root) }
    let manager = FileManager.default
    let sessions = root.appending(path: "sessions", directoryHint: .isDirectory)
    let archives = root.appending(path: "archived_sessions", directoryHint: .isDirectory)
    let destination = root.appending(path: "copy", directoryHint: .isDirectory)
    for directory in [sessions, archives, destination] {
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
    }
    try Data("state".utf8).write(to: root.appending(path: "state_5.sqlite"))
    let rollout = sessions.appending(path: "rollout.jsonl")
    try Data("fixture".utf8).write(to: rollout)
    let snapshot = try CodexFixtureSnapshot(library: root, sqliteHome: root)
    try snapshot.copy(to: destination)

    try manager.moveItem(at: rollout, to: archives.appending(path: rollout.lastPathComponent))

    #expect(throws: CodexFixtureError.sourceChanged) {
        try snapshot.validateSource()
    }
}
#endif

private func makeTemporaryDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appending(path: "session-manager-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    return directory
}
