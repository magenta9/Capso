import CoreMedia
import CoreVideo
import Foundation

/// The fast path submits the capture surface directly. A stalled input must
/// release that surface to ScreenCaptureKit before the next frame arrives.
struct RecordingVideoBufferPool {
    private var pool: CVPixelBufferPool?
    private(set) var limit = 1

    mutating func copy(_ sample: CMSampleBuffer) -> CMSampleBuffer? {
        guard let image = sample.imageBuffer, let format = sample.formatDescription,
              CVPixelBufferGetPlaneCount(image) == 2,
              CVPixelBufferGetDataSize(image) <= RecordingVideoInput.maximumPendingBytes else { return nil }
        if pool == nil {
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: CVPixelBufferGetWidth(image),
                kCVPixelBufferHeightKey as String: CVPixelBufferGetHeight(image),
                kCVPixelBufferPixelFormatTypeKey as String: CVPixelBufferGetPixelFormatType(image),
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else {
                return nil
            }
        }
        guard let pool else { return nil }
        let options = [kCVPixelBufferPoolAllocationThresholdKey as String: limit] as CFDictionary
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, options, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferGetPixelFormatType(buffer) == CVPixelBufferGetPixelFormatType(image),
              CVPixelBufferGetWidth(buffer) == CVPixelBufferGetWidth(image),
              CVPixelBufferGetHeight(buffer) == CVPixelBufferGetHeight(image) else { return nil }
        let bytes = CVPixelBufferGetDataSize(buffer)
        guard bytes > 0, bytes <= RecordingVideoInput.maximumPendingBytes else { return nil }
        limit = min(RecordingVideoInput.maximumPendingFrames, RecordingVideoInput.maximumPendingBytes / bytes)
        guard Self.copyPlanes(from: image, to: buffer) else { return nil }
        CVBufferRemoveAllAttachments(buffer)
        CVBufferPropagateAttachments(image, buffer)
        let outputFormat = CMVideoFormatDescriptionMatchesImageBuffer(format, imageBuffer: buffer)
            ? format : try? CMVideoFormatDescription(imageBuffer: buffer)
        guard let outputFormat else { return nil }
        return try? CMSampleBuffer(
            imageBuffer: buffer, formatDescription: outputFormat,
            sampleTiming: .init(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                decodeTimeStamp: sample.decodeTimeStamp)
        )
    }

    private static func copyPlanes(from image: CVPixelBuffer, to buffer: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(image, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            guard let source = CVPixelBufferGetBaseAddressOfPlane(image, plane),
                  let target = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return false }
            let rows = CVPixelBufferGetHeightOfPlane(image, plane)
            let srcStride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
            let dstStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            if srcStride == dstStride {
                memcpy(target, source, srcStride * rows)
            } else {
                for row in 0..<rows {
                    memcpy(target + row * dstStride, source + row * srcStride, min(srcStride, dstStride))
                }
            }
        }
        return true
    }
}
