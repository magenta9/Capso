import Darwin
import Foundation

public struct DeliveryFileIdentity: Equatable, Sendable {
    let deviceID: dev_t
    let inode: ino_t
    public let fileSize: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int

    var modificationDate: Date {
        Date(timeIntervalSince1970: Double(modifiedSeconds) + Double(modifiedNanoseconds) * 1e-9)
    }

    public nonisolated static func of(_ url: URL) -> DeliveryFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return identity(of: info)
    }

    static func of(fileDescriptor: Int32) -> DeliveryFileIdentity? {
        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else { return nil }
        return identity(of: info)
    }

    /// Only unlink a file. Cleanup must never recurse into a directory.
    func removeIfCurrent(at url: URL) throws -> Bool {
        guard Self.of(url) == self else { return false }
        if unlink(url.path) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func identity(of info: stat) -> DeliveryFileIdentity? {
        guard (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return DeliveryFileIdentity(
            deviceID: info.st_dev,
            inode: info.st_ino,
            fileSize: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec
        )
    }
}
