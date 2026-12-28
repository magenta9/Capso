import Darwin
import Foundation

/// A file can keep its ID while the writer appends data. A finished export must
/// also match the size and modification time captured by the writer.
struct DeliveryFileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    let fileSize: Int64
    private let seconds: Int
    private let nanoseconds: Int

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        fileSize = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    static func of(_ url: URL) -> DeliveryFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Self(info)
    }

    static func of(fileDescriptor: Int32) -> DeliveryFileIdentity? {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else { return nil }
        return Self(info)
    }

    /// Only unlink a file. Cleanup must never recurse into a directory.
    func removeIfCurrent(at url: URL) throws -> Bool {
        guard Self.of(url) == self else { return false }
        if unlink(url.path) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
