import Foundation
import OSLog
import SessionCore

actor CodexForkMetadataLoader {
    private static let logger = Logger(subsystem: "local.CodexSessionManager", category: "fork-metadata")
    private static let maximumCopyBytes: Int64 = 64 * 1_024 * 1_024
    private let scratch: CodexScratch
    private var cache: [Session.ID: Entry] = [:]
    private var generation = 0
    private var preferredWorkspaces: [String] = []
    private var priorityChangedAt: ContinuousClock.Instant?

    private struct Entry {
        let snapshot: IndexedForkRollout.Snapshot
        let origin: ForkOrigin
    }

    init(scratch: CodexScratch = CodexScratch()) {
        self.scratch = scratch
    }

    func cleanAbandonedCopies() {
        do {
            try scratch.cleanOnLaunch()
        } catch {
            Self.logger.error("Unable to remove abandoned fork metadata copies")
        }
    }

    func prioritize(in workspaces: [String]) {
        guard workspaces != preferredWorkspaces else { return }
        preferredWorkspaces = workspaces
        priorityChangedAt = .now
    }

    func cachedOrigins(for rollouts: [IndexedForkRollout], in library: URL) throws -> [Session.ID: ForkOrigin] {
        var origins: [Session.ID: ForkOrigin] = [:]
        for rollout in rollouts {
            try Task.checkCancellation()
            if let entry = cache[rollout.id], entry.snapshot.rollout == rollout,
               (try? rollout.snapshot(in: library)) == entry.snapshot {
                origins[rollout.id] = entry.origin
            }
        }
        return origins
    }

    func resolve(
        _ rollouts: [IndexedForkRollout], in library: URL, searchPath: String, initialWorkspaces: [String] = [],
        onVerifiedForks: @Sendable ([Session.ID: ForkOrigin]) async -> Void = { _ in }
    ) async throws -> (origins: [Session.ID: ForkOrigin], limitedByResources: Bool) {
        try Task.checkCancellation()
        generation += 1
        let request = generation
        var resolved: [Session.ID: Entry] = [:]
        var needed: [IndexedForkRollout.Snapshot] = []
        for rollout in rollouts {
            try Task.checkCancellation()
            guard let snapshot = try? rollout.snapshot(in: library) else { continue }
            if let entry = cache[rollout.id], entry.snapshot == snapshot {
                resolved[rollout.id] = entry
            } else {
                needed.append(snapshot)
            }
        }
        var headerQueue = ForkReadQueue(needed)
        var needsIsolatedRead: [String?: [IndexedForkRollout.Snapshot]] = [:]
        var limitedByResources = false

        while !headerQueue.isEmpty {
            let workspaces = try await priorityAfterScrolling(for: headerQueue, initialWorkspaces: initialWorkspaces)
            if !needsIsolatedRead.isEmpty, !headerQueue.intersects(workspaces) {
                let nearby = workspaces.flatMap { needsIsolatedRead.removeValue(forKey: $0) ?? [] }
                if !nearby.isEmpty {
                    // Finish the visible workspaces before reading headers farther down the list.
                    let result = try await readPendingCopies(
                        nearby, existing: resolved, library: library, searchPath: searchPath,
                        initialWorkspaces: initialWorkspaces, onVerifiedForks: onVerifiedForks
                    )
                    resolved = result.entries
                    limitedByResources = limitedByResources || result.limitedByResources
                    continue
                }
            }
            let batch = headerQueue.next(prioritizing: workspaces, limit: 16)
            var hasNewRelations = false
            for snapshot in batch {
                try Task.checkCancellation()
                let rollout = snapshot.rollout
                if let origin = try? snapshot.readForkHeader(in: library),
                   (try? rollout.snapshot(in: library)) == snapshot {
                    resolved[rollout.id] = Entry(snapshot: snapshot, origin: origin)
                    hasNewRelations = hasNewRelations || origin.isRelevant
                } else if let current = try? rollout.snapshot(in: library) {
                    if current.size > Self.maximumCopyBytes {
                        limitedByResources = true
                    } else {
                        needsIsolatedRead[rollout.workspace, default: []].append(current)
                    }
                }
            }
            if hasNewRelations { await onVerifiedForks(resolved.mapValues(\.origin)) }
        }
        let result = try await readPendingCopies(
            needsIsolatedRead.values.flatMap { $0 }, existing: resolved, library: library,
            searchPath: searchPath, initialWorkspaces: initialWorkspaces, onVerifiedForks: onVerifiedForks
        )
        limitedByResources = limitedByResources || result.limitedByResources
        var current: [Session.ID: Entry] = [:]
        for (id, entry) in result.entries {
            try Task.checkCancellation()
            if (try? entry.snapshot.rollout.snapshot(in: library)) == entry.snapshot {
                current[id] = entry
            }
        }
        try Task.checkCancellation()
        guard request == generation else { throw CancellationError() }
        cache = current
        return (current.mapValues(\.origin), limitedByResources)
    }

    private func readPendingCopies(
        _ snapshots: [IndexedForkRollout.Snapshot], existing: [Session.ID: Entry],
        library: URL, searchPath: String, initialWorkspaces: [String],
        onVerifiedForks: @Sendable ([Session.ID: ForkOrigin]) async -> Void
    ) async throws -> (entries: [Session.ID: Entry], limitedByResources: Bool) {
        guard !snapshots.isEmpty,
              let executable = Self.findCodex(searchPath: searchPath, library: library) else { return (existing, false) }
        do {
            return try await readBatches(
                snapshots, existing: existing, library: library, executable: executable,
                searchPath: searchPath, initialWorkspaces: initialWorkspaces, onVerifiedForks: onVerifiedForks
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.error("Fork metadata could not be read from isolated copies")
            return (existing, Self.isOutOfSpace(error))
        }
    }

    private func readBatches(
        _ snapshots: [IndexedForkRollout.Snapshot], existing: [Session.ID: Entry],
        library: URL, executable: URL, searchPath: String, initialWorkspaces: [String],
        onVerifiedForks: @Sendable ([Session.ID: ForkOrigin]) async -> Void
    ) async throws -> (entries: [Session.ID: Entry], limitedByResources: Bool) {
        let lease = try await scratch.acquireForWork()
        defer { lease.release() }
        try lease.removeAbandonedBatches()
        var queue = ForkReadQueue(snapshots)
        var entries = existing
        var limitedByResources = false
        while !queue.isEmpty {
            let workspaces = try await priorityAfterScrolling(for: queue, initialWorkspaces: initialWorkspaces)
            let byteLimit = min(Self.maximumCopyBytes, scratch.availableCopyBytes())
            guard byteLimit > 0 else {
                limitedByResources = true
                break
            }
            let skipped = queue.removeExceeding(byteLimit)
            limitedByResources = limitedByResources || skipped
            let batch = queue.next(prioritizing: workspaces, limit: 24, byteLimit: byteLimit)
            guard !batch.isEmpty else { break }
            do {
                let result = try await readBatch(
                    batch, lease: lease, library: library,
                    executable: executable, searchPath: searchPath
                )
                let batchEntries = result.entries.filter {
                    (try? $0.value.snapshot.rollout.snapshot(in: library)) == $0.value.snapshot
                }
                try Task.checkCancellation()
                entries.merge(batchEntries) { _, latest in latest }
                if batchEntries.values.contains(where: { $0.origin.isRelevant }) {
                    await onVerifiedForks(entries.mapValues(\.origin))
                }
                if result.limitedByResources {
                    limitedByResources = true
                    break
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                limitedByResources = limitedByResources || Self.isOutOfSpace(error)
                Self.logger.error("Stopped reading the remaining fork metadata batches")
                break
            }
        }
        return (entries, limitedByResources)
    }

    private func priorityAfterScrolling(for queue: ForkReadQueue, initialWorkspaces: [String]) async throws -> [String] {
        await Task.yield()
        while true {
            try Task.checkCancellation()
            let nearby = preferredWorkspaces.isEmpty ? initialWorkspaces : preferredWorkspaces
            guard let idleAt = priorityChangedAt?.advanced(by: .milliseconds(150)),
                  idleAt > .now, !queue.intersects(nearby) else { return nearby }
            try await Task.sleep(until: idleAt, clock: .continuous)
        }
    }

    private func readBatch(
        _ snapshots: [IndexedForkRollout.Snapshot], lease: CodexScratch.Lease,
        library: URL, executable: URL, searchPath: String
    ) async throws -> (entries: [Session.ID: Entry], limitedByResources: Bool) {
        let batch = try lease.makeBatch()
        var needsCleanup = true
        defer {
            if needsCleanup {
                do {
                    try lease.removeBatch(named: batch.lastPathComponent)
                } catch {
                    Self.logger.error("Fork metadata copy remains eligible for startup cleanup")
                }
            }
        }
        var expectedPaths: [Session.ID: String] = [:]
        var limitedByResources = false
        for snapshot in snapshots {
            try Task.checkCancellation()
            do {
                expectedPaths[snapshot.rollout.id] = try snapshot.copy(from: library, to: batch)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Self.isOutOfSpace(error) {
                    limitedByResources = true
                    break
                }
            }
        }
        let origins = limitedByResources || expectedPaths.isEmpty ? [:] : try await Self.readCopies(
            expectedPaths, batch: batch, library: library, executable: executable, searchPath: searchPath
        )
        try lease.removeBatch(named: batch.lastPathComponent)
        needsCleanup = false
        try Task.checkCancellation()
        var entries: [Session.ID: Entry] = [:]
        for snapshot in snapshots {
            if let origin = origins[snapshot.rollout.id] {
                entries[snapshot.rollout.id] = Entry(snapshot: snapshot, origin: origin)
            }
        }
        return (entries, limitedByResources)
    }

    private static func isOutOfSpace(_ error: any Error) -> Bool {
        if let error = error as? POSIXError {
            return error.code == .ENOSPC || error.code == .EDQUOT
        }
        return (error as? CocoaError)?.code == .fileWriteOutOfSpace
    }

    private static func readCopies(
        _ expectedPaths: [Session.ID: String], batch: URL, library: URL, executable: URL, searchPath: String
    ) async throws -> [Session.ID: ForkOrigin] {
        let connection = AppServerConnection(requestTimeout: .seconds(10))
        do {
            try Task.checkCancellation()
            try await connection.openIsolatedCodex(
                executable: executable, home: batch, searchPath: searchPath, excludingLibrary: library
            )
            let reader = CodexCatalogReader()
            try await reader.initialize(connection, expectedHome: batch)
            let origins = try await reader.readForkOrigins(
                connection, ids: expectedPaths.keys.sorted(), expectedPaths: expectedPaths
            )
            await connection.closeAndWait()
            return origins
        } catch {
            await connection.closeAndWait()
            throw error
        }
    }

    private static func findCodex(searchPath: String, library: URL) -> URL? {
        let localBin = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin").path
        let directories = searchPath.split(separator: ":").map(String.init) + [
            localBin, "/opt/homebrew/bin", "/usr/local/bin"
        ]
        let rolloutRoots = ["sessions", "archived_sessions"].map { library.path + "/" + $0 + "/" }
        return directories.lazy.filter { $0.hasPrefix("/") }.compactMap { directory -> URL? in
            let candidate = URL(fileURLWithPath: directory, isDirectory: true).appending(path: "codex")
            guard let path = canonicalFileSystemPath(candidate),
                  !rolloutRoots.contains(where: { path.hasPrefix($0) }),
                  FileManager.default.isExecutableFile(atPath: path) else { return nil }
            let executable = URL(fileURLWithPath: path, isDirectory: false)
            guard (try? executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return nil
            }
            return executable
        }.first
    }
}

struct ForkReadQueue {
    private var pending: ArraySlice<IndexedForkRollout.Snapshot>
    private var orderedWorkspaces: [String]?

    init(_ snapshots: [IndexedForkRollout.Snapshot]) {
        pending = snapshots[...]
    }

    var isEmpty: Bool { pending.isEmpty }

    mutating func removeExceeding(_ byteLimit: Int64) -> Bool {
        guard pending.contains(where: { $0.size > byteLimit }) else { return false }
        pending = pending.filter { $0.size <= byteLimit }[...]
        return true
    }

    func intersects(_ workspaces: [String]) -> Bool {
        let wanted = Set(workspaces)
        return pending.contains { $0.rollout.workspace.map(wanted.contains) == true }
    }

    mutating func next(
        prioritizing workspaces: [String], limit: Int, byteLimit: Int64? = nil
    ) -> [IndexedForkRollout.Snapshot] {
        let ranks = Dictionary(workspaces.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        if orderedWorkspaces != workspaces {
            pending = pending.sorted { first, second in
                let firstRank = first.rollout.workspace.flatMap { ranks[$0] } ?? Int.max
                let secondRank = second.rollout.workspace.flatMap { ranks[$0] } ?? Int.max
                if firstRank != secondRank { return firstRank < secondRank }
                return first.size < second.size
            }[...]
            orderedWorkspaces = workspaces
        }
        let firstIsNear = pending.first?.rollout.workspace.flatMap { ranks[$0] } != nil
        var count = 0
        var bytes: Int64 = 0
        for candidate in pending.prefix(limit) {
            if firstIsNear, candidate.rollout.workspace.flatMap({ ranks[$0] }) == nil { break }
            if let byteLimit, candidate.size > byteLimit - bytes { break }
            if byteLimit != nil { bytes += candidate.size }
            count += 1
        }
        let batch = Array(pending.prefix(count))
        pending = pending.dropFirst(count)
        return batch
    }
}
