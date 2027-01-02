import AVFoundation
import EditorKit
import ExportKit
import MediaToolbox

/// A track tap cannot limit the sum of several tracks. Keep the original video
/// and play the exporter's stereo mix on the same source timeline.
@MainActor
struct MixedAudioPreview {
    let audio: NormalizedAudioPreview
    let item: AVPlayerItem

    init(project: RecordingProject, gain: Float) async throws {
        let url = project.sourceVideoURL
        let audio = try await NormalizedAudioPreview.render(source: url, mix: project.audioTracks, gain: gain)
        let source = AVURLAsset(url: url)
        let mixed = AVURLAsset(url: audio.url)
        let composition = AVMutableComposition()
        let duration = try await source.load(.duration)
        let range = CMTimeRange(start: .zero, duration: duration)
        guard let videoTrack = try await source.loadTracks(withMediaType: .video).first,
              let audioTrack = try await mixed.loadTracks(withMediaType: .audio).first,
              let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let sound = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileReadCorruptFile) }
        picture.preferredTransform = try await videoTrack.load(.preferredTransform)
        for (input, output) in [(videoTrack, picture), (audioTrack, sound)] {
            let part = try await input.load(.timeRange).intersection(range)
            try output.insertTimeRange(part, of: input, at: part.start)
        }
        self.audio = audio
        self.item = AVPlayerItem(asset: composition)
        item.audioTimePitchAlgorithm = .spectral
    }
}

/// Applies gain and limiting while the player plays, the same way the export does. A mix's own
/// volume can only go up to 1.
enum AudioGainTap {
    private final class TapContext {
        let gain: Float
        /// Written in `prepare` and read in `process`, which never overlap.
        var isFloat32 = false

        init(gain: Float) { self.gain = gain }
    }

    static func makeTap(gain: Float) -> MTAudioProcessingTap? {
        // Balanced by `finalize`.
        let context = Unmanaged.passRetained(TapContext(gain: gain))
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: context.toOpaque(),
            init: { _, clientInfo, storage in storage.pointee = clientInfo },
            finalize: { tap in
                Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, processingFormat in
                let format = processingFormat.pointee
                AudioGainTap.context(of: tap).isFloat32 = format.mFormatID == kAudioFormatLinearPCM
                    && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
                    && format.mBitsPerChannel == 32
            },
            unprepare: nil,
            process: { tap, frameCount, _, bufferList, frameCountOut, flagsOut in
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, frameCount, bufferList, flagsOut, nil, frameCountOut
                )
                let context = AudioGainTap.context(of: tap)
                guard status == noErr, context.isFloat32 else { return }
                for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
                    AudioGainLimiter.processBuffer(UnsafeMutableBufferPointer<Float>(buffer), gain: context.gain)
                }
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap
        )
        guard status == noErr, let tap else {
            // `init` never ran, so neither will `finalize`.
            context.release()
            return nil
        }
        return tap
    }

    private static func context(of tap: MTAudioProcessingTap) -> TapContext {
        Unmanaged<TapContext>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
    }
}
