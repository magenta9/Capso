import Darwin
import Foundation

/// A file can keep its ID while the writer appends data. A finished export must
/// also match the size and modification time captured by the writer.
public struct DeliveryFileIdentity: Codable, Equatable, Sendable {
    public struct ID: Codable, Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    public let id: ID
    public let fileSize: Int64
    private let seconds: Int
    private let nanoseconds: Int

    // Preserve the on-disk format of interrupted recordings.
    private enum CodingKeys: String, CodingKey {
        case id, fileSize = "size", seconds, nanoseconds
    }

    public var modificationDate: Date {
        Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) * 1e-9)
    }

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFREG else { return nil }
        id = ID(device: info.st_dev, inode: info.st_ino)
        fileSize = info.st_size
        seconds = info.st_mtimespec.tv_sec
        nanoseconds = info.st_mtimespec.tv_nsec
    }

    public nonisolated static func of(_ url: URL) -> DeliveryFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Self(info)
    }

    public static func of(fileDescriptor: Int32) -> DeliveryFileIdentity? {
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
