import Darwin
import Foundation

struct CodexRunningIndex: Equatable, Sendable {
    struct FileIdentity: Hashable, Sendable {
        let url: URL
        let device: UInt32
        let inode: UInt64

        func stillAtPath() -> Bool {
            var metadata = stat()
            return lstat(url.path, &metadata) == 0 && metadata.st_mode & S_IFMT == S_IFREG
                && metadata.st_uid == geteuid() && UInt32(bitPattern: metadata.st_dev) == device
                && metadata.st_ino == inode
        }
    }

    private struct ProcessIdentity: Equatable, Sendable {
        let id: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    private let process: ProcessIdentity
    let executable: URL
    let database: FileIdentity

    var directory: URL { database.url.deletingLastPathComponent() }

    static func inspect(processID: Int32) -> CodexRunningIndex? {
        guard let process = identity(of: processID), let executable = executable(of: processID),
              let descriptors = descriptors(of: processID) else {
            return nil
        }
        let candidates = Set(descriptors.compactMap { indexFile($0, in: processID) })
        guard candidates.count == 1, let database = candidates.first, database.stillAtPath(),
              identity(of: processID) == process else {
            return nil
        }
        return CodexRunningIndex(process: process, executable: executable, database: database)
    }

    private static func identity(of pid: Int32) -> ProcessIdentity? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_pid == UInt32(pid), info.pbi_uid == geteuid(), info.pbi_start_tvsec > 0 else { return nil }
        return ProcessIdentity(id: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
    }

    private static func executable(of pid: Int32) -> URL? {
        // The SDK's PROC_PIDPATHINFO_MAXSIZE is a C-only macro.
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
        guard count > 0, let path = String(bytes: buffer.prefix(while: { $0 != 0 }), encoding: .utf8),
              path.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: path)
        guard url.lastPathComponent == "codex", canonicalFileSystemPath(url) == path,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return url
    }

    private static func descriptors(of pid: Int32) -> [proc_fdinfo]? {
        let estimate = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0))
        let stride = MemoryLayout<proc_fdinfo>.stride
        guard estimate > 0, estimate < 1_048_576, estimate % stride == 0 else { return nil }
        // The descriptor table can grow between the size query and the read.
        var entries = [proc_fdinfo](repeating: proc_fdinfo(), count: estimate / stride + 64)
        let count = Int(entries.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        })
        guard count > 0, count % stride == 0, count < entries.count * stride else { return nil }
        return Array(entries.prefix(count / stride))
    }

    private static func indexFile(_ entry: proc_fdinfo, in pid: Int32) -> FileIdentity? {
        guard entry.proc_fdtype == PROX_FDTYPE_VNODE else { return nil }
        var info = vnode_fdinfowithpath()
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { return nil }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) { bytes -> String? in
            guard let end = bytes.firstIndex(of: 0) else { return nil }
            return String(bytes: bytes.prefix(upTo: end), encoding: .utf8)
        }
        // This name is the main state index used by the two verified Codex versions.
        guard let path, path.hasPrefix("/"), path.hasSuffix("/state_5.sqlite"),
              let canonical = canonicalFileSystemPath(URL(fileURLWithPath: path)) else { return nil }
        let url = URL(fileURLWithPath: canonical)
        guard url.lastPathComponent == "state_5.sqlite" else { return nil }
        let metadata = info.pvip.vip_vi.vi_stat
        return FileIdentity(url: url, device: metadata.vst_dev, inode: metadata.vst_ino)
    }
}
