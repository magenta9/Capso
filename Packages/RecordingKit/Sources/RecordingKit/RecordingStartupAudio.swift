import CoreMedia

/// Audio can arrive on its own queue before the first video frame establishes
/// the time origin. Retain a short tail per track, even on a static screen.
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

    mutating func take() -> [CMSampleBuffer] {
        defer { self = RecordingStartupAudio() }
        return samples
    }
}
