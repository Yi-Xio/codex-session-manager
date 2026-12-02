import Foundation
import Testing
@testable import CodexSessionManager
import SessionCore

@Test func startupCleanupSkipsActiveBatchesAndUnrelatedFiles() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let scratch = CodexScratch(temporaryDirectory: directory)
    let lease = try #require(try scratch.acquire())
    let unrelatedAlias = "batch-\(UUID().uuidString)"
    do {
        defer { lease.release() }
        let batch = try lease.makeBatch()
        try Data("temporary".utf8).write(to: batch.appending(path: "rollout.jsonl"))
        let outside = directory.appending(path: "outside")
        try Data("unrelated".utf8).write(to: outside)
        let alias = scratch.root.appending(path: unrelatedAlias)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: batch.appending(path: "nested-link"), withDestinationURL: outside)
        try Data().write(to: scratch.root.appending(path: "unrelated"))

        try scratch.cleanOnLaunch()
        #expect(FileManager.default.fileExists(atPath: batch.path))
    }
    try scratch.cleanOnLaunch()
    let remaining = try FileManager.default.contentsOfDirectory(atPath: scratch.root.path)
    #expect(Set(remaining) == ["unrelated", unrelatedAlias])
    #expect(try String(contentsOf: directory.appending(path: "outside"), encoding: .utf8) == "unrelated")
}

@Test func aHeldLeaseRejectsOperationsAfterItsScratchDirectoryIsReplaced() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let scratch = CodexScratch(temporaryDirectory: directory)
    let lease = try #require(try scratch.acquire())
    defer { lease.release() }
    let batch = try lease.makeBatch()
    let original = Data("owned batch".utf8)
    try original.write(to: batch.appending(path: "marker"))

    let displaced = directory.appending(path: "displaced", directoryHint: .isDirectory)
    try FileManager.default.moveItem(at: scratch.root, to: displaced)
    try FileManager.default.createDirectory(
        at: batch, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
    )
    let replacement = batch.appending(path: "marker")
    let untouched = Data("different directory".utf8)
    try untouched.write(to: replacement)

    #expect(throws: CocoaError(.fileWriteNoPermission)) { try lease.makeBatch() }
    #expect(throws: CocoaError(.fileWriteNoPermission)) { try lease.removeBatch(named: batch.lastPathComponent) }
    #expect(throws: CocoaError(.fileWriteNoPermission)) { try lease.removeAbandonedBatches() }
    #expect(FileManager.default.contents(atPath: replacement.path) == untouched)
    #expect(try Data(contentsOf: displaced.appending(path: batch.lastPathComponent).appending(path: "marker")) == original)
}

@Test func copiesOnlyRegularIndexedLogFilesAndDetectsReplacement() throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = directory.appending(path: "library", directoryHint: .isDirectory)
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let batch = directory.appending(path: "batch", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: false)
    let file = sessions.appending(path: "rollout.jsonl")
    let original = Data("original".utf8)
    try original.write(to: file)
    let rollout = IndexedForkRollout(id: "thread", path: file.path, isArchived: false, updatedAt: 1)
    let snapshot = try rollout.snapshot(in: library)
    let copied = try snapshot.copy(from: library, to: batch)
    #expect(try Data(contentsOf: URL(fileURLWithPath: copied)) == original)
    #expect(try Data(contentsOf: file) == original)
    let libraryAlias = directory.appending(path: "library-alias")
    try FileManager.default.createSymbolicLink(at: libraryAlias, withDestinationURL: library)
    let aliased = IndexedForkRollout(
        id: rollout.id, path: libraryAlias.appending(path: "sessions/rollout.jsonl").path,
        isArchived: false, updatedAt: 1
    )
    #expect(try aliased.snapshot(in: library).components == snapshot.components)

    try FileManager.default.removeItem(at: file)
    let external = directory.appending(path: "external.jsonl")
    try original.write(to: external)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external)
    #expect(throws: (any Error).self) { try rollout.snapshot(in: library) }
    try FileManager.default.removeItem(at: file)
    try Data("replaced".utf8).write(to: file)
    #expect(try rollout.snapshot(in: library) != snapshot)
}

@Test(arguments: [false, true])
func cleansForkCopiesWhenTheWorkerFailsOrTheRefreshIsCancelled(cancel: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = directory.appending(path: "library", directoryHint: .isDirectory)
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let file = sessions.appending(path: "rollout.jsonl")
    try Data("synthetic".utf8).write(to: file)
    let rollout = IndexedForkRollout(id: "thread", path: file.path, isArchived: false, updatedAt: 1)
    let executable = directory.appending(path: "codex")
    let script = #"""
    #!/bin/sh
    set -eu
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"fixture/0.171.0"}}\n' "$CODEX_HOME"
    read -r initialized
    read -r metadata
    """# + "\n" + (cancel ? #"touch "$CODEX_HOME/waiting"; exec /bin/sleep 20"# : "exit 4") + "\n"
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

    let scratch = CodexScratch(temporaryDirectory: directory)
    let loader = CodexForkMetadataLoader(scratch: scratch)
    let job = Task {
        try await loader.resolve([rollout], in: library, searchPath: directory.path + ":/usr/bin:/bin")
    }
    defer { job.cancel() }
    if cancel {
        let limit = ContinuousClock.now.advanced(by: .seconds(5))
        var workerWaiting = false
        while ContinuousClock.now < limit {
            let batches = (try? FileManager.default.contentsOfDirectory(atPath: scratch.root.path)) ?? []
            if batches.contains(where: {
                FileManager.default.fileExists(atPath: scratch.root.appending(path: $0 + "/waiting").path)
            }) {
                workerWaiting = true
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        #expect(workerWaiting)
        job.cancel()
        await #expect(throws: CancellationError.self) { try await job.value }
    } else {
        #expect(try await job.value.origins.isEmpty)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root.path).isEmpty)
    #expect(try String(contentsOf: file, encoding: .utf8) == "synthetic")
}

@Test func readsOnlyTheIndexedSessionHeaderAndRecognizesSpawnedContext() async throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
    let file = sessions.appending(path: "rollout.jsonl")
    let id = UUID().uuidString
    let parent = UUID().uuidString
    let inherited = UUID().uuidString
    let header = """
        {"type":"session_meta","payload":{"id":"\(id)","forked_from_id":"\(parent)","parent_thread_id":"\(parent)","source":{"subagent":{"thread_spawn":{}}},"history_mode":"paginated"}}
        {"type":"session_meta","payload":{"id":"\(inherited)","forked_from_id":"\(UUID().uuidString)"}}
        """
    try Data((header + "\n").utf8).write(to: file)
    let rollout = IndexedForkRollout(id: id, path: file.path, isArchived: false, updatedAt: 1)
    let snapshot = try rollout.snapshot(in: library)
    let origin = try snapshot.readForkHeader(in: library)
    #expect(origin?.id == parent)
    #expect(origin?.isSubAgent == true)
    #expect(origin?.parentID == parent)
    let wrongID = IndexedForkRollout(id: inherited, path: file.path, isArchived: false, updatedAt: 1)
    #expect(try wrongID.snapshot(in: library).readForkHeader(in: library) == nil)

    let scratch = CodexScratch(temporaryDirectory: library)
    let loader = CodexForkMetadataLoader(scratch: scratch)
    let resolved = try await loader.resolve([rollout], in: library, searchPath: "/usr/bin:/bin")
    #expect(resolved.origins[id]?.id == parent)
    let originalCache = try await loader.cachedOrigins(for: [rollout], in: library)
    #expect(originalCache[id]?.id == parent)
    #expect(!FileManager.default.fileExists(atPath: scratch.root.path))

    let replacement = UUID().uuidString
    let replacedHeader = header.replacingOccurrences(of: parent, with: replacement)
    try Data((replacedHeader + "\n").utf8).write(to: file, options: .atomic)
    let staleCache = try await loader.cachedOrigins(for: [rollout], in: library)
    #expect(staleCache[id] == nil)
    let refreshed = try await loader.resolve([rollout], in: library, searchPath: "/usr/bin:/bin")
    #expect(refreshed.origins[id]?.id == replacement)

    let unknown = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"history_mode\":\"future\"}}\n"
    try Data(unknown.utf8).write(to: file)
    #expect(try rollout.snapshot(in: library).readForkHeader(in: library) == nil)

    try Data((String(repeating: " ", count: 256 * 1_024) + header + "\n").utf8).write(to: file)
    #expect(try snapshot.readForkHeader(in: library) == nil)
    #expect(try rollout.snapshot(in: library).readForkHeader(in: library) == nil)

    let compressed = file.appendingPathExtension("zst")
    try FileManager.default.moveItem(at: file, to: compressed)
    #expect(try rollout.snapshot(in: library).readForkHeader(in: library) == nil)
}

@Test(arguments: [false, true])
func appliesFallbackCopyBudgetWithoutLosingReadableRelations(hasEnoughSpace: Bool) async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = directory.appending(path: "library", directoryHint: .isDirectory)
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    let regular = sessions.appending(path: "regular.jsonl")
    let parent = UUID().uuidString
    let header = #"{"type":"session_meta","payload":{"id":"regular","history_mode":"paginated","forked_from_id":"\#(parent)"}}"#
    try Data((header + "\n").utf8).write(to: regular)
    let small = sessions.appending(path: "small.jsonl.zst")
    try Data("synthetic fallback".utf8).write(to: small)
    var rollouts = [
        IndexedForkRollout(id: "regular", path: regular.path, isArchived: false, updatedAt: 1),
        IndexedForkRollout(id: "small", path: small.path, isArchived: false, updatedAt: 1)
    ]
    if hasEnoughSpace {
        let large = sessions.appending(path: "large.jsonl.zst")
        try Data().write(to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 80 * 1_024 * 1_024)
        try handle.close()
        rollouts.append(IndexedForkRollout(id: "large", path: large.path, isArchived: false, updatedAt: 1))
    }

    let executable = directory.appending(path: "codex")
    let script = #"""
    #!/bin/sh
    set -eu
    test ! -e "$CODEX_HOME/sessions/large.jsonl.zst"
    test -f "$CODEX_HOME/sessions/small.jsonl.zst"
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"fixture/0.171.0"}}\n' "$CODEX_HOME"
    read -r initialized
    read -r metadata
    printf '{"id":2,"result":{"thread":{"id":"small","forkedFromId":"fallback-parent","path":"%s/sessions/small.jsonl"}}}\n' "$CODEX_HOME"
    read -r shutdown || true
    """# + "\n"
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    let scratch = CodexScratch(temporaryDirectory: directory) { _ in
        hasEnoughSpace ? 512 * 1_024 * 1_024 : 1_024
    }
    let loader = CodexForkMetadataLoader(scratch: scratch)
    let result = try await loader.resolve(rollouts, in: library, searchPath: directory.path + ":/usr/bin:/bin")

    #expect(result.limitedByResources)
    #expect(result.origins["regular"]?.id == parent)
    #expect(result.origins["small"]?.id == (hasEnoughSpace ? "fallback-parent" : nil))
    #expect(result.origins["large"] == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root.path).isEmpty)
    #expect(try String(contentsOf: small, encoding: .utf8) == "synthetic fallback")
}

@Test func viewportChangesReschedulePendingWorkspacesAtTheNextBatch() throws {
    let library = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: library) }
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: false)
    let file = sessions.appending(path: "rollout.jsonl")
    try Data("fixture".utf8).write(to: file)
    let snapshots = try ["first", "elsewhere", "next", "first"].enumerated().map { index, workspace in
        try IndexedForkRollout(
            id: String(index), path: file.path, isArchived: false, updatedAt: 1, workspace: workspace
        ).snapshot(in: library)
    }
    var queue = ForkReadQueue(snapshots)
    #expect(queue.next(prioritizing: ["first", "next"], limit: 1).map(\.rollout.id) == ["0"])
    #expect(queue.next(prioritizing: ["elsewhere"], limit: 16).map(\.rollout.id) == ["1"])
    #expect(queue.next(prioritizing: ["next", "first"], limit: 16).map(\.rollout.id) == ["2", "3"])
    #expect(queue.isEmpty)
}

@Test func startsAnExecutableInsideCodexHomeWithoutGivingItAccessToOriginalRollouts() async throws {
    let directory = try temporaryDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let library = directory.appending(path: "library", directoryHint: .isDirectory)
    let sessions = library.appending(path: "sessions", directoryHint: .isDirectory)
    let packages = library.appending(path: "packages", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: packages, withIntermediateDirectories: false)
    let file = sessions.appending(path: "rollout.jsonl.zst")
    let sibling = packages.appending(path: "private-marker")
    try Data("original sample".utf8).write(to: file)
    try Data("private fixture".utf8).write(to: sibling)
    let distantFile = sessions.appending(path: "distant.jsonl")
    let distantID = UUID().uuidString
    let distantParent = UUID().uuidString
    let header = """
        {"type":"session_meta","payload":{"id":"\(distantID)","forked_from_id":"\(distantParent)","history_mode":"paginated"}}
        """
    try Data((header + "\n").utf8).write(to: distantFile)

    let executable = packages.appending(path: "codex")
    let script = #"""
    #!/bin/sh
    set -eu
    source=${0%/packages/codex}
    if /bin/cat "$source/sessions/rollout.jsonl.zst" > /dev/null 2>&1; then exit 1; fi
    if /bin/cat "$source/packages/private-marker" > /dev/null 2>&1; then exit 1; fi
    if (printf 'modified' > "$source/sessions/rollout.jsonl.zst") 2>/dev/null; then exit 1; fi
    read -r initialize
    printf '{"id":1,"result":{"codexHome":"%s","userAgent":"fixture/0.171.0"}}\n' "$CODEX_HOME"
    read -r initialized
    read -r metadata
    printf '{"id":2,"result":{"thread":{"id":"thread","forkedFromId":"parent","path":"%s/sessions/rollout.jsonl"}}}\n' "$CODEX_HOME"
    read -r shutdown || true
    """# + "\n"
    try Data(script.utf8).write(to: executable)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
    try FileManager.default.createSymbolicLink(at: directory.appending(path: "codex"), withDestinationURL: executable)

    let scratch = CodexScratch(temporaryDirectory: directory)
    let loader = CodexForkMetadataLoader(scratch: scratch)
    let rollout = IndexedForkRollout(id: "thread", path: file.path, isArchived: false, updatedAt: 1, workspace: "/near")
    let distant = IndexedForkRollout(
        id: distantID, path: distantFile.path, isArchived: false, updatedAt: 1, workspace: "/far"
    )
    let (partialResults, sendPartial) = AsyncStream<[Session.ID: ForkOrigin]>.makeStream()
    let origins = try await loader.resolve(
        [distant, rollout], in: library, searchPath: directory.path + ":/usr/bin:/bin", initialWorkspaces: ["/near"]
    ) { partial in
        sendPartial.yield(partial)
    }
    sendPartial.finish()
    #expect(origins.origins["thread"]?.id == "parent")
    #expect(origins.origins[distantID]?.id == distantParent)
    var progress = partialResults.makeAsyncIterator()
    let firstBatch = await progress.next()
    #expect(firstBatch?["thread"]?.id == "parent")
    #expect(firstBatch?[distantID] == nil)
    #expect(try String(contentsOf: file, encoding: .utf8) == "original sample")
    #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.root.path).isEmpty)
}

private func temporaryDirectory() throws -> URL {
    let url = canonicalDirectoryURL(FileManager.default.temporaryDirectory)
        .appending(path: "fork-metadata-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                            attributes: [.posixPermissions: 0o700])
    return url
}
