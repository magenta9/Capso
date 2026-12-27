import Darwin
import Foundation
import struct SharedKit.DeliveryFileIdentity

/// Remembers the recording in progress so it can be recovered if the app quits
/// before the recording is finalized.
public struct InterruptedRecording: Sendable, Equatable {
    /// Optional capture metadata. Missing for recordings made by older versions.
    struct Details: Codable, Sendable, Equatable {
        var videoPath: String
        var fileID: DeliveryFileIdentity.ID?
        var terminalSnapshot: DeliveryFileIdentity?
        var format: String?
        var recordingAreaWidth: Double
        var recordingAreaHeight: Double
    }

    public let videoURL: URL
    public let sourceIdentity: DeliveryFileIdentity
    public let format: RecordingFormat
    public let recordingAreaSize: CGSize?

    static let key = "inProgressRecordingPath"
    static let detailsKey = "inProgressRecordingDetails"
    private static let leftoversKey = "interruptedRecordingLeftovers"

    private static let leftoversLock = NSLock()

    private static func leftovers(in defaults: UserDefaults) -> [String: DeliveryFileIdentity] {
        defaults.data(forKey: leftoversKey)
            .flatMap { try? JSONDecoder().decode([String: DeliveryFileIdentity].self, from: $0) } ?? [:]
    }

    private static func updateLeftovers(in defaults: UserDefaults, edit: (inout [String: DeliveryFileIdentity]) -> Void) {
        leftoversLock.withLock {
            var current = leftovers(in: defaults)
            edit(&current)
            guard let data = try? JSONEncoder().encode(current) else { return }
            defaults.set(data, forKey: leftoversKey)
        }
    }

    static func removeStaleRecordings(in directory: URL, before cutoff: Date, defaults: UserDefaults) {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        let candidates = leftovers(in: defaults)
        var removed: [String: DeliveryFileIdentity] = [:]
        for (path, original) in candidates {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard url.deletingLastPathComponent().path == directory.path, url.pathExtension == "mov" else { continue }
            guard defaults.string(forKey: key) != path else { continue }
            guard DeliveryFileIdentity.of(url) == original else {
                removed[path] = original
                continue
            }
            if original.modificationDate < cutoff, DeliveryFileIdentity.of(url) == original, unlink(url.path) == 0 {
                removed[path] = original
            }
        }
        // Scan outside the lock. A recording may have failed or been claimed in the meantime.
        guard !removed.isEmpty else { return }
        updateLeftovers(in: defaults) { current in
            for (path, original) in removed where current[path] == original {
                current[path] = nil
            }
        }
    }

    static func mark(
        _ url: URL,
        format: RecordingFormat = .video,
        recordingAreaSize: CGSize = .zero,
        fileID: DeliveryFileIdentity.ID? = nil,
        defaults: UserDefaults = .standard
    ) {
        guard let fileID = fileID ?? DeliveryFileIdentity.of(url)?.id else { return }
        let details = Details(
            videoPath: url.path, fileID: fileID,
            format: format.rawValue,
            recordingAreaWidth: recordingAreaSize.width,
            recordingAreaHeight: recordingAreaSize.height
        )
        defaults.set(try? JSONEncoder().encode(details), forKey: detailsKey)
        defaults.set(url.path, forKey: key)
    }

    private static func details(for path: String, defaults: UserDefaults) -> Details? {
        defaults.data(forKey: detailsKey)
            .flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
            .flatMap { $0.videoPath == path ? $0 : nil }
    }

    /// A live file can grow after it is marked. A failed writer cannot account for later edits.
    static func seal(
        _ url: URL, snapshot: DeliveryFileIdentity, defaults: UserDefaults
    ) -> Bool {
        guard defaults.string(forKey: key) == url.path,
              var details = details(for: url.path, defaults: defaults), details.fileID == snapshot.id else { return false }
        if let terminal = details.terminalSnapshot { return terminal == snapshot }
        details.terminalSnapshot = snapshot
        guard let sealed = try? JSONEncoder().encode(details) else { return false }
        defaults.set(sealed, forKey: detailsKey)
        return true
    }

    static func hasSealedMarker(
        for url: URL, snapshot: DeliveryFileIdentity, defaults: UserDefaults
    ) -> Bool {
        guard defaults.string(forKey: key) == url.path,
              let details = details(for: url.path, defaults: defaults) else { return false }
        return details.fileID == snapshot.id && details.terminalSnapshot == snapshot
    }

    @discardableResult
    static func registerLeftover(_ url: URL, snapshot: DeliveryFileIdentity, defaults: UserDefaults) -> Bool {
        guard DeliveryFileIdentity.of(url) == snapshot else { return false }
        updateLeftovers(in: defaults) { $0[url.path] = snapshot }
        return true
    }

    /// End only this writer's claim. A new recording may already own the recovery marker.
    static func finish(
        _ output: RecordingOutputFile, in directory: URL,
        leftover: DeliveryFileIdentity?, defaults: UserDefaults
    ) {
        let url = output.url
        if defaults.string(forKey: key) == url.path {
            guard details(for: url.path, defaults: defaults)?.fileID == output.id else { return }
            clear(defaults: defaults)
        }
        guard let leftover, leftover.id == output.id, leftover.fileSize > 0,
              url.deletingLastPathComponent().path == directory.path, url.pathExtension == "mov",
              defaults.string(forKey: key) != url.path else { return }
        registerLeftover(url, snapshot: leftover, defaults: defaults)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: detailsKey)
    }

    /// Returns the recording left behind by an unfinished session, if its video
    /// still exists, and forgets it so recovery runs at most once.
    public static func take(
        defaults: UserDefaults = .standard, whenUnmarked: () -> Void = {}
    ) -> InterruptedRecording? {
        guard let path = defaults.string(forKey: key) else {
            whenUnmarked()
            return nil
        }
        let details = details(for: path, defaults: defaults)
        clear(defaults: defaults)

        let url = URL(fileURLWithPath: path)
        guard let identity = DeliveryFileIdentity.of(url) else { return nil }
        if let fileID = details?.fileID {
            guard identity.id == fileID else { return nil }
            if let terminal = details?.terminalSnapshot, terminal != identity { return nil }
            guard registerLeftover(url, snapshot: identity, defaults: defaults),
                  DeliveryFileIdentity.of(url) == identity else { return nil }
        }
        return InterruptedRecording(
            videoURL: url, sourceIdentity: identity,
            format: details?.format.flatMap(RecordingFormat.init(rawValue:)) ?? .video,
            recordingAreaSize: details.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
        )
    }
}
