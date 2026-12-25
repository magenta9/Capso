import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SharedKit

/// Immutable, single-source-of-truth plan for direct animated GIF export.
///
/// Guarantees:
/// - Actual submitted frames never exceed `maxFrameCount`.
/// - Dimensions, per-frame pixel count, and total estimated uncompressed RGBA8 bytes stay within
///   budget using overflow-safe arithmetic.
/// - Long clips (> 600s) smoothly drop below 1 fps with a single rational `CMTime` `frameDuration`.
public struct DirectGIFExportPlan: Sendable, Equatable {
    public static let defaultMaxFrames: Int = 600
    /// 512 MiB cap on total uncompressed RGBA8 frame bitmaps.
    public static let defaultMaxUncompressedBytes: UInt64 = 512 * 1024 * 1024

    public let targetSize: CGSize
    public let targetFps: Double
    public let maxFrameCount: Int
    public let totalSeconds: Double
    public let estimatedUncompressedBytes: UInt64
    public let wasConstrainedByBudget: Bool
    /// Single rational `CMTime` duration for one output GIF frame (supports `< 1.0` fps).
    public let frameDuration: CMTime

    public var targetWidth: Int { max(1, Int(targetSize.width.rounded())) }
    public var targetHeight: Int { max(1, Int(targetSize.height.rounded())) }

    /// Exact rational output timestamp for frame `index` in `0..<maxFrameCount`.
    public func sampleCMTime(at index: Int) -> CMTime {
        guard index > 0, frameDuration.isValid, frameDuration.value > 0, frameDuration.timescale > 0 else {
            return .zero
        }
        let (ticks, overflow) = frameDuration.value.multipliedReportingOverflow(by: Int64(index))
        if overflow {
            return CMTime(seconds: totalSeconds, preferredTimescale: frameDuration.timescale)
        }
        return CMTime(value: ticks, timescale: frameDuration.timescale)
    }

    /// Output timestamp (in seconds) for frame `index` in `0..<maxFrameCount`.
    public func sampleTime(at index: Int) -> Double {
        guard index > 0 else { return 0 }
        return sampleCMTime(at: index).seconds
    }

    /// Computes the next minimum PTS (in seconds) to accept after capturing a frame at `pts`.
    /// Aligns to the next rational grid step past `pts` so VFR static gaps cannot cause
    /// subsequent high-frame-rate bursts to exhaust `maxFrameCount` and truncate the tail.
    func nextSampleTime(after pts: Double, emittedCount: Int) -> Double {
        let step = frameDuration.seconds
        guard step.isFinite, step > 0 else {
            return sampleTime(at: emittedCount + 1)
        }
        let clampedPTS = max(0, pts)
        let nextGridIndex = max(emittedCount + 1, Int(floor((clampedPTS + 1e-6) / step)) + 1)
        let gridTime = sampleTime(at: nextGridIndex)
        let minDelayStep = min(step, 0.02)
        return max(gridTime, clampedPTS + minDelayStep) - 1e-6
    }

    static func makeRationalFrameDuration(
        forTargetFps fps: Double,
        frameCount: Int,
        totalSeconds: Double
    ) -> CMTime {
        guard fps.isFinite, fps > 0 else {
            return CMTime(value: 1, timescale: 15)
        }
        let rounded = fps.rounded()
        if fps >= 1.0 && abs(fps - rounded) < 1e-6 && rounded <= 120 {
            return CMTime(value: 1, timescale: CMTimeScale(Int32(rounded)))
        }
        let timescale: CMTimeScale = 60_000
        let rawTicks = Double(timescale) / fps
        var value = max(1, Int64(rawTicks.rounded()))
        if frameCount > 1, totalSeconds.isFinite, totalSeconds > 0 {
            let lastSampleSec = (Double(value) * Double(frameCount - 1)) / Double(timescale)
            if lastSampleSec >= totalSeconds - 1e-6 {
                value = max(1, Int64(rawTicks.rounded(.down)))
            }
        }
        return CMTime(value: value, timescale: timescale)
    }

    /// Overflow-safe estimate of uncompressed RGBA8 bytes for `frameCount` frames of `width × height`.
    public static func estimatedRGBA8Bytes(width: Int, height: Int, frameCount: Int) -> UInt64 {
        guard width > 0, height > 0, frameCount > 0 else { return 0 }
        let (pixels, pOverflow) = UInt64(width).multipliedReportingOverflow(by: UInt64(height))
        if pOverflow { return .max }
        let (bytesPerFrame, bOverflow) = pixels.multipliedReportingOverflow(by: 4)
        if bOverflow { return .max }
        let (total, tOverflow) = bytesPerFrame.multipliedReportingOverflow(by: UInt64(frameCount))
        return tOverflow ? .max : total
    }

    static func qualityLimits(for quality: ExportQuality) -> (fps: Double, maxDimension: Int, maxPixelsPerFrame: UInt64) {
        switch quality {
        case .maximum: (25.0, 1920, 1920 * 1200)
        case .social: (20.0, 1080, 1080 * 1080)
        case .web: (15.0, 720, 720 * 720)
        }
    }

    public static func make(
        sourceSize: CGSize,
        quality: ExportQuality,
        totalSeconds: Double,
        maxFrames: Int = defaultMaxFrames,
        maxUncompressedBytes: UInt64 = defaultMaxUncompressedBytes
    ) -> DirectGIFExportPlan {
        let (baseFps, maxDimension, maxPixelsPerFrame) = qualityLimits(for: quality)
        let maxWidth = maxDimension
        let maxHeight = maxDimension

        let safeDuration = (totalSeconds.isFinite && totalSeconds > 0) ? totalSeconds : 0.001
        let srcW = (sourceSize.width.isFinite && abs(sourceSize.width) > 0) ? abs(Double(sourceSize.width)) : Double(maxWidth)
        let srcH = (sourceSize.height.isFinite && abs(sourceSize.height) > 0) ? abs(Double(sourceSize.height)) : Double(maxHeight)

        let scaleW = srcW > Double(maxWidth) ? Double(maxWidth) / srcW : 1.0
        let scaleH = srcH > Double(maxHeight) ? Double(maxHeight) / srcH : 1.0
        var scale = min(1.0, min(scaleW, scaleH))

        let scaledPixels = (srcW * scale) * (srcH * scale)
        if scaledPixels > Double(maxPixelsPerFrame) {
            scale *= sqrt(Double(maxPixelsPerFrame) / scaledPixels)
        }

        var dstW = max(1, min(maxWidth, Int((srcW * scale).rounded())))
        var dstH = max(1, min(maxHeight, Int((srcH * scale).rounded())))
        while UInt64(dstW).multipliedReportingOverflow(by: UInt64(dstH)).partialValue > maxPixelsPerFrame,
              (dstW > 1 || dstH > 1) {
            if dstW >= dstH && dstW > 1 {
                dstW -= 1
            } else if dstH > 1 {
                dstH -= 1
            } else {
                break
            }
        }

        let effectiveMaxFrames = max(1, maxFrames)
        let rawFramesDouble = ceil(safeDuration * baseFps)
        let rawExceedsCap = !rawFramesDouble.isFinite || rawFramesDouble > Double(effectiveMaxFrames)
        var frameCount = rawExceedsCap ? effectiveMaxFrames : max(1, Int(rawFramesDouble))
        var targetFps = rawExceedsCap ? (Double(frameCount) / safeDuration) : baseFps

        var constrainedByBudget = false
        let effectiveBudget = max(UInt64(4), maxUncompressedBytes)
        if estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget {
            constrainedByBudget = true

            // Step 1: Adaptively reduce spatial dimensions down to 0.5x of quality-capped size first.
            let budgetPerFrame = max(UInt64(4), effectiveBudget / UInt64(frameCount))
            let currentPerFrame = estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: 1)
            if currentPerFrame > budgetPerFrame {
                let desiredScale = sqrt(Double(budgetPerFrame) / Double(currentPerFrame))
                let spatialScale = max(0.5, min(1.0, desiredScale))
                dstW = max(1, Int((Double(dstW) * spatialScale).rounded(.down)))
                dstH = max(1, Int((Double(dstH) * spatialScale).rounded(.down)))
            }

            // Step 2: If still above budget, adaptively reduce frame count (and targetFps).
            if estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget {
                let perFrameAfterSpatial = max(UInt64(4), estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: 1))
                let affordableFrames = effectiveBudget / perFrameAfterSpatial
                if affordableFrames >= 1 {
                    frameCount = Int(min(UInt64(frameCount), affordableFrames))
                    targetFps = Double(frameCount) / safeDuration
                } else {
                    // Even a single frame exceeds budget: scale dimensions further to fit 1 frame.
                    frameCount = 1
                    targetFps = 1.0 / safeDuration
                    let singleScale = sqrt(Double(effectiveBudget) / Double(perFrameAfterSpatial))
                    dstW = max(1, Int((Double(dstW) * singleScale).rounded(.down)))
                    dstH = max(1, Int((Double(dstH) * singleScale).rounded(.down)))
                }
            }

            // Final defensive guarantee against rounding residue.
            while estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount) > effectiveBudget,
                  (frameCount > 1 || dstW > 1 || dstH > 1) {
                if frameCount > 1 {
                    frameCount -= 1
                    targetFps = Double(frameCount) / safeDuration
                } else if dstW >= dstH && dstW > 1 {
                    dstW -= 1
                } else if dstH > 1 {
                    dstH -= 1
                } else {
                    break
                }
            }
        }

        let estimatedBytes = estimatedRGBA8Bytes(width: dstW, height: dstH, frameCount: frameCount)
        let rationalFrameDuration = makeRationalFrameDuration(
            forTargetFps: targetFps,
            frameCount: frameCount,
            totalSeconds: safeDuration
        )
        let effectiveTargetFps = Double(rationalFrameDuration.timescale) / Double(rationalFrameDuration.value)
        return DirectGIFExportPlan(
            targetSize: CGSize(width: dstW, height: dstH),
            targetFps: effectiveTargetFps,
            maxFrameCount: frameCount,
            totalSeconds: safeDuration,
            estimatedUncompressedBytes: estimatedBytes,
            wasConstrainedByBudget: constrainedByBudget,
            frameDuration: rationalFrameDuration
        )
    }

    /// Returns a copy with even pixel dimensions (rounded down when >= 2 so it never exceeds
    /// the memory budget).
    var evenAligned: DirectGIFExportPlan {
        let evenW = targetWidth >= 2 ? (targetWidth & ~1) : targetWidth
        let evenH = targetHeight >= 2 ? (targetHeight & ~1) : targetHeight
        guard evenW != targetWidth || evenH != targetHeight else { return self }
        return DirectGIFExportPlan(
            targetSize: CGSize(width: evenW, height: evenH),
            targetFps: targetFps,
            maxFrameCount: maxFrameCount,
            totalSeconds: totalSeconds,
            estimatedUncompressedBytes: Self.estimatedRGBA8Bytes(
                width: evenW, height: evenH, frameCount: maxFrameCount
            ),
            wasConstrainedByBudget: wasConstrainedByBudget,
            frameDuration: frameDuration
        )
    }
}

/// Simplified single-pass animated GIF exporter with zero `EditorKit` dependency.
enum DirectGIFExporter {
    static func export(
        source: URL,
        quality: ExportQuality,
        destination: URL,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        let tracker = DirectExportProgressTracker(progress: progress)
        tracker.report(fraction: 0.0, forceEmit: true)

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        let asset = AVURLAsset(url: source)
        let assetDuration: CMTime
        do {
            assetDuration = try await asset.load(.duration)
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let totalSeconds = CMTimeGetSeconds(assetDuration)
        guard totalSeconds.isFinite, totalSeconds > 0 else {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let videoTracks: [AVAssetTrack]
        do {
            videoTracks = try await asset.loadTracks(withMediaType: .video)
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }
        guard let primaryTrack = videoTracks.first else {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFrameRate: Float
        do {
            (naturalSize, preferredTransform, nominalFrameRate) = try await primaryTrack.load(
                .naturalSize, .preferredTransform, .nominalFrameRate
            )
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let sourceDisplaySize = DirectExportVideoCodecSettings.orientedSize(
            naturalSize: naturalSize,
            preferredTransform: preferredTransform
        )
        let plan = DirectGIFExportPlan.make(
            sourceSize: sourceDisplaySize,
            quality: quality,
            totalSeconds: totalSeconds
        )
        tracker.report(fraction: 0.06, forceEmit: true)

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            throw DirectRecordingExportError.frameExtractionFailed
        }

        let baseOutputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ]
        let isIdentity = DirectExportVideoCodecSettings.isIdentityTransform(preferredTransform)
        let sourceFPS = (nominalFrameRate.isFinite && nominalFrameRate > 0) ? Double(nominalFrameRate) : 0
        let shouldDecimate = plan.targetFps < 1.0 || (sourceFPS > plan.targetFps + 1e-3)

        let readerOutput: AVAssetReaderOutput
        if isIdentity && !shouldDecimate {
            var trackOutputSettings = baseOutputSettings
            let srcW = Int(sourceDisplaySize.width.rounded())
            let srcH = Int(sourceDisplaySize.height.rounded())
            if plan.targetWidth < srcW || plan.targetHeight < srcH {
                trackOutputSettings[kCVPixelBufferWidthKey as String] = plan.targetWidth
                trackOutputSettings[kCVPixelBufferHeightKey as String] = plan.targetHeight
            }
            let trackOutput = AVAssetReaderTrackOutput(
                track: primaryTrack,
                outputSettings: trackOutputSettings
            )
            trackOutput.alwaysCopiesSampleData = false
            readerOutput = trackOutput
        } else {
            let videoComposition = makeOrientedVideoComposition(
                for: primaryTrack,
                naturalSize: naturalSize,
                preferredTransform: preferredTransform,
                nominalFrameRate: nominalFrameRate,
                plan: plan,
                duration: assetDuration
            )
            let compOutput = AVAssetReaderVideoCompositionOutput(
                videoTracks: [primaryTrack],
                videoSettings: baseOutputSettings
            )
            compOutput.videoComposition = videoComposition
            compOutput.alwaysCopiesSampleData = false
            readerOutput = compOutput
        }

        guard reader.canAdd(readerOutput) else {
            throw DirectRecordingExportError.frameExtractionFailed
        }
        reader.add(readerOutput)

        let staging = try DirectExportStagingFile.prepare(
            for: destination,
            fallbackExtension: "gif"
        )
        defer { staging.cleanup() }

        let readerBox = DirectExportUncheckedSendableBox(reader)
        let readerOutputBox = DirectExportUncheckedSendableBox(readerOutput)
        let stagingURL = staging.stagingURL

        do {
            try await BoundedBlockingExecutor.directExportMedia.run { flag in
                let reader = readerBox.value
                let readerOutput = readerOutputBox.value
                guard reader.startReading() else {
                    throw DirectRecordingExportError.frameExtractionFailed
                }
                defer {
                    if reader.status == .reading {
                        reader.cancelReading()
                    }
                }

                let gifWriter = try StreamingGIFWriter(
                    url: stagingURL,
                    plan: plan,
                    totalSeconds: totalSeconds
                )
                defer { gifWriter.discard() }

                var nextSampleTime: Double = 0

                while reader.status == .reading {
                    if flag.isCancelled {
                        reader.cancelReading()
                        throw DirectRecordingExportError.cancelled
                    }
                    if gifWriter.isAtFrameLimit {
                        break
                    }

                    let hasMore: Bool = autoreleasepool {
                        guard let sampleBuffer = readerOutput.copyNextSampleBuffer() else { return false }

                        let rawPTS = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
                        guard rawPTS.isFinite else { return true }
                        let pts = max(0, rawPTS)

                        if pts < nextSampleTime { return true }

                        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return true }
                        guard let accepted = gifWriter.appendPixelBuffer(pixelBuffer, at: pts) else { return true }

                        if !accepted {
                            return false
                        }
                        nextSampleTime = plan.nextSampleTime(after: pts, emittedCount: gifWriter.emittedCount)

                        tracker.reportPTS(
                            pts,
                            totalDuration: totalSeconds,
                            startFraction: 0.06,
                            endFraction: 0.96
                        )
                        return true
                    }
                    if !hasMore { break }
                }

                if flag.isCancelled {
                    reader.cancelReading()
                    throw DirectRecordingExportError.cancelled
                }
                if reader.status == .failed {
                    throw DirectRecordingExportError.frameExtractionFailed
                }
                if reader.status == .reading {
                    reader.cancelReading()
                }

                try gifWriter.finalize(cancellationFlag: flag) {
                    tracker.report(fraction: 0.98)
                }
            }
        } catch is CancellationError {
            throw DirectRecordingExportError.cancelled
        }

        if Task.isCancelled {
            throw DirectRecordingExportError.cancelled
        }

        try staging.commit()
        tracker.finish()
        return destination
    }

    // MARK: - Orientation Helper

    private static func makeOrientedVideoComposition(
        for track: AVAssetTrack,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        nominalFrameRate: Float,
        plan: DirectGIFExportPlan,
        duration: CMTime
    ) -> AVMutableVideoComposition {
        let displayRect = CGRect(origin: .zero, size: naturalSize)
            .applying(preferredTransform)
            .standardized
        let orientedWidth = max(2.0, displayRect.width)
        let orientedHeight = max(2.0, displayRect.height)
        let renderWidth = max(2, min(Int(orientedWidth.rounded()), plan.targetWidth))
        let renderHeight = max(2, min(Int(orientedHeight.rounded()), plan.targetHeight))
        let renderSize = CGSize(width: renderWidth, height: renderHeight)
        let sourceFPS = (nominalFrameRate.isFinite && nominalFrameRate > 0) ? Double(nominalFrameRate) : 30.0

        let scaleX = renderSize.width / orientedWidth
        let scaleY = renderSize.height / orientedHeight
        let finalTransform = preferredTransform
            .concatenating(CGAffineTransform(translationX: -displayRect.origin.x, y: -displayRect.origin.y))
            .concatenating(CGAffineTransform(scaleX: scaleX, y: scaleY))
        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        instruction.layerInstructions = [layerInstruction]

        let composition = AVMutableVideoComposition()
        composition.renderSize = renderSize
        if plan.targetFps < 1.0 || sourceFPS > plan.targetFps + 1e-3 {
            composition.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
            composition.frameDuration = plan.frameDuration
        } else {
            composition.frameDuration = CMTime(
                value: 1,
                timescale: CMTimeScale(max(1, Int32(sourceFPS.rounded())))
            )
        }
        composition.instructions = [instruction]
        return composition
    }
}
