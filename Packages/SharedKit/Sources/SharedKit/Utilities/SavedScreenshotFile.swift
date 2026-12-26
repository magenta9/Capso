import Darwin
import Foundation

/// A screenshot and the identity captured by its writer, before another file
/// can occupy the published name. Check currentURL at the point of use.
public struct SavedScreenshotFile: Equatable, Sendable {
    let url: URL
    let identity: DeliveryFileIdentity

    public var currentURL: URL? {
        guard FileManager.default.isReadableFile(atPath: url.path),
              DeliveryFileIdentity.of(url) == identity else { return nil }
        return url
    }

    /// Adopts an existing file. New exports retain the value returned by their writer.
    public init?(_ url: URL?) {
        guard let url, url.isFileURL, let identity = DeliveryFileIdentity.of(url) else { return nil }
        self.init(url: url, identity: identity)
    }

    fileprivate init(url: URL, identity: DeliveryFileIdentity) {
        self.url = url
        self.identity = identity
    }
}

/// A suggested name may be numbered to avoid collisions. A Save As choice
/// authorizes replacing only the file present when the user confirmed it.
public struct ScreenshotFileDestination: Sendable {
    private let preferred: URL
    private let original: DeliveryFileIdentity?
    private let mayAddSuffix: Bool

    public init(suggested url: URL) {
        preferred = url
        original = nil
        mayAddSuffix = true
    }

    public init(chosen url: URL) {
        preferred = url
        original = DeliveryFileIdentity.of(url)
        mayAddSuffix = false
    }

    public func write(_ data: Data) throws -> SavedScreenshotFile {
        let files = FileManager.default
        let staging = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: preferred, create: true
        )
        defer { try? files.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent(preferred.lastPathComponent)
        let staged = try create(data, at: temporary)

        if let original {
            // FileManager can replace entire directories. Only replace the
            // original regular file and preserve its permissions.
            guard DeliveryFileIdentity.of(preferred) == original else { throw CocoaError(.fileWriteFileExists) }
            _ = try files.replaceItemAt(preferred, withItemAt: temporary)
            return SavedScreenshotFile(url: preferred, identity: staged)
        }

        let stem = preferred.deletingPathExtension().lastPathComponent
        var candidate = preferred
        var suffix = 2
        while true {
            if renamex_np(temporary.path, candidate.path, UInt32(RENAME_EXCL)) == 0 {
                return SavedScreenshotFile(url: candidate, identity: staged)
            }
            let code = errno
            if code == ENOTSUP || code == EOPNOTSUPP || code == EXDEV {
                // Some volumes lack exclusive rename. Bind to the descriptor
                // opened with O_EXCL, never to a subsequent lookup by name.
                do {
                    return try SavedScreenshotFile(url: candidate, identity: create(data, at: candidate))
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
