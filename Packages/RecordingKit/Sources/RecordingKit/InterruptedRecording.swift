import Foundation

/// Remembers the recording in progress so it can be recovered if the app quits
/// before the recording is finalized.
public struct InterruptedRecording: Sendable, Equatable {
    /// Optional capture metadata. Missing for recordings made by older versions.
    struct Details: Codable, Sendable, Equatable {
        var videoPath: String
        var format: String?
        var recordingAreaWidth: Double
        var recordingAreaHeight: Double
    }

    public let videoURL: URL
    public let format: RecordingFormat
    public let recordingAreaSize: CGSize?

    static let key = "inProgressRecordingPath"
    static let detailsKey = "inProgressRecordingDetails"

    static func mark(
        _ url: URL,
        format: RecordingFormat = .video,
        recordingAreaSize: CGSize = .zero,
        defaults: UserDefaults = .standard
    ) {
        let details = Details(
            videoPath: url.path,
            format: format.rawValue,
            recordingAreaWidth: recordingAreaSize.width,
            recordingAreaHeight: recordingAreaSize.height
        )
        defaults.set(try? JSONEncoder().encode(details), forKey: detailsKey)
        defaults.set(url.path, forKey: key)
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: detailsKey)
    }

    /// Returns the recording left behind by an unfinished session, if its video
    /// still exists, and forgets it so recovery runs at most once.
    public static func take(defaults: UserDefaults = .standard) -> InterruptedRecording? {
        guard let path = defaults.string(forKey: key) else { return nil }
        let details = defaults.data(forKey: detailsKey)
            .flatMap { try? JSONDecoder().decode(Details.self, from: $0) }
            .flatMap { $0.videoPath == path ? $0 : nil }
        clear(defaults: defaults)

        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return InterruptedRecording(
            videoURL: URL(fileURLWithPath: path),
            format: details?.format.flatMap(RecordingFormat.init(rawValue:)) ?? .video,
            recordingAreaSize: details.map { CGSize(width: $0.recordingAreaWidth, height: $0.recordingAreaHeight) }
        )
    }
}
