import Foundation

public enum DiskSpace {
    /// Below this, an active recording is stopped so the file can still be finalized.
    public static let minimumToKeepRecording: Int64 = 1_000_000_000
    /// Below this, the user is warned before a recording starts.
    public static let recommendedToStartRecording: Int64 = 3_000_000_000

    /// Free space usable for important data on the volume containing `url`.
    /// `url` may not exist yet; its closest existing parent is checked instead.
    public static func availableBytes(at url: URL) -> Int64? {
        var existing = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            existing.deleteLastPathComponent()
        }
        existing.removeAllCachedResourceValues()
        guard let values = try? existing.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        ) else { return nil }
        // Volumes that can't purge files, such as exFAT drives, report 0 for important usage.
        if let important = values.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    /// Free space on whichever is fuller: the volume a recording is written to,
    /// or the one it is exported to afterwards.
    public static func availableBytesForRecording(
        exportingTo exportDirectory: URL?,
        availableBytes: @escaping @Sendable (URL) -> Int64? = availableBytes(at:)
    ) async -> Int64? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: minimumAvailableBytes(
                    recordingDirectory: ScreenRecorder.recordingDirectory,
                    exportDirectory: exportDirectory,
                    availableBytes: availableBytes
                ))
            }
        }
    }

    /// Recheck the frozen automatic-save destination after the writer finishes.
    public static func availableBytesForExport(
        at directory: URL,
        availableBytes: @escaping @Sendable (URL) -> Int64? = availableBytes(at:)
    ) async -> Int64? {
        await Task.detached(priority: .userInitiated) { availableBytes(directory) }.value
    }

    static func minimumAvailableBytes(
        recordingDirectory: URL,
        exportDirectory: URL?,
        availableBytes: (URL) -> Int64?
    ) -> Int64? {
        [exportDirectory, recordingDirectory]
            .compactMap { $0 }
            .compactMap(availableBytes)
            .min()
    }
}
