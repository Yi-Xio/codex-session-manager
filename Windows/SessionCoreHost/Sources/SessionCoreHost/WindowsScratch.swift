import Foundation
import WinSDK

final class WindowsFileLease {
    private var handle: HANDLE?

    init(at path: String, disposition: DWORD = DWORD(OPEN_ALWAYS)) throws {
        let name = Array(("\\\\?\\" + path).utf16) + [0]
        let opened = name.withUnsafeBufferPointer {
            CreateFileW($0.baseAddress, DWORD(FILE_READ_ATTRIBUTES), 0, nil, disposition,
                        DWORD(FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT), nil)
        }
        guard let opened, Int(bitPattern: opened) != -1 else {
            if GetLastError() == DWORD(ERROR_SHARING_VIOLATION) { throw WindowsOperationError.busy }
            throw WindowsOperationError.storageUnconfirmed
        }
        guard let file = WindowsStorageFile(opened), !file.isDirectory, file.linkCount == 1,
              WindowsSessionOperations.samePath(file.path, path) else {
            CloseHandle(opened)
            throw WindowsOperationError.storageUnconfirmed
        }
        handle = opened
    }

    deinit { close() }

    func close() {
        if let handle { CloseHandle(handle) }
        handle = nil
    }
}

final class WindowsScratch {
    let directory: URL
    private let lease: WindowsFileLease

    init(in root: URL, prefix: String) throws {
        guard let base = try WindowsStorageFile.at(WindowsPath.string(root)), base.isDirectory else {
            throw WindowsOperationError.storageUnconfirmed
        }
        directory = root.appendingPathComponent(prefix + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            lease = try WindowsFileLease(at: WindowsPath.string(directory) + "\\lease", disposition: DWORD(CREATE_NEW))
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        lease.close()
        Self.remove(directory)
    }

    static func recover(in root: URL) {
        guard let base = try? WindowsStorageFile.at(WindowsPath.string(root)), base.isDirectory,
              let names = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return }
        for name in names {
            let parts = name.split(separator: "-", maxSplits: 1)
            guard parts.count == 2, ["fork", "operation"].contains(String(parts[0])),
                  UUID(uuidString: String(parts[1])) != nil else { continue }
            let directory = root.appendingPathComponent(name, isDirectory: true)
            let path = WindowsPath.string(directory)
            guard let file = try? WindowsStorageFile.at(path), file.isDirectory,
                  (try? WindowsFileLease(at: path + "\\lease", disposition: DWORD(OPEN_EXISTING))) != nil else { continue }
            remove(directory)
        }
    }

    private static func remove(_ directory: URL) {
        guard let root = try? WindowsStorageFile.at(WindowsPath.string(directory)), root.isDirectory else { return }
        removeContents(root.path)
        let name = Array(("\\\\?\\" + root.path).utf16) + [0]
        _ = name.withUnsafeBufferPointer { RemoveDirectoryW($0.baseAddress) }
    }

    private static func removeContents(_ path: String) {
        guard let contents = try? FileManager.default.contentsOfDirectory(atPath: path) else { return }
        for leaf in contents {
            let child = path + "\\" + leaf
            let name = Array(("\\\\?\\" + child).utf16) + [0]
            let attributes = name.withUnsafeBufferPointer { GetFileAttributesW($0.baseAddress) }
            guard attributes != DWORD(INVALID_FILE_ATTRIBUTES) else { continue }
            if attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0 {
                if attributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0 { removeContents(child) }
                _ = name.withUnsafeBufferPointer { RemoveDirectoryW($0.baseAddress) }
            } else {
                _ = name.withUnsafeBufferPointer { DeleteFileW($0.baseAddress) }
            }
        }
    }
}
