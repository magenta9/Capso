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

    @Test("StreamingGIFWriter clears buffered payloads and rejects further appends on terminal write failure or cancellation")
    func streamingGIFWriterStopsAndClearsBuffersOnTerminalWriteFailure() async throws {
        final class FailingWriteCookie {
            var remainingHeaderWrites = 1
            let framesSubmitted = DispatchGroup()
        }
        let cookie = FailingWriteCookie()
        let cookiePtr = Unmanaged.passRetained(cookie).toOpaque()

        guard let fp = funopen(
            cookiePtr,
            nil,
            { rawCookie, _, len -> Int32 in
                guard let rawCookie else { return -1 }
                let state = Unmanaged<FailingWriteCookie>.fromOpaque(rawCookie).takeUnretainedValue()
                if state.remainingHeaderWrites > 0 {
                    state.remainingHeaderWrites -= 1
                    return len
                }
                state.framesSubmitted.wait()
                errno = ENOSPC
                return -1
            },
            nil,
            { rawCookie -> Int32 in
                if let rawCookie {
                    Unmanaged<FailingWriteCookie>.fromOpaque(rawCookie).release()
                }
                return 0
            }
        ) else {
            Unmanaged<FailingWriteCookie>.fromOpaque(cookiePtr).release()
            Issue.record("Failed to open funopen FILE*")
            return
        }

        let plan = DirectGIFExportPlan.make(
            sourceSize: CGSize(width: 64, height: 64),
            quality: .web,
            totalSeconds: 1.0,
            maxFrames: 20
        )
        // Unbuffered I/O makes the first frame write fail instead of deferring the failure to fclose.
        let writer = try StreamingGIFWriter(file: fp, plan: plan, totalSeconds: 1.0, bufferSize: 0)
        defer { writer.discard() }

        // Hold the I/O callback until a duplicate payload and a delay are queued behind the failing write.
        cookie.framesSubmitted.enter()
        do {
            defer { cookie.framesSubmitted.leave() }
            for (index, byte) in [Int32(10), 90, 90].enumerated() {
                let frame = try #require(writer.dequeueFrameBuffer())
                memset(frame.bytes, byte, frame.byteCount)
                #expect(writer.append(frame, at: Double(index) * 0.1))
            }
            #expect(writer.bufferedPayloadCount > 0)
            #expect(writer.bufferedDelayCount > 0)
        }

        // Wait briefly for encode + ioQueue to observe ENOSPC and clear ready buffers.
        let sawWriteError = try await waitUntil(timeout: .seconds(5), pollInterval: .milliseconds(5)) {
            writer.hasWriteError
        }
        #expect(sawWriteError && writer.hasWriteError, "Expected ioQueue write failure to set writeError")
        #expect(writer.bufferedPayloadCount == 0, "Expected readyPayloads to be cleared on write failure")
        #expect(writer.bufferedDelayCount == 0, "Expected readyDelays to be cleared on write failure")

        // Subsequent append (unique and duplicate) and appendPixelBuffer must immediately return false
        // without buffering additional frames.
        let f2 = try #require(writer.dequeueFrameBuffer())
        memset(f2.bytes, 180, f2.byteCount)
        #expect(writer.append(f2, at: 0.3) == false)

        let fDup = try #require(writer.dequeueFrameBuffer())
        memset(fDup.bytes, 90, fDup.byteCount)
        #expect(writer.append(fDup, at: 0.4) == false)

        let pb = try makeBGRAPixelBuffer(width: 64, height: 64)
        #expect(writer.appendPixelBuffer(pb, at: 0.5) == false)
        #expect(writer.bufferedPayloadCount == 0)
        #expect(writer.bufferedDelayCount == 0)

        #expect(throws: DirectRecordingExportError.gifCreationFailed) {
            try writer.finalize()
        }

        // Cancelled / discarded writer also immediately returns false on append & appendPixelBuffer.
        let cancelURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-fastgif-reject-\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: cancelURL) }
        let cancelledWriter = try StreamingGIFWriter(url: cancelURL, plan: plan, totalSeconds: 1.0)
        cancelledWriter.discard()
        let fAfterCancel = try #require(cancelledWriter.dequeueFrameBuffer())
        #expect(cancelledWriter.append(fAfterCancel, at: 0.0) == false)
        #expect(cancelledWriter.appendPixelBuffer(pb, at: 0.1) == false)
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
            let quadrants = try makeBGRAPixelBuffer(width: 160, height: 120) { context in
                context.translateBy(x: 0, y: 120)
                context.scaleBy(x: 1, y: -1)
                // In buffer row order: red/green above blue/white.
                for (index, color) in [TestRGBA.red, .green, .blue, .white].enumerated() {
                    context.setFillColor(color.cgColor)
                    context.fill(CGRect(x: index % 2 * 80, y: index / 2 * 60, width: 80, height: 60))
                }
            }
            let source = try await DirectExportDualAudioFixture.make(
                in: dir.url, audioTrackCount: 0, durationSeconds: 0.4,
                transform: rotated, frameBuffer: quadrants
            )
            let dest = dir.url(named: "portrait.gif")

            let outputURL = try await DirectRecordingExporter.export(
                source: source,
                options: DirectRecordingExportOptions(format: .gif, quality: .maximum, destination: dest)
            )

            let imageSource = try #require(CGImageSourceCreateWithURL(outputURL as CFURL, nil))
            #expect(CGImageSourceGetCount(imageSource) >= 2)

            let firstFrame = try #require(CGImageSourceCreateImageAtIndex(imageSource, 0, nil))
            try #require(firstFrame.width == 120 && firstFrame.height == 160)

            // A clockwise quarter turn places blue/red above white/green.
            for (index, color) in [TestRGBA.blue, .red, .white, .green].enumerated() {
                let pixel = samplePixel(firstFrame, x: index % 2 * 60 + 30, y: index / 2 * 80 + 40)
                #expect(abs(Int(pixel.r) - Int(color.r)) < 40)
                #expect(abs(Int(pixel.g) - Int(color.g)) < 40)
                #expect(abs(Int(pixel.b) - Int(color.b)) < 40)
            }
            #expect(Self.stagingEntries(in: dir.url).isEmpty)
        }
    }

    @Test("Sparse VFR frames retain the tail and total delay at a fractional GIF frame rate", .timeLimit(.minutes(1)))
    func preservesSparseTail() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-vfr") { dir in
            let duration = 41.37
            let plan = DirectGIFExportPlan.make(
                sourceSize: CGSize(width: 160, height: 120), quality: .web, totalSeconds: duration
            )
            #expect(plan.targetFps != plan.targetFps.rounded())
            let burst = (0..<30).map { 40 + Double($0) * 1001 / 30_000 }
            let source = try await makeVideoFile(
                url: dir.url(named: "sparse.mov"), duration: duration,
                frameColor: { _, time in time >= 41 ? .blue : .red },
                frameTimestamps: [0, 2.1, 20.4] + burst + [41.2]
            )
            let gif = try await DirectRecordingExporter.export(
                source: source, options: .init(format: .gif, quality: .web, destination: dir.url(named: "out.gif"))
            )
            let images = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
            let count = CGImageSourceGetCount(images)
            try #require(count >= 2 && count <= plan.maxFrameCount)
            let first = try #require(CGImageSourceCreateImageAtIndex(images, 0, nil))
            let last = try #require(CGImageSourceCreateImageAtIndex(images, count - 1, nil))
            #expect(sampleCenterRGBA(first).r > 200)
            #expect(sampleCenterRGBA(last).b > 200)
            var elapsed = 0.0
            for index in 0..<count {
                let properties = try #require(CGImageSourceCopyPropertiesAtIndex(images, index, nil) as? [CFString: Any])
                let gifInfo = try #require(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
                let delay = try #require(gifInfo[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
                if index == count - 1 { #expect(abs(elapsed - 41.2) <= 0.01) }
                elapsed += delay
            }
            #expect(abs(elapsed - duration) <= 0.01)
        }
    }

    @Test("Median-cut palette and LZW preserve a 1024-color grid through GIF decoding", .timeLimit(.minutes(1)))
    func quantizesRichPalette() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-palette") { dir in
            let grid = try makeBGRAPixelBuffer(width: 256, height: 256) { context in
                context.translateBy(x: 0, y: 256)
                context.scaleBy(x: 1, y: -1)
                for y in 0..<32 {
                    for x in 0..<32 {
                        context.setFillColor(TestRGBA(r: UInt8(x * 8), g: UInt8(y * 8), b: 96).cgColor)
                        context.fill(CGRect(x: x * 8, y: y * 8, width: 8, height: 8))
                    }
                }
            }
            let source = try await DirectExportDualAudioFixture.make(
                in: dir.url, audioTrackCount: 0, durationSeconds: 0.2,
                width: 256, height: 256, frameTimes: [0, 0.1], frameBuffer: grid
            )
            let decodedSource = try await extractFrame(from: source, at: 0)
            var sourceBins = Set<TestRGBA>()
            let gif = try await DirectRecordingExporter.export(
                source: source, options: .init(format: .gif, destination: dir.url(named: "grid.gif"))
            )
            let images = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
            let frame = try #require(CGImageSourceCreateImageAtIndex(images, 0, nil))
            try #require(frame.width == 256 && frame.height == 256)
            var colors = Set<TestRGBA>()
            var matchingCells = 0
            for y in 0..<32 {
                for x in 0..<32 {
                    let raw = samplePixel(decodedSource, x: x * 8 + 4, y: y * 8 + 4)
                    sourceBins.insert(TestRGBA(r: raw.r >> 3, g: raw.g >> 3, b: raw.b >> 3))
                    let pixel = samplePixel(frame, x: x * 8 + 4, y: y * 8 + 4)
                    colors.insert(TestRGBA(r: pixel.r, g: pixel.g, b: pixel.b))
                    if abs(Int(pixel.r) - x * 8) < 36, abs(Int(pixel.g) - y * 8) < 36,
                       abs(Int(pixel.b) - 96) < 36 {
                        matchingCells += 1
                    }
                }
            }
            #expect(sourceBins.count > 256)
            #expect((128...256).contains(colors.count))
            #expect(matchingCells > 980)
        }
    }

    @Test("A failed final write removes the staged GIF and keeps the source", .timeLimit(.minutes(1)))
    func failedCommitCleansStaging() async throws {
        try await withTemporaryDirectory(prefix: "direct-gif-failure") { dir in
            let source = try await makeVideoFile(url: dir.url(named: "source.mov"))
            let original = try Data(contentsOf: source)
            // Exceed NAME_MAX only at commit. The sibling staging directory remains writable.
            let dest = dir.url.appendingPathComponent(String(repeating: "x", count: 300) + ".gif")
            let staged = AsyncSignal()
            let folder = dir.url
            do {
                _ = try await DirectRecordingExporter.export(
                    source: source, options: .init(format: .gif, destination: dest),
                    progress: { value in
                        if value == 0.98, !Self.stagingEntries(in: folder).isEmpty { staged.signal() }
                    }
                )
                Issue.record("Expected final write to fail")
            } catch DirectRecordingExportError.exportSessionFailed { }
            #expect(staged.isSignaled)
            #expect(try Data(contentsOf: source) == original)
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
