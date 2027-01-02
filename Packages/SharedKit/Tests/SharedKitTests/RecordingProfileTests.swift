import Foundation
import Testing
@testable import SharedKit

@Suite("Recording profiles")
struct RecordingProfileTests {
    @Test func explicitMainCodecSupersedesAnOlderUpstreamPreferenceOnce() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("hevc", forKey: "videoExportCodec")
        defaults.set("h264", forKey: "recordingVideoCodec")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.videoExportCodec == .h264)
        settings.videoExportCodec = .hevc
        #expect(AppSettings(defaults: defaults).videoExportCodec == .hevc)
    }

    @Test func legacyRecordingCodecSeedsExportUntilAnExportPreferenceIsChosen() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("hevc", forKey: "recordingVideoCodec")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.videoExportCodec == .hevc)
        settings.videoExportCodec = .h264
        #expect(AppSettings(defaults: defaults).videoExportCodec == .h264)
    }

    @Test func settingsMigrateAndRemainIndependentWhenSwitchingFormat() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        defaults.set(true, forKey: "openEditorAfterRecording")
        settings.exportQuality = .social
        settings.recordingFPS = 60
        #expect(settings.recordingProfile(for: .mp4) == RecordingProfile(
            format: .mp4, resolution: .hd1080, fps: 60, completion: .editor
        ))
        #expect(settings.recordingProfile(for: .gif) == RecordingProfile(
            format: .gif, resolution: .gif1080, fps: 20, completion: .editor
        ))
        let video = RecordingProfile(format: .mp4, resolution: .uhd4K, fps: 24, completion: .preview)
        let gif = RecordingProfile(format: .gif, resolution: .gif720, fps: 25, completion: .save)
        settings.setRecordingProfile(video)
        settings.setRecordingProfile(gif)
        let restored = AppSettings(defaults: defaults)
        #expect(restored.recordingFormat == .gif)
        #expect(restored.recordingProfile(for: .mp4) == video)
        #expect(restored.recordingProfile(for: .gif) == gif)
        restored.exportQuality = .web
        #expect(restored.recordingProfile(for: .gif) == gif)
        #expect(restored.recordingFPS == 24)
        for fps in [15, 24, 30, 60] {
            restored.recordingFPS = fps
            #expect(restored.recordingProfile(for: .mp4).fps == fps)
            #expect(restored.recordingProfile(for: .gif) == gif)
        }
    }

    @Test func fitsLandscapePortraitAndSmallSourcesWithoutUpscaling() {
        func size(_ x: CGFloat, _ y: CGFloat) -> CGSize { CGSize(width: x, height: y) }
        #expect(RecordingResolution.original.pixelSize(for: size(1512, 982), scale: 2) == size(3024, 1964))
        #expect(RecordingResolution.hd1080.pixelSize(for: size(1512, 982), scale: 2) == size(1662, 1080))
        #expect(RecordingResolution.hd720.pixelSize(for: size(1080, 1920), scale: 1) == size(720, 1280))
        #expect(RecordingResolution.uhd4K.pixelSize(for: size(3000, 1500), scale: 2) == size(3840, 1920))
        #expect(RecordingResolution.gif1080.pixelSize(for: size(1080, 1920), scale: 2) == size(608, 1080))
        for mode in RecordingFormat.allCases {
            for resolution in mode.resolutions {
                #expect(resolution.pixelSize(for: size(320, 200), scale: 1) == size(320, 200))
                #expect(resolution.pixelSize(for: size(31.5, 28.1), scale: 1) == size(32, 30))
            }
        }
    }

    @Test func restoresPriorFormatKeysAndGlobalSaveChoice() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(24, forKey: "recordingFPS.mp4")
        defaults.set("hd720", forKey: "recordingResolution.mp4")
        defaults.set(10, forKey: "recordingFPS.gif")
        defaults.set("gif1080", forKey: "recordingResolution.gif")
        // An earlier install may have left this flag before the global save choice was made.
        defaults.set(true, forKey: "openEditorAfterRecording")
        defaults.set("save", forKey: "recordingCompletion")
        let settings = AppSettings(defaults: defaults)
        #expect(settings.recordingProfile(for: .mp4) == RecordingProfile(
            format: .mp4, resolution: .hd720, fps: 24, completion: .save
        ))
        #expect(settings.recordingProfile(for: .gif) == RecordingProfile(
            format: .gif, resolution: .gif1080, fps: 10, completion: .save
        ))
        settings.setRecordingProfile(RecordingProfile(format: .mp4, resolution: .hd720, fps: 24, completion: .editor))
        let reopened = AppSettings(defaults: defaults)
        #expect(reopened.recordingProfile(for: .mp4).completion == .editor)
        #expect(reopened.recordingProfile(for: .gif).completion == .save)
    }

    @Test func corruptAndCrossFormatPreferencesFallBackToUsableChoices() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(60, forKey: "recordingFPS.gif")
        defaults.set("hd720", forKey: "recordingResolution.gif")
        defaults.set("invalid", forKey: "recordingCompletion.gif")
        let settings = AppSettings(defaults: defaults)
        settings.exportQuality = .web
        #expect(settings.recordingProfile(for: .gif) == RecordingProfile(
            format: .gif, resolution: .gif720, fps: 15, completion: .preview
        ))
    }
}
