import AVFoundation

enum RecordingVideoFixture {
    enum FixtureError: Error {
        case writerSetupFailed
        case pixelBufferCreationFailed
        case writerFinishFailed(Error?)
    }

    static func make(
        frames: [(tick: Int64, shade: UInt8)] = (0..<6).map { (Int64($0), 0x44) },
        timescale: Int32 = 15,
        width: Int = 160, height: Int = 120,
        codec: AVVideoCodecType = .h264
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-recording-source-\(UUID().uuidString)")
            .appendingPathExtension("mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )

        guard writer.canAdd(input) else { throw FixtureError.writerSetupFailed }
        writer.add(input)
        guard writer.startWriting() else { throw FixtureError.writerSetupFailed }
        writer.startSession(atSourceTime: .zero)

        for (tick, shade) in frames {
            while !input.isReadyForMoreMediaData {
                Thread.sleep(forTimeInterval: 0.001)
            }
            guard let pixelBuffer = makePixelBuffer(width: width, height: height, shade: shade) else {
                throw FixtureError.pixelBufferCreationFailed
            }
            let presentationTime = CMTime(value: tick, timescale: timescale)
            guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                throw FixtureError.writerFinishFailed(writer.error)
            }
        }
        input.markAsFinished()

        let finished = DispatchGroup()
        finished.enter()
        writer.finishWriting { finished.leave() }
        finished.wait()
        guard writer.status == .completed else {
            throw FixtureError.writerFinishFailed(writer.error)
        }
        return url
    }

    private static func makePixelBuffer(width: Int, height: Int, shade: UInt8) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            nil,
            &pixelBuffer
        ) == kCVReturnSuccess, let pixelBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let address = CVPixelBufferGetBaseAddress(pixelBuffer) {
            memset(address, Int32(shade), CVPixelBufferGetDataSize(pixelBuffer))
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }
}
