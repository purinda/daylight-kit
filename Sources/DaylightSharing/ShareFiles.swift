import Darwin
import Foundation
import os

/// No errors crossing to the application contain a local path.
enum ShareFileError: Error {
    case unavailable
}

private func metadata(_ handle: FileHandle) throws -> stat {
    var value = stat()
    guard fstat(handle.fileDescriptor, &value) == 0 else { throw ShareFileError.unavailable }
    return value
}

/// Only the reader worker coordinates access, once per selection. The
/// system explicitly permits cancel() from any thread. It interrupts a
/// document provider wait without making the session wait for the cloud.
final class ShareOpenRequest: @unchecked Sendable {
    private let coordinator = NSFileCoordinator()
    private let cancelled = OSAllocatedUnfairLock(initialState: false)

    func open(_ url: URL) throws -> ShareSource {
        guard !cancelled.withLock({ $0 }) else { throw CancellationError() }
        return try ShareSource(url, coordinator: coordinator)
    }

    func cancel() {
        cancelled.withLock { $0 = true }
        coordinator.cancel()
    }
}

/// The open descriptor and the picker grant have the same lifetime. A
/// replacement at the URL cannot redirect subsequent reads to another file.
final class ShareSource: Sendable {
    private let handle: FileHandle
    private let scope: URL?
    private let original: stat
    let size: UInt64

    init(_ url: URL, coordinator: NSFileCoordinator = NSFileCoordinator()) throws {
        guard url.isFileURL, ShareWire.valid(name: url.lastPathComponent) else { throw ShareFileError.unavailable }
        let access = url.startAccessingSecurityScopedResource()
        do {
            // Let a document provider materialise the selected item before
            // opening it. Never hold the coordinator across a network wait.
            var error: NSError?
            var opened: FileHandle?
            coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { item in
                let fd = open(item.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                if fd >= 0 { opened = FileHandle(fileDescriptor: fd, closeOnDealloc: true) }
            }
            guard error == nil, let opened else { throw ShareFileError.unavailable }
            let info = try metadata(opened)
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size >= 0,
                  UInt64(info.st_size) <= ShareWire.fileLimit else { throw ShareFileError.unavailable }
            original = info
            size = UInt64(info.st_size)
            scope = access ? url : nil
            handle = opened
        } catch {
            if access { url.stopAccessingSecurityScopedResource() }
            throw ShareFileError.unavailable
        }
    }

    deinit {
        try? handle.close()
        scope?.stopAccessingSecurityScopedResource()
    }

    /// Read at most one chunk on the sending worker. Recheck at EOF,
    /// including for an empty file, before sending the digest.
    func read(at offset: UInt64) throws -> Data {
        let now = try metadata(handle)
        guard offset <= size, now.st_size == original.st_size,
              now.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
              now.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
              now.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
              now.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw ShareFileError.unavailable }
        let count = min(ShareWire.chunkLimit, Int(size - offset))
        if count == 0 { return Data() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var read = 0
            while read < count {
                let n = pread(handle.fileDescriptor, bytes.baseAddress! + read, count - read, off_t(offset) + off_t(read))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ShareFileError.unavailable }
                read += n
            }
        }
        return data
    }
}

/// One private download. Only the receiving worker writes and flushes it.
/// It then hands the final atomic rename to the session queue, where the
/// transfer and permission are rechecked. Dropping the download at any
/// earlier point removes the partial file, even after a failed write.
final class ShareDestination: Sendable {
    private let folder: URL
    private let directory: FileHandle
    private let temporary: URL
    private let handle: FileHandle
    private let name: String
    private let size: UInt64

    init(folder: URL, name: String, size: UInt64) throws {
        guard folder.isFileURL, ShareWire.valid(name: name), !name.hasPrefix("."),
              size <= ShareWire.fileLimit else { throw ShareFileError.unavailable }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ShareFileError.unavailable }
        directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        // Outside Documents, so the Files app cannot expose partial or
        // unverified contents. Exclusive publication requires the same volume.
        temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = open(temporary.path, O_WRONLY | O_CREAT | O_CLOEXEC | O_EXCL | O_NOFOLLOW, 0o600)
        guard file >= 0 else { throw ShareFileError.unavailable }
        handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        self.folder = folder
        self.size = size
        self.name = name
        if size > 0 {
            var space = fstore_t()
            space.fst_flags = UInt32(F_ALLOCATEALL)
            space.fst_posmode = Int32(F_PEOFPOSMODE)
            space.fst_length = off_t(size)
            guard fcntl(file, F_PREALLOCATE, &space) == 0 else { throw ShareFileError.unavailable }
        }
    }

    deinit { unlink(temporary.path) }

    func write(_ batch: Data, at offset: UInt64) throws {
        guard offset <= size, batch.count <= size - offset, batch.count <= ShareWire.window,
              try metadata(handle).st_size == off_t(offset) else {
            throw ShareFileError.unavailable
        }
        try batch.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count {
                let count = min(bytes.count - written, ShareWire.chunkLimit)
                let n = pwrite(handle.fileDescriptor, bytes.baseAddress! + written, count, off_t(offset) + off_t(written))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ShareFileError.unavailable }
                written += n
            }
        }
    }

    struct Ready: Sendable {
        fileprivate let file: ShareDestination
        fileprivate let version: stat

        func publish() throws -> URL { try file.publish(version) }
    }

    func flush() throws -> Ready {
        let version = try metadata(handle)
        guard version.st_size == off_t(size) else { throw ShareFileError.unavailable }
        try handle.synchronize()
        try handle.close()
        return Ready(file: self, version: version)
    }

    /// Do not follow an alias replacing Received or overwrite an existing
    /// destination, including a symbolic link, even if it appears mid-save.
    private func publish(_ version: stat) throws -> URL {
        var file = stat()
        guard lstat(temporary.path, &file) == 0, file.st_dev == version.st_dev, file.st_ino == version.st_ino,
              file.st_size == version.st_size, file.st_mtimespec.tv_sec == version.st_mtimespec.tv_sec,
              file.st_mtimespec.tv_nsec == version.st_mtimespec.tv_nsec else { throw ShareFileError.unavailable }
        let opened = try metadata(directory)
        var current = stat()
        guard lstat(folder.path, &current) == 0, current.st_dev == opened.st_dev,
              current.st_ino == opened.st_ino else { throw ShareFileError.unavailable }
        for number in 1...1000 {
            let leaf = try copyName(number)
            if renameatx_np(AT_FDCWD, temporary.path, directory.fileDescriptor, leaf, UInt32(RENAME_EXCL)) == 0 {
                return folder.appendingPathComponent(leaf, isDirectory: false)
            }
            guard errno == EEXIST else { break }
        }
        throw ShareFileError.unavailable
    }

    private func copyName(_ number: Int) throws -> String {
        guard number > 1 else { return name }
        let path = name as NSString
        let ext = path.pathExtension
        let suffix = " (\(number))" + (ext.isEmpty ? "" : "." + ext)
        var stem = path.deletingPathExtension
        while !stem.isEmpty && stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
        guard !stem.isEmpty else { throw ShareFileError.unavailable }
        return stem + suffix
    }
}
