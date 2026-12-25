import Foundation

/// Tracks one finished recording's automatic clipboard copy so Save/Copy can
/// reuse the encoded file.
public struct RecordingClipboardState: Sendable, Equatable {
    public var copiedFileURL: URL?

    public init(copiedFileURL: URL? = nil) {
        self.copiedFileURL = copiedFileURL
    }
}
