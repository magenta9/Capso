import CoreGraphics

public enum RecordingResolution: String, Codable, Sendable {
    case original, uhd4K, hd1080, hd720
    case gif1920, gif1080, gif720

    public var bounds: CGSize? {
        switch self {
        case .original: nil
        case .uhd4K: CGSize(width: 3840, height: 2160)
        case .hd1080: CGSize(width: 1920, height: 1080)
        case .hd720: CGSize(width: 1280, height: 720)
        case .gif1920: CGSize(width: 1920, height: 1920)
        case .gif1080: CGSize(width: 1080, height: 1080)
        case .gif720: CGSize(width: 720, height: 720)
        }
    }

    /// ScreenCaptureKit and the toolbar use the same even-pixel NV12 dimensions.
    public func pixelSize(for size: CGSize, scale: CGFloat) -> CGSize {
        let width = size.width * max(1, scale)
        let height = size.height * max(1, scale)
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            return CGSize(width: 2, height: 2)
        }
        if let bounds {
            let longEdge = max(width, height)
            let shortEdge = min(width, height)
            let ratio = min(bounds.width / longEdge, bounds.height / shortEdge)
            if ratio < 1 {
                return CGSize(
                    width: max(2, (width * ratio / 2).rounded() * 2),
                    height: max(2, (height * ratio / 2).rounded() * 2)
                )
            }
        }
        return CGSize(width: ceil(width / 2) * 2, height: ceil(height / 2) * 2)
    }
}

public enum RecordingCompletion: String, CaseIterable, Codable, Sendable {
    case preview, save, editor
}

extension RecordingFormat {
    public var resolutions: [RecordingResolution] {
        switch self {
        case .mp4: [.original, .uhd4K, .hd1080, .hd720]
        case .gif: [.gif1920, .gif1080, .gif720]
        }
    }

    public var frameRates: [Int] {
        switch self {
        case .mp4: [15, 24, 30, 60]
        case .gif: [10, 15, 20, 25]
        }
    }
}

/// A snapshot is taken at start so restarting and completing the recording
/// keep the same settings even if preferences change during the session.
public struct RecordingProfile: Equatable, Codable, Sendable {
    public let format: RecordingFormat
    public var resolution: RecordingResolution
    public var fps: Int
    public var completion: RecordingCompletion

    // The source video already fits the chosen box, including portrait selections.
    // A landscape quality preset would shrink a portrait MP4 a second time.
    public var exportQuality: ExportQuality {
        switch resolution {
        case .gif1080: .social
        case .gif720: .web
        default: .maximum
        }
    }

    public var gifFrameRate: Int? { format == .gif ? fps : nil }

    public init(format: RecordingFormat, resolution: RecordingResolution, fps: Int, completion: RecordingCompletion) {
        self.format = format
        self.resolution = format.resolutions.contains(resolution) ? resolution : format.resolutions[0]
        self.fps = format.frameRates.contains(fps) ? fps : (format == .mp4 ? 30 : 15)
        self.completion = completion
    }
}
