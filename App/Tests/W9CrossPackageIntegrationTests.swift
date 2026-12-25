import AVFoundation
import RecordingKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class W9CrossPackageIntegrationTests: XCTestCase {
    func testDirectSavePreservesMicrophoneAudio() async throws {
        let source = try makeSingleTrackTaggedMicrophoneFixture(duration: 1.0)
        try await checkRecordingAudio(source: source, duration: 1.0, dualTrack: false)
    }

    func testDirectSaveMergesMicrophoneAndSystemAudio() async throws {
        let source = try makeDualTrackAudioVideoFixture(duration: 2.0)
        try await checkRecordingAudio(source: source, duration: 2.0, dualTrack: true)
    }

    private func checkRecordingAudio(source: URL, duration: TimeInterval, dualTrack: Bool) async throws {
        let suite = "RecordingAudio.\(UUID().uuidString)"
        let settings = AppSettings(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            UserDefaults.standard.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: source)
            try? FileManager.default.removeItem(at: directory)
        }
        settings.setExportLocation(directory)
        let recording = RecordingCoordinator(settings: settings)
        let result = RecordingResult(fileURL: source, duration: duration, format: .video, size: CGSize(width: 160, height: 120))
        let saved = await recording.finishRecording(result, completion: .save)
        let url = try XCTUnwrap(saved)
        let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
        let initial = try await measureMonoRMS(url: url, start: 0.1, end: 0.5)
        XCTAssertGreaterThan(initial, 0.05)
        if dualTrack {
            let combined = try await measureMonoRMS(url: url, start: 0.8, end: 1.3)
            XCTAssertGreaterThan(combined, initial * 1.2)
        }
    }

    // MARK: - Synthetic Audio+Video Fixture Helpers

    private struct SyntheticAudioTrackSpec {
        let title: String?
        let frequency: Double
        let amplitudeAtChunkStart: (TimeInterval) -> Float
    }

    private func makeSingleTrackTaggedMicrophoneFixture(duration: TimeInterval) throws -> URL {
        try makeSyntheticAudioVideoFixture(
            prefix: "capso-w9-mic-only",
            duration: duration,
            videoFillByte: 0x44,
            audioTracks: [
                SyntheticAudioTrackSpec(
                    title: "Microphone",
                    frequency: 660,
                    amplitudeAtChunkStart: { _ in 0.45 }
                )
            ]
        )
    }

    private func makeDualTrackAudioVideoFixture(duration: TimeInterval) throws -> URL {
        // Track 0 (System): continuous 440Hz tone at 0.4 amplitude across full duration.
        // Track 1 (Mic): silent 0.0..0.6s, active 880Hz speech tone 0.6..1.5s at 0.5 amplitude, silent 1.5..end.
        try makeSyntheticAudioVideoFixture(
            prefix: "capso-w9-dualaudio",
            duration: duration,
            videoFillByte: 0x55,
            audioTracks: [
                SyntheticAudioTrackSpec(
                    title: nil,
                    frequency: 440,
                    amplitudeAtChunkStart: { _ in 0.4 }
                ),
                SyntheticAudioTrackSpec(
                    title: nil,
                    frequency: 880,
                    amplitudeAtChunkStart: { ($0 >= 0.6 && $0 < 1.5) ? 0.5 : 0.0 }
                ),
            ]
        )
    }

    private func makeSyntheticAudioVideoFixture(
        prefix: String,
        duration: TimeInterval,
        videoFillByte: Int32,
        audioTracks: [SyntheticAudioTrackSpec]
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        let width = 160
        let height = 120
        let fps = 15
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(videoInput)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000,
        ]
        let audioInputs: [(input: AVAssetWriterInput, spec: SyntheticAudioTrackSpec)] = audioTracks.map { spec in
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            if let title = spec.title {
                let titleItem = AVMutableMetadataItem()
                titleItem.identifier = .commonIdentifierTitle
                titleItem.value = title as NSString
                titleItem.extendedLanguageTag = "und"
                input.metadata = [(titleItem.copy() as? AVMetadataItem) ?? titleItem]
            }
            writer.add(input)
            return (input, spec)
        }

        guard writer.startWriting() else {
            throw NSError(domain: "W9Test", code: 1)
        }
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((duration * Double(fps)).rounded())
        let sampleRate = 48_000
        let chunkFrames = 4800 // 100ms chunks
        let totalChunks = Int((duration / 0.1).rounded())

        var frameIndex = 0
        var videoFinished = totalFrames == 0
        if videoFinished { videoInput.markAsFinished() }
        var audioChunkIndices = Array(repeating: 0, count: audioInputs.count)
        var audioFinished = audioInputs.map { _ in totalChunks == 0 }
        for idx in audioInputs.indices where audioFinished[idx] {
            audioInputs[idx].input.markAsFinished()
        }

        // Interleave video and all audio tracks whenever each input is ready so
        // AVAssetWriter never deadlocks on multi-track backpressure.
        let deadline = Date().addingTimeInterval(30)
        while !videoFinished || audioFinished.contains(false) {
            guard writer.status == .writing else {
                throw writer.error ?? NSError(domain: "W9Test", code: 3)
            }
            guard Date() < deadline else {
                writer.cancelWriting()
                throw NSError(domain: "W9Test", code: 4)
            }
            var progressed = false

            if !videoFinished, videoInput.isReadyForMoreMediaData {
                var pb: CVPixelBuffer?
                CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &pb)
                if let pb {
                    CVPixelBufferLockBaseAddress(pb, [])
                    if let ptr = CVPixelBufferGetBaseAddress(pb) {
                        memset(ptr, videoFillByte, CVPixelBufferGetDataSize(pb))
                    }
                    CVPixelBufferUnlockBaseAddress(pb, [])
                    adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(frameIndex), timescale: CMTimeScale(fps)))
                }
                frameIndex += 1
                if frameIndex >= totalFrames {
                    videoInput.markAsFinished()
                    videoFinished = true
                }
                progressed = true
            }

            for idx in audioInputs.indices where !audioFinished[idx] {
                let (input, spec) = audioInputs[idx]
                if input.isReadyForMoreMediaData {
                    let chunk = audioChunkIndices[idx]
                    let chunkStart = Double(chunk) * 0.1
                    let pts = CMTime(value: CMTimeValue(chunk * chunkFrames), timescale: CMTimeScale(sampleRate))
                    if let buf = makeStereoSineBuffer(
                        frameCount: chunkFrames,
                        sampleRate: Double(sampleRate),
                        frequency: spec.frequency,
                        amplitude: spec.amplitudeAtChunkStart(chunkStart),
                        pts: pts
                    ) {
                        input.append(buf)
                    }
                    audioChunkIndices[idx] = chunk + 1
                    if audioChunkIndices[idx] >= totalChunks {
                        input.markAsFinished()
                        audioFinished[idx] = true
                    }
                    progressed = true
                }
            }

            if !progressed {
                Thread.sleep(forTimeInterval: 0.001)
            }
        }

        let group = DispatchGroup()
        group.enter()
        writer.finishWriting { group.leave() }
        group.wait()
        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "W9Test", code: 2)
        }
        return url
    }

    private func makeStereoSineBuffer(
        frameCount: Int,
        sampleRate: Double,
        frequency: Double,
        amplitude: Float,
        pts: CMTime
    ) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var formatDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        ) == noErr, let formatDesc else { return nil }

        let byteCount = frameCount * 8
        var samples = [Float](repeating: 0, count: frameCount * 2)
        if amplitude > 0 {
            for i in 0..<frameCount {
                let value = amplitude * sinf(Float(2.0 * Double.pi * frequency * Double(i) / sampleRate))
                samples[i * 2] = value
                samples[i * 2 + 1] = value
            }
        }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: nil,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        ) == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        _ = samples.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        ) == noErr else { return nil }
        return sampleBuffer
    }

    private func measureMonoRMS(url: URL, start: TimeInterval, end: TimeInterval) async throws -> Float {
        let asset = AVURLAsset(url: url)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(audioTracks.first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            end: CMTime(seconds: end, preferredTimescale: 600)
        )
        XCTAssertTrue(reader.startReading())

        var sumSq: Double = 0
        var count = 0
        while let sb = output.copyNextSampleBuffer(),
              let bb = CMSampleBufferGetDataBuffer(sb) {
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            if CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
               let ptr, length >= 4 {
                let floatCount = length / 4
                ptr.withMemoryRebound(to: Float.self, capacity: floatCount) { floats in
                    for i in 0..<floatCount {
                        let v = Double(floats[i])
                        sumSq += v * v
                    }
                    count += floatCount
                }
            }
        }
        guard count > 0 else { return 0 }
        return Float(sqrt(sumSq / Double(count)))
    }
}
