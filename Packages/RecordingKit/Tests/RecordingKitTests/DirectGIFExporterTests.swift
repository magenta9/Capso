import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import os
import SharedKit
import Testing

@testable import RecordingKit

@Suite("DirectGIFExportPlan")
struct DirectGIFExportPlanTests {
    @Test("Enforces 512 MiB memory budget on large long clips")
    func enforcesMemoryBudgetOnLargeClip() {
        // 1920x1080 at 25 fps for 20s = 500 frames * 1920 * 1080 * 4 bytes = ~3.87 GiB >> 512 MiB.
        let plan = DirectGIFExportPlan.make(
            sourceSize: CGSize(width: 1920, height: 1080),
            quality: .maximum,
            totalSeconds: 20
        )
        #expect(plan.wasConstrainedByBudget)
        #expect(plan.estimatedUncompressedBytes <= DirectGIFExportPlan.defaultMaxUncompressedBytes)
        #expect(
            DirectGIFExportPlan.estimatedRGBA8Bytes(
                width: plan.targetWidth,
                height: plan.targetHeight,
                frameCount: plan.maxFrameCount
            ) <= DirectGIFExportPlan.defaultMaxUncompressedBytes
        )
        #expect(plan.maxFrameCount >= 1 && plan.maxFrameCount <= DirectGIFExportPlan.defaultMaxFrames)
        #expect(plan.targetWidth < 1920 && plan.targetHeight < 1080)
    }

    @Test("Caps frame count at 600 frames and computes rational <1 fps frameDuration for >600s clips")
    func capsFramesAt600AndSupportsSubOneFPSForLongClips() {
        let plan = DirectGIFExportPlan.make(
            sourceSize: CGSize(width: 640, height: 360),
            quality: .web,
            totalSeconds: 1200
        )
        #expect(plan.maxFrameCount == DirectGIFExportPlan.defaultMaxFrames)
        #expect(plan.targetFps < 1.0)
        #expect(plan.targetFps > 0.4 && plan.targetFps < 0.6)
        #expect(plan.frameDuration.isValid)
        #expect(plan.frameDuration.seconds > 1.0)
        #expect(plan.sampleCMTime(at: 0) == .zero)
        #expect(plan.sampleTime(at: 1) > 1.5)
        let lastTime = plan.sampleTime(at: plan.maxFrameCount - 1)
        #expect(lastTime > 0 && lastTime < 1200.0)
    }

    @Test("Respects quality dimension limits without unnecessary budget constraint on short small clips")
    func respectsQualityDimensionsWithoutBudgetConstraint() {
        let plan = DirectGIFExportPlan.make(
            sourceSize: CGSize(width: 960, height: 480),
            quality: .web,
            totalSeconds: 0.3
        )
        #expect(!plan.wasConstrainedByBudget)
        #expect(plan.targetWidth == 720)
        #expect(plan.targetHeight == 360)
        #expect(plan.targetFps == 15.0)
        #expect(plan.maxFrameCount == 5)
    }

    @Test("Default options initialize with maximum quality and h264 codec")
    func defaultOptionsInitializeCleanly() {
        let url = URL(fileURLWithPath: "/tmp/out.mp4")
        let options = DirectRecordingExportOptions(format: .mp4, destination: url)
        #expect(options.format == .mp4)
        #expect(options.quality == .maximum)
        #expect(options.codec == .h264)
        #expect(options.destination == url)
    }
}

@Suite("DirectGIFExporter", .serialized)
struct DirectGIFExporterTests {
    private static func stagingEntries(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        return names.filter { $0.hasPrefix(".capso-export-") }
    }

    @Test("Exports unscaled GIF preserving red RGB channel order and frame count", .timeLimit(.minutes(1)))
    func exportsUnscaledGIFWithAccurateRedColors() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-unscaled") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 160,
                height: 120,
                fps: 20,
                duration: 0.4,
                color: .red
            )
            let dest = dir.url(named: "out.gif")

            let progressLog = OSAllocatedUnfairLock(initialState: [Double]())
            let outputURL = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .gif, quality: .web, destination: dest),
                progress: { value in progressLog.withLock { $0.append(value) } }
            )

            #expect(outputURL == dest)
            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 160)
            #expect(firstFrame.height == 120)

            let pixel = sampleCenterRGBA(firstFrame)
            #expect(pixel.r > 200)
            #expect(pixel.g < 40)
            #expect(pixel.b < 40)

            let values = progressLog.withLock { $0 }
            #expect(!values.isEmpty)
            #expect(values.last == 1.0)
            for idx in 1..<values.count {
                #expect(values[idx] >= values[idx - 1])
            }
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Downscales 960x480 .web GIF to 720x360 preserving blue channel", .timeLimit(.minutes(1)))
    func exportsDownscaledGIFWithAccurateBlueColors() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-scaled") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 960,
                height: 480,
                fps: 15,
                duration: 0.3,
                color: .blue
            )
            let dest = dir.url(named: "out.gif")

            let outputURL = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .gif, quality: .web, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            #expect(CGImageSourceGetCount(imageSource) >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 720)
            #expect(firstFrame.height == 360)

            let pixel = sampleCenterRGBA(firstFrame)
            #expect(pixel.b > 200)
            #expect(pixel.r < 40)
            #expect(pixel.g < 40)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Applies preferredTransform to rotated portrait video for upright portrait GIF", .timeLimit(.minutes(1)))
    func exportsRotatedPortraitVideoAsUprightPortraitGIF() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-rotated") { dir in
            // 160x120 buffer with 90-degree rotation -> upright portrait 120x160.
            let rotated = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
            let source = try await makeVideoFile(
                url: dir.url(named: "rotated.mov"),
                width: 160,
                height: 120,
                duration: 0.4,
                color: .green,
                transform: rotated
            )
            let dest = dir.url(named: "portrait.gif")

            let outputURL = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .gif, quality: .maximum, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            #expect(CGImageSourceGetCount(imageSource) >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == 120)
            #expect(firstFrame.height == 160)

            let pixel = sampleCenterRGBA(firstFrame)
            #expect(pixel.g > 200)
            #expect(pixel.r < 40)
            #expect(pixel.b < 40)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Obeys DirectGIFExportPlan 512 MiB budget when exporting large long clip", .timeLimit(.minutes(1)))
    func obeysMemoryBudgetOnLargeClip() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-budget") { dir in
            let source = try await makeVideoFile(
                url: dir.url(named: "large.mov"),
                width: 1920,
                height: 1080,
                duration: 20,
                color: .blue,
                frameTimestamps: [0, 10, 19.5]
            )
            let expectedPlan = DirectGIFExportPlan.make(
                sourceSize: CGSize(width: 1920, height: 1080),
                quality: .maximum,
                totalSeconds: 20
            )
            #expect(expectedPlan.wasConstrainedByBudget)

            let dest = dir.url(named: "budgeted.gif")
            let outputURL = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .gif, quality: .maximum, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            let count = CGImageSourceGetCount(imageSource)
            #expect(count >= 1 && count <= expectedPlan.maxFrameCount)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            #expect(firstFrame.width == expectedPlan.targetWidth)
            #expect(firstFrame.height == expectedPlan.targetHeight)
            #expect(
                DirectGIFExportPlan.estimatedRGBA8Bytes(
                    width: firstFrame.width,
                    height: firstFrame.height,
                    frameCount: count
                ) <= DirectGIFExportPlan.defaultMaxUncompressedBytes
            )
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Handles GIF cancellation and missing source without corrupting destination or leaking staging", .timeLimit(.minutes(1)))
    func cancellationAndMissingSourcePreserveDestination() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-cancel") { dir in
            let dest = dir.url(named: "existing.gif")
            let sentinel = Data("EXISTING-GIF-BYTES".utf8)
            try sentinel.write(to: dest)

            do {
                _ = try await DirectRecordingExporter.export(
                    source: dir.url(named: "missing.mov"),
                    options: DirectRecordingExportOptions(format: .gif, quality: .web, destination: dest)
                )
                Issue.record("Expected DirectRecordingExportError.sourceFileNotFound")
            } catch let error as DirectRecordingExportError {
                #expect(error == .sourceFileNotFound)
            }
            #expect(try Data(contentsOf: dest) == sentinel)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)

            let source = try await makeVideoFile(
                url: dir.url(named: "source.mov"),
                width: 320,
                height: 240,
                duration: 0.4,
                color: .red
            )
            let cancelledTask = Task<URL, Error> {
                withUnsafeCurrentTask { $0?.cancel() }
                return try await DirectRecordingExporter.export(
                    source: source,
                    options: DirectRecordingExportOptions(format: .gif, quality: .web, destination: dest)
                )
            }
            do {
                _ = try await cancelledTask.value
                Issue.record("Expected DirectRecordingExportError.cancelled")
            } catch let error as DirectRecordingExportError {
                #expect(error == .cancelled)
            }

            #expect(try Data(contentsOf: dest) == sentinel)
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }
}
