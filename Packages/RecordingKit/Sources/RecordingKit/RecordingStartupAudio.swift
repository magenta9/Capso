import AVFoundation
import CoreMedia

/// Keep only a bounded tail while waiting for the encoder to accept
/// the first image. The writer must never produce an audio-only fragment.
struct RecordingStartupAudio {
    static let maximumBuffers = 32
    static let maximumBytes = 512 * 1024
    private static let maximumSpan = CMTime(value: 1, timescale: 2)

    private(set) var samples: [CMSampleBuffer] = []
    private(set) var bytes = 0

    mutating func append(_ sample: CMSampleBuffer) {
        let pts = sample.presentationTimeStamp
        guard pts.isNumeric, let data = sample.dataBuffer else { return }
        let length = CMBlockBufferGetDataLength(data)
        guard length > 0, length <= Self.maximumBytes else { return }
        while let first = samples.first,
              samples.count >= Self.maximumBuffers ||
              bytes + length > Self.maximumBytes ||
              pts - first.presentationTimeStamp > Self.maximumSpan {
            if let data = samples.removeFirst().dataBuffer {
                bytes -= CMBlockBufferGetDataLength(data)
            }
        }
        samples.append(sample)
        bytes += length
    }

    func write(to input: AVAssetWriterInput?) {
        guard let input else { return }
        for sample in samples where input.isReadyForMoreMediaData {
            if !input.append(sample) { break }
        }
    }
}
