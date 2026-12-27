import Foundation
import enum SharedKit.VideoCodec
import VideoToolbox

/// A real-time hardware encoder could not be prepared for this exact recording.
public struct RecordingEncoderWarning: Error, Equatable, Sendable {
    public enum Choice: Sendable {
        case cancel, recordAnyway, useHEVC
    }

    public let dimensions: RecordingVideoDimensions
    public let fps: Int
    public let codec: VideoCodec
    public let canUseHEVC: Bool

    @MainActor
    static func resolve(
        config: RecordingConfig,
        dimensions: RecordingVideoDimensions,
        supportsHardware: @Sendable (RecordingVideoDimensions, Int, VideoCodec) -> Bool = canPrepareHardware,
        choose: (@MainActor (Self) async -> Choice)?
    ) async throws -> VideoCodec {
        guard config.format == .video else { return config.codec }
        let warning = try await hardwareWarning(config: config, dimensions: dimensions, supportsHardware: supportsHardware)
        try Task.checkCancellation()
        guard let warning else { return config.codec }
        let choice = await choose?(warning) ?? .cancel
        try Task.checkCancellation()
        switch choice {
        case .recordAnyway: return config.codec
        case .useHEVC where warning.canUseHEVC: return .hevc
        default: throw warning
        }
    }

    private static func hardwareWarning(
        config: RecordingConfig,
        dimensions: RecordingVideoDimensions,
        supportsHardware: @Sendable (RecordingVideoDimensions, Int, VideoCodec) -> Bool
    ) async throws -> Self? {
        try Task.checkCancellation()
        guard !supportsHardware(dimensions, config.fps, config.codec) else { return nil }
        try Task.checkCancellation()
        return Self(
            dimensions: dimensions, fps: config.fps, codec: config.codec,
            canUseHEVC: config.codec == .h264 && supportsHardware(dimensions, config.fps, .hevc)
        )
    }

    private static func canPrepareHardware(_ dimensions: RecordingVideoDimensions, _ fps: Int, _ codec: VideoCodec) -> Bool {
        guard let width = Int32(exactly: dimensions.w), let height = Int32(exactly: dimensions.h),
              width > 0, height > 0, fps > 0 else { return false }
        let hevc = codec == .hevc
        let specification = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: width, height: height,
            codecType: hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &session
        )
        guard status == noErr, let session else { return false }
        defer { VTCompressionSessionInvalidate(session) }
        let properties: [String: Any] = [
            kVTCompressionPropertyKey_RealTime as String: true,
            kVTCompressionPropertyKey_ExpectedFrameRate as String: fps,
            kVTCompressionPropertyKey_AllowFrameReordering as String: false,
            kVTCompressionPropertyKey_ProfileLevel as String: hevc
                ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel,
        ]
        return VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary) == noErr
            && VTCompressionSessionPrepareToEncodeFrames(session) == noErr
    }
}
