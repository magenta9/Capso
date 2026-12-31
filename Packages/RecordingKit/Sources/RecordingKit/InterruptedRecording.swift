import Darwin
import Foundation
import struct SharedKit.DeliveryFileIdentity
import struct SharedKit.DeliveryFileSnapshot
import class SharedKit.RecordingOutputFile
import struct SharedKit.RecordingProfile

/// Remembers the recording in progress so it can be recovered if the app quits
/// before the recording is finalized.
public struct InterruptedRecording: Sendable, Equatable {
    private struct Tracks: Codable, Equatable, Sendable {
        var cursor: DeliveryFileSnapshot?
        var camera: DeliveryFileSnapshot?
        var writingCamera: DeliveryFileIdentity.ID?
    }

    /// What the editor needs besides the video. Missing for recordings made by older versions.
    private struct Details: Codable, Sendable {
        var entryID: UUID?
        var agentSource: AgentRecordingSource?
        var videoPath: String
        var fileID: DeliveryFileIdentity.ID?
        var terminalSnapshot: DeliveryFileIdentity?
        var exportedFile: DeliveryFileSnapshot?
        var tracks: Tracks?
        var cursorTelemetryPath: String?
        var cameraVideoPath: String?
        var showsCursor: Bool?
        var format: String?
        var profile: RecordingProfile?
        var recordingAreaWidth: Double
        var recordingAreaHeight: Double
    }

    public let entryID: UUID?
    public let agentSource: AgentRecordingSource?
    public let videoURL: URL
    public let sourceIdentity: DeliveryFileIdentity
    public let format: RecordingFormat
    public let profile: RecordingProfile?
    private let tracks: Tracks
    public let exportedFile: DeliveryFileSnapshot?
    public var isCurrent: Bool { DeliveryFileIdentity.of(videoURL) == sourceIdentity }
    public var cursorTelemetryURL: URL? { tracks.cursor?.currentURL }
    /// The separately recorded camera video, if there is one.
    public var cameraVideoURL: URL? { tracks.camera?.currentURL }
    public let showsCursor: Bool?
    public let recordingAreaSize: CGSize?

    static let key = "inProgressRecordingPath"
    static let detailsKey = "inProgressRecordingDetails"
    private static let pendingKey = "pendingAgentRecordingSaves"
    private static let pendingUserKey = "pendingUserRecordingSaves"
    private static let leftoversKey = "interruptedRecordingLeftovers"

    private static func leftovers(_ defaults: UserDefaults) -> [String: DeliveryFileIdentity] {
        guard let data = defaults.data(forKey: leftoversKey) else { return [:] }
        return (try? JSONDecoder().decode([String: DeliveryFileIdentity].self, from: data)) ?? [:]
    }

    @MainActor static func registerLeftover(_ file: DeliveryFileSnapshot, defaults: UserDefaults = .standard) {
        var files = leftovers(defaults)
        files[file.url.path] = file.identity
        defaults.set(try? JSONEncoder().encode(files), forKey: leftoversKey)
    }

    /// Never infer ownership from an extension, a filename or the age of a file.
    @MainActor static func removeStaleRecordings(in directory: URL, before cutoff: Date, defaults: UserDefaults) {
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return }
        var files = leftovers(defaults)
        guard !files.isEmpty else { return }
        let protected = protectedPaths(defaults: defaults)
        for (path, original) in files {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard url.deletingLastPathComponent().path == directory.path,
                  !protected.contains(url.standardizedFileURL.path) else { continue }
            if isMissing(url) || DeliveryFileIdentity.of(url).map({ $0 != original }) == true {
                files[path] = nil
            } else if original.modificationDate < cutoff, (try? original.removeIfCurrent(at: url)) == true {
                files[path] = nil
            }
        }
        if files.isEmpty { defaults.removeObject(forKey: leftoversKey) }
        else { defaults.set(try? JSONEncoder().encode(files), forKey: leftoversKey) }
    }

    private static func isMissing(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) != 0 && errno == ENOENT
            && stat(url.deletingLastPathComponent().path, &info) == 0
    }

    /// Protect claimed paths even when a file has changed and is no longer safe to recover.
    static func protectedPaths(defaults: UserDefaults) -> Set<String> {
        var paths = Set<String>()
        func protect(_ path: String, data: Data?) {
            paths.insert(path)
            guard let data, let details = try? JSONDecoder().decode(Details.self, from: data),
                  details.videoPath == path else { return }
            if let cursor = details.cursorTelemetryPath { paths.insert(cursor) }
            if let camera = details.cameraVideoPath { paths.insert(camera) }
        }
        if let path = defaults.string(forKey: key) {
            protect(path, data: defaults.data(forKey: detailsKey))
        }
        for queue in [pendingUserKey, pendingKey] {
            for (path, data) in defaults.dictionary(forKey: queue) ?? [:] {
                protect(path, data: data as? Data)
            }
        }
        return Set(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    }

    /// Move the active marker out of the next writer's slot before any async work.
    /// A failed export stays here across relaunches and unrelated recordings.
    public static func prepareUserRecovery(defaults: UserDefaults = .standard) -> [InterruptedRecording] {
        enqueueAtLaunch(queue: pendingUserKey, defaults: defaults)
        return pendingRecordings(forKey: pendingUserKey, defaults: defaults)
    }

    private static func enqueueAtLaunch(queue: String, defaults: UserDefaults) {
        guard let path = defaults.string(forKey: key) else { return }
        let url = URL(fileURLWithPath: path)
        if isMissing(url) { clear(for: url, defaults: defaults); return }
        // A temporarily unreadable movie still needs a queue slot before the
        // next recording takes over the single active marker.
        let file = RecordingOutputFile(url)
        if let file, !file.tryLock() { return }
        withExtendedLifetime(file) { enqueue(for: url, queue: queue, defaults: defaults) }
    }

    /// A relaunch can overlap the previous process. Read the receipt again after
    /// taking the movie lock, and keep the descriptor alive until delivery ends.
    public func claim(defaults: UserDefaults = .standard) -> (recording: Self, file: RecordingOutputFile)? {
        let key = agentSource == nil ? Self.pendingUserKey : Self.pendingKey
        guard let file = RecordingOutputFile(videoURL), file.tryLock(), file.identity == sourceIdentity,
              let data = defaults.dictionary(forKey: key)?[videoURL.path] as? Data,
              let details = try? JSONDecoder().decode(Details.self, from: data),
              details.videoPath == videoURL.path, details.agentSource == agentSource,
              let current = Self.recover(videoURL.path, details: details),
              current.sourceIdentity == sourceIdentity else { return nil }
        return (current, file)
    }

    static func awaitUserRecovery(for url: URL, snapshot: DeliveryFileIdentity? = nil,
                                  defaults: UserDefaults = .standard) {
        enqueue(for: url, queue: pendingUserKey, snapshot: snapshot, defaults: defaults)
    }

    public static func retainForDelivery(_ file: DeliveryFileSnapshot, format: RecordingFormat,
                                         profile: RecordingProfile?, entryID: UUID,
                                         defaults: UserDefaults = .standard) -> Self? {
        guard let path = file.currentURL?.path else { return nil }
        var pending = defaults.dictionary(forKey: pendingUserKey) ?? [:]
        var details: Details
        if let data = pending[path] as? Data {
            guard let stored = try? JSONDecoder().decode(Details.self, from: data),
                  stored.videoPath == path, stored.terminalSnapshot == file.identity,
                  stored.exportedFile == nil, stored.entryID == nil || stored.entryID == entryID else { return nil }
            details = stored
        } else {
            details = Details(videoPath: path, fileID: file.identity.id, terminalSnapshot: file.identity,
                              tracks: Tracks(), format: format.rawValue, profile: profile,
                              recordingAreaWidth: 0, recordingAreaHeight: 0)
        }
        details.entryID = entryID
        guard let encoded = try? JSONEncoder().encode(details) else { return nil }
        pending[path] = encoded
        defaults.set(pending, forKey: pendingUserKey)
        return recover(path, details: details)
    }

    /// Save the export receipt before starting the asynchronous history insert.
    public func recordExport(_ file: DeliveryFileSnapshot, entryID: UUID, defaults: UserDefaults = .standard) -> Bool {
        guard file.currentURL != nil, file.identity.fileSize > 0,
              var pending = defaults.dictionary(forKey: Self.pendingUserKey),
              let data = pending[videoURL.path] as? Data,
              var details = try? JSONDecoder().decode(Details.self, from: data),
              details.entryID == self.entryID, details.exportedFile == exportedFile,
              details.terminalSnapshot == sourceIdentity, isCurrent else { return false }
        details.exportedFile = file
        details.entryID = entryID
        guard let encoded = try? JSONEncoder().encode(details) else { return false }
        pending[videoURL.path] = encoded
        defaults.set(pending, forKey: Self.pendingUserKey)
        return true
    }

    public func finishUserRecovery(keepingFiles: Bool = false, defaults: UserDefaults = .standard) {
        guard var pending = defaults.dictionary(forKey: Self.pendingUserKey),
              let data = pending[videoURL.path] as? Data,
              let details = try? JSONDecoder().decode(Details.self, from: data),
              !keepingFiles || details.entryID == entryID,
              details.terminalSnapshot == sourceIdentity, isCurrent else { return }
        if keepingFiles {
            // The retry card can still use the originals after History commits.
            // A later launch must be able to expire them if the app quits first.
            var files = Self.leftovers(defaults)
            files[videoURL.path] = sourceIdentity
            for file in [tracks.cursor, tracks.camera].compactMap({ $0 }) {
                files[file.url.path] = file.identity
            }
            defaults.set(try? JSONEncoder().encode(files), forKey: Self.leftoversKey)
        }
        pending[videoURL.path] = nil
        if pending.isEmpty { defaults.removeObject(forKey: Self.pendingUserKey) }
        else { defaults.set(pending, forKey: Self.pendingUserKey) }
        if !keepingFiles { removeOriginals() }
    }

    public func finishAgentRecovery(defaults: UserDefaults = .standard) {
        guard agentSource != nil, isCurrent else { return }
        Self.forget(videoURL, defaults: defaults)
        removeOriginals()
    }

    private func removeOriginals() {
        _ = try? sourceIdentity.removeIfCurrent(at: videoURL)
        tracks.cursor?.removeIfCurrent()
        tracks.camera?.removeIfCurrent()
    }

    /// Keep finalized recordings recoverable even if another recording starts before relaunch.
    static func awaitHistoryInsert(for url: URL? = nil, sealed: Bool = true, defaults: UserDefaults = .standard) {
        enqueue(for: url, queue: pendingKey, sealed: sealed, defaults: defaults)
    }

    private static func enqueue(for url: URL?, queue: String, snapshot: DeliveryFileIdentity? = nil,
                                sealed: Bool = true, defaults: UserDefaults) {
        guard let path = defaults.string(forKey: key), url == nil || path == url?.path else { return }
        let movie = URL(fileURLWithPath: path)
        var details: Details
        let data = defaults.data(forKey: detailsKey)
        if let data, let stored = try? JSONDecoder().decode(Details.self, from: data), stored.videoPath == path {
            guard (stored.agentSource != nil) == (queue == pendingKey) else { return }
            details = stored
        } else {
            // Old path-only markers and stale metadata both fall back to the video alone.
            // Do not strip ownership or identity constraints from a newer schema.
            guard queue == pendingUserKey else { return }
            if let data, let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               raw["videoPath"] as? String == path,
               raw["agentSource"] != nil || raw["fileID"] != nil || raw["terminalSnapshot"] != nil { return }
            guard let file = DeliveryFileIdentity.of(movie) else {
                if isMissing(movie) { clear(for: movie, defaults: defaults) }
                return
            }
            details = Details(videoPath: path, fileID: file.id, recordingAreaWidth: 0, recordingAreaHeight: 0)
        }
        // A timed-out Agent writer can still append a final fragment after stop returns.
        if sealed, details.terminalSnapshot == nil {
            details.terminalSnapshot = snapshot ?? DeliveryFileIdentity.of(movie)
        }
        guard let encoded = try? JSONEncoder().encode(details) else { return }
        var pending = defaults.dictionary(forKey: queue) ?? [:]
        pending[path] = encoded
        defaults.set(pending, forKey: queue)
        clear(for: movie, defaults: defaults)
    }

    /// Bind the retry marker before the database insert, including on a recovery attempt.
    public static func associate(_ url: URL, with entryID: UUID, defaults: UserDefaults = .standard) {
        guard var pending = defaults.dictionary(forKey: pendingKey), let data = pending[url.path] as? Data,
              var details = try? JSONDecoder().decode(Details.self, from: data) else { return }
        details.entryID = entryID
        guard let updated = try? JSONEncoder().encode(details) else { return }
        pending[url.path] = updated
        defaults.set(pending, forKey: pendingKey)
    }

    public static func forget(_ url: URL, defaults: UserDefaults = .standard) {
        guard var pending = defaults.dictionary(forKey: pendingKey) else { return }
        pending[url.path] = nil
        if pending.isEmpty { defaults.removeObject(forKey: pendingKey) }
        else { defaults.set(pending, forKey: pendingKey) }
    }

    public static func discardUnfinished(_ error: UnfinishedAgentRecording,
                                         defaults: UserDefaults = .standard) throws {
        let url = error.fileURL
        defer { forget(url, defaults: defaults) }
        guard let data = defaults.dictionary(forKey: pendingKey)?[url.path] as? Data,
              let details = try? JSONDecoder().decode(Details.self, from: data),
              details.videoPath == url.path, details.agentSource != nil,
              let current = DeliveryFileIdentity.of(url), current.id == details.fileID,
              error.fileID == nil || current.id == error.fileID,
              details.terminalSnapshot == nil || current == details.terminalSnapshot else { return }
        _ = try current.removeIfCurrent(at: url)
    }

    static func mark(
        _ url: URL,
        format: RecordingFormat = .video,
        profile: RecordingProfile? = nil,
        fileID: DeliveryFileIdentity.ID? = nil,
        cursorTelemetryURL: URL? = nil,
        cameraVideoURL: URL? = nil,
        showsCursor: Bool = true,
        recordingAreaSize: CGSize = .zero,
        agentSource: AgentRecordingSource? = nil,
        defaults: UserDefaults = .standard
    ) {
        let details = Details(
            agentSource: agentSource,
            videoPath: url.path,
            fileID: fileID ?? DeliveryFileIdentity.of(url)?.id,
            // The camera preview may have opened its writer before the screen
            // stream started. Its inode is stable, but the movie is still growing.
            tracks: Tracks(cursor: cursorTelemetryURL.flatMap(DeliveryFileSnapshot.init),
                           writingCamera: cameraVideoURL.flatMap { DeliveryFileIdentity.of($0)?.id }),
            cursorTelemetryPath: cursorTelemetryURL?.path,
            cameraVideoPath: cameraVideoURL?.path,
            showsCursor: showsCursor,
            format: format.rawValue,
            profile: profile,
            recordingAreaWidth: recordingAreaSize.width,
            recordingAreaHeight: recordingAreaSize.height
        )
        defaults.set(try? JSONEncoder().encode(details), forKey: detailsKey)
        defaults.set(url.path, forKey: key)
    }

    /// Only the track writers report changes. Cursor saves replace the inode, while a
    /// camera movie grows in place until the final snapshot replaces its writer ID.
    @MainActor public static func trackWritten(_ file: DeliveryFileSnapshot, writingCamera: Bool = false,
                                              defaults: UserDefaults = .standard) {
        func updated(_ data: Data?) -> Data? {
            guard let data, var details = try? JSONDecoder().decode(Details.self, from: data),
                  var tracks = details.tracks else { return nil }
            if details.cursorTelemetryPath == file.url.path, file.currentURL != nil {
                tracks.cursor = file
            } else if details.cameraVideoPath == file.url.path {
                if writingCamera {
                    guard tracks.camera == nil, DeliveryFileIdentity.of(file.url)?.id == file.identity.id else { return nil }
                    tracks.writingCamera = file.identity.id
                } else {
                    guard file.currentURL != nil, tracks.writingCamera == nil || tracks.writingCamera == file.identity.id
                    else { return nil }
                    tracks.camera = file
                    tracks.writingCamera = nil
                }
            } else { return nil }
            details.tracks = tracks
            return try? JSONEncoder().encode(details)
        }
        if let data = updated(defaults.data(forKey: detailsKey)) {
            defaults.set(data, forKey: detailsKey)
            return
        }
        for key in [pendingUserKey, pendingKey] {
            guard var pending = defaults.dictionary(forKey: key) else { continue }
            for (path, value) in pending {
                if let data = updated(value as? Data) {
                    pending[path] = data
                    defaults.set(pending, forKey: key)
                    return
                }
            }
        }
    }

    static func clear(for url: URL? = nil, defaults: UserDefaults = .standard) {
        if let url, defaults.string(forKey: key) != url.path { return }
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: detailsKey)
    }

    /// Returns the recording left behind by an unfinished session, if its video
    /// still exists, and forgets it so recovery runs at most once.
    public static func take(defaults: UserDefaults = .standard) -> InterruptedRecording? {
        guard let path = defaults.string(forKey: key) else { return nil }
        let data = defaults.data(forKey: detailsKey)
        clear(defaults: defaults)
        let details = data.flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
        return recover(path, details: details?.videoPath == path ? details : nil)
    }

    /// At launch, give an interrupted agent session the same retry semantics as a failed insert.
    public static func prepareAgentRecovery(defaults: UserDefaults = .standard) -> [InterruptedRecording] {
        enqueueAtLaunch(queue: pendingKey, defaults: defaults)
        return pendingAgentRecordings(defaults: defaults)
    }

    static func pendingAgentRecordings(defaults: UserDefaults) -> [InterruptedRecording] {
        pendingRecordings(forKey: pendingKey, defaults: defaults)
    }

    private static func pendingRecordings(forKey key: String, defaults: UserDefaults) -> [InterruptedRecording] {
        guard var pending = defaults.dictionary(forKey: key) else { return [] }
        var changed = false
        var recordings: [InterruptedRecording] = []
        var sealing: [RecordingOutputFile] = []
        defer { withExtendedLifetime(sealing) {} }
        for path in pending.keys.sorted() {
            if isMissing(URL(fileURLWithPath: path)) {
                pending[path] = nil
                changed = true
                continue
            }
            guard let data = pending[path] as? Data,
                  var details = try? JSONDecoder().decode(Details.self, from: data),
                  details.videoPath == path, (details.agentSource != nil) == (key == pendingKey) else { continue }
            let needsSnapshot = details.terminalSnapshot == nil || details.tracks == nil || details.tracks?.writingCamera != nil
            if needsSnapshot {
                // A timed-out writer may still append a fragment. Do not freeze
                // a partial movie until the last writer has released its lock.
                guard let file = RecordingOutputFile(URL(fileURLWithPath: path)), file.tryLock() else { continue }
                sealing.append(file)
            }
            guard let recording = recover(path, details: details) else { continue }
            if needsSnapshot {
                details.terminalSnapshot = recording.sourceIdentity
                details.tracks = recording.tracks
                guard let encoded = try? JSONEncoder().encode(details) else { continue }
                pending[path] = encoded
                changed = true
            }
            recordings.append(recording)
        }
        if changed {
            if pending.isEmpty { defaults.removeObject(forKey: key) }
            else { defaults.set(pending, forKey: key) }
        }
        return recordings
    }

    private static func recover(_ path: String, details: Details?) -> InterruptedRecording? {
        let url = URL(fileURLWithPath: path)
        guard let identity = DeliveryFileIdentity.of(url) else { return nil }
        if let id = details?.fileID, id != identity.id { return nil }
        if let snapshot = details?.terminalSnapshot, snapshot != identity { return nil }
        var tracks = details?.tracks ?? Tracks(cursor: details?.cursorTelemetryPath.flatMap(existingFile),
                                               camera: details?.cameraVideoPath.flatMap(existingFile))
        if let id = tracks.writingCamera {
            tracks.writingCamera = nil
            if let file = details?.cameraVideoPath.flatMap(existingFile), file.identity.id == id {
                tracks.camera = file
            }
        }
        return InterruptedRecording(
            entryID: details?.entryID,
            agentSource: details?.agentSource,
            videoURL: url,
            sourceIdentity: identity,
            format: details?.format.flatMap(RecordingFormat.init(rawValue:)) ?? .video,
            profile: details?.profile,
            tracks: tracks,
            exportedFile: details?.exportedFile,
            showsCursor: details?.showsCursor,
            recordingAreaSize: details.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
        )
    }

    private static func existingFile(atPath path: String) -> DeliveryFileSnapshot? {
        DeliveryFileSnapshot(URL(fileURLWithPath: path))
    }
}
