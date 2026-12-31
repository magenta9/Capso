import Darwin
import Foundation

/// A finished file at a particular path. Never trust the path alone after an asynchronous operation.
public struct DeliveryFileSnapshot: Codable, Equatable, Sendable {
    public let url: URL
    public let identity: DeliveryFileIdentity

    public init?(_ url: URL) {
        guard let identity = DeliveryFileIdentity.of(url) else { return nil }
        self.url = url
        self.identity = identity
    }

    public var currentURL: URL? { DeliveryFileIdentity.of(url) == identity ? url : nil }
    public func removeIfCurrent() { _ = try? identity.removeIfCurrent(at: url) }

    /// Capture the destination identity before publishing the copy. A later
    /// replacement at the public path must never become the delivery receipt.
    public func copy(to destination: URL) throws -> DeliveryFileSnapshot {
        // Avoid staging a large movie twice on volumes known to lack RENAME_EXCL.
        let folder = destination.deletingLastPathComponent()
        let volume = try? folder.resourceValues(forKeys: [.volumeSupportsExclusiveRenamingKey])
        if volume?.volumeSupportsExclusiveRenaming == false {
            return try copyExclusively(to: destination)
        }
        return try copy(to: destination) { renamex_np($0.path, $1.path, UInt32(RENAME_EXCL)) }
    }

    func copy(to destination: URL, exclusiveRename: (URL, URL) -> Int32) throws -> DeliveryFileSnapshot {
        guard let source = currentURL else { throw CocoaError(.fileReadNoSuchFile) }
        // Skip copying a long movie for names already taken. The exclusive
        // rename still resolves collisions with concurrent saves.
        if FileManager.default.fileExists(atPath: destination.path) { throw CocoaError(.fileWriteFileExists) }
        let staged = destination.deletingLastPathComponent().appendingPathComponent(".capso-copy-\(UUID())")
        try FileManager.default.copyItem(at: source, to: staged)
        guard let copy = DeliveryFileSnapshot(staged) else { throw CocoaError(.fileWriteUnknown) }
        guard currentURL != nil, copy.identity.fileSize == identity.fileSize else {
            copy.removeIfCurrent()
            throw CocoaError(.fileReadCorruptFile)
        }
        if exclusiveRename(staged, destination) != 0 {
            let code = errno
            copy.removeIfCurrent()
            if code == ENOTSUP || code == EOPNOTSUPP || code == EXDEV {
                return try copyExclusively(to: destination)
            }
            if code == EEXIST { throw CocoaError(.fileWriteFileExists) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return try Self.verified(destination, written: copy.identity)
    }

    private static func transferContents(_ input: Int32, _ output: Int32) throws {
        guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // Without exclusive rename, keep both descriptors pinned through the transfer.
    func copyExclusively(
        to destination: URL, transfer: (Int32, Int32) throws -> Void = Self.transferContents
    ) throws -> DeliveryFileSnapshot {
        let input = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard input >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(input) }
        guard DeliveryFileIdentity.of(fileDescriptor: input) == identity else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        let output = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard output >= 0 else {
            if errno == EEXIST { throw CocoaError(.fileWriteFileExists) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        var written: DeliveryFileIdentity?
        do {
            try transfer(input, output)
            written = DeliveryFileIdentity.of(fileDescriptor: output)
            guard currentURL != nil else { throw CocoaError(.fileReadCorruptFile) }
            guard let written, written.fileSize == identity.fileSize else { throw CocoaError(.fileWriteUnknown) }
            try handle.close()
            return try Self.verified(destination, written: written)
        } catch {
            let partial = written ?? DeliveryFileIdentity.of(fileDescriptor: output)
            try? handle.close()
            _ = try? partial?.removeIfCurrent(at: destination)
            throw error
        }
    }

    private static func verified(_ destination: URL, written: DeliveryFileIdentity) throws -> DeliveryFileSnapshot {
        guard let result = DeliveryFileSnapshot(destination), result.identity == written else {
            throw CocoaError(.fileWriteUnknown)
        }
        return result
    }
}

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

    public init?(_ info: stat) {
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
    public func removeIfCurrent(at url: URL) throws -> Bool {
        guard Self.of(url) == self else { return false }
        if unlink(url.path) == 0 { return true }
        if errno == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
