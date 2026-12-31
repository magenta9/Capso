import Darwin
import Foundation
import struct SharedKit.DeliveryFileIdentity

/// A screenshot and the identity captured by its writer, before another file
/// can occupy the published name. Check currentURL at the point of use.
public struct SavedScreenshotFile: Equatable, Sendable {
    /// A same-size edit can restore mtime. Read the screenshot's identity
    /// and status change time from one snapshot, including on the drag path.
    struct Version: Equatable, Sendable {
        let identity: DeliveryFileIdentity
        private let changedSeconds: Int
        private let changedNanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, let identity = DeliveryFileIdentity(info) else { return nil }
            self.identity = identity
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    let url: URL
    let version: Version
    var identity: DeliveryFileIdentity { version.identity }

    public var currentURL: URL? {
        guard FileManager.default.isReadableFile(atPath: url.path), Version(url) == version else { return nil }
        return url
    }

    /// Adopts an existing file. New exports retain the value returned by their writer.
    public init?(_ url: URL?) {
        guard let url, url.isFileURL, let version = Version(url) else { return nil }
        self.url = url
        self.version = version
    }

    /// Rename and replacement can update ctime. Capture it at the final name
    /// only after checking that the file still belongs to the writer.
    fileprivate init(published url: URL, written: DeliveryFileIdentity) throws {
        guard let file = Self(url), file.identity == written else { throw CocoaError(.fileWriteFileExists) }
        self = file
    }

    /// Discard only the unpublished clipboard file created by this export.
    public func removeIfCurrent() throws -> Bool {
        guard Version(url) == version else { return false }
        return try identity.removeIfCurrent(at: url)
    }
}

/// A suggested name may be numbered to avoid collisions. A Save As choice
/// authorizes replacing only the file present when the user confirmed it.
public struct ScreenshotFileDestination: Sendable {
    private let preferred: URL
    private let original: SavedScreenshotFile.Version?
    private let mayAddSuffix: Bool
    var didStage: (@Sendable (URL) -> Void)?

    public init(suggested url: URL) {
        preferred = url
        original = nil
        mayAddSuffix = true
    }

    public init(chosen url: URL) {
        preferred = url
        original = SavedScreenshotFile.Version(url)
        mayAddSuffix = false
    }

    public func write(_ data: Data) throws -> SavedScreenshotFile {
        try write(data, checkBeforePublishing: {})
    }

    /// Run a final, synchronous validity check before each publication attempt.
    public func write(_ data: Data, checkBeforePublishing: () throws -> Void) throws -> SavedScreenshotFile {
        let files = FileManager.default
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: preferred, create: true
        )
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(preferred.lastPathComponent)
        let staged = try create(data, at: temporary)
        didStage?(temporary)

        if let original {
            // FileManager can replace entire directories. Only replace the
            // original regular file and preserve its permissions.
            func requireOriginalFile() throws {
                guard SavedScreenshotFile.Version(preferred) == original else { throw CocoaError(.fileWriteFileExists) }
            }
            try requireOriginalFile()
            try checkBeforePublishing()
            // Another writer can change the target during the callback.
            // replaceItemAt cannot check its identity atomically.
            try requireOriginalFile()
            _ = try files.replaceItemAt(preferred, withItemAt: temporary)
            return try SavedScreenshotFile(published: preferred, written: staged)
        }

        let stem = preferred.deletingPathExtension().lastPathComponent
        var candidate = preferred
        var suffix = 2
        while true {
            try checkBeforePublishing()
            if renamex_np(temporary.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
                return try SavedScreenshotFile(published: candidate, written: staged)
            }
            let code = errno
            if code == ENOTSUP || code == EOPNOTSUPP || code == EXDEV {
                // Some volumes lack exclusive rename. Bind to the descriptor
                // opened with O_EXCL, never to a subsequent lookup by name.
                try checkBeforePublishing()
                do {
                    return try SavedScreenshotFile(published: candidate, written: create(data, at: candidate))
                } catch POSIXError.EEXIST {
                    // Try the next available name.
                }
            } else if code != EEXIST {
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            guard mayAddSuffix else { throw CocoaError(.fileWriteFileExists) }
            candidate = preferred.deletingLastPathComponent()
                .appendingPathComponent("\(stem) \(suffix)").appendingPathExtension(preferred.pathExtension)
            suffix += 1
        }
    }

    private func create(_ data: Data, at url: URL) throws -> DeliveryFileIdentity {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var written: DeliveryFileIdentity?
        do {
            try handle.write(contentsOf: data)
            written = DeliveryFileIdentity.of(fileDescriptor: fd)
            guard let identity = written,
                  identity.fileSize == data.count else { throw CocoaError(.fileWriteUnknown) }
            try handle.close()
            return identity
        } catch {
            let partial = written ?? DeliveryFileIdentity.of(fileDescriptor: fd)
            try? handle.close()
            _ = try? partial?.removeIfCurrent(at: url)
            throw error
        }
    }
}
