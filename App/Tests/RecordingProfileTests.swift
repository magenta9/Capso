import AppKit
import SharedKit
import XCTest
@testable import Capso

@MainActor
final class RecordingProfileTests: XCTestCase {
    func testRecordingUsesTheMicrophoneShownInSetupEvenWhenTheSavedDeviceIsMissing() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicDeviceID = "disconnected"
        let state = RecordingToolbarState(settings: settings, selectionSize: CGSize(width: 640, height: 480), scale: 2)
        state.micEnabled = true
        state.selectedMicID = "shown"

        let request = state.request()
        XCTAssertEqual(request.micID, "shown")
        XCTAssertEqual(settings.recordingMicDeviceID, "disconnected")
        XCTAssertNil(state.request(forceGIF: true).micID)
    }

    func testSwitchingFormatRestoresDraftAndRequestExcludesGIFDevices() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.recordingMicDeviceID = "microphone"
        let state = RecordingToolbarState(settings: settings, selectionSize: CGSize(width: 1512, height: 982), scale: 2)
        state.cameraEnabled = true
        state.selectedCameraID = "camera"
        state.micEnabled = true
        state.systemAudioEnabled = true
        state.profile.resolution = .hd1080
        state.profile.fps = 24
        state.profile.completion = .editor
        XCTAssertEqual(state.outputSize, CGSize(width: 1662, height: 1080))
        state.format = .gif
        state.profile.resolution = .gif720
        state.profile.fps = 10
        state.profile.completion = .save
        XCTAssertEqual(state.outputSize, CGSize(width: 720, height: 468))
        XCTAssertFalse(state.usesCamera)
        XCTAssertEqual(settings.recordingFormat, .mp4, "Changing a draft should not commit it")
        let gif = state.request()
        XCTAssertFalse(gif.micEnabled)
        XCTAssertNil(gif.micID)
        XCTAssertFalse(gif.cameraEnabled)
        XCTAssertNil(gif.cameraID)
        XCTAssertFalse(gif.systemAudioEnabled)
        XCTAssertEqual(settings.recordingFormat, .gif)
        state.format = .mp4
        XCTAssertTrue(state.usesCamera)
        XCTAssertEqual(state.request(forceGIF: true).profile, gif.profile)
        let video = state.request()
        XCTAssertEqual(video.profile, RecordingProfile(format: .mp4, resolution: .hd1080, fps: 24, completion: .editor))
        XCTAssertTrue(video.cameraEnabled)
        XCTAssertEqual(video.cameraID, "camera")
        XCTAssertTrue(video.systemAudioEnabled)
        XCTAssertEqual(video.micID, "microphone")
        XCTAssertEqual(settings.recordingProfile(for: .gif), gif.profile)
        XCTAssertEqual(settings.recordingProfile(for: .mp4), video.profile)
        state.profile.fps = 60
        XCTAssertEqual(video.profile.fps, 24)
    }

    func testRecordingSettingsPickerWritesOnlyTheSelectedFormat() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        let preferences = PreferencesViewModel(settings: settings, permissionManager: PermissionManager())
        preferences.recordingProfile.completion = .editor
        preferences.recordingProfile.fps = 15
        preferences.recordingFormat = .gif
        preferences.recordingProfile.completion = .save
        preferences.recordingProfile.resolution = .gif1080
        preferences.recordingProfile.fps = 10
        XCTAssertEqual(settings.recordingProfile(for: .gif), RecordingProfile(
            format: .gif, resolution: .gif1080, fps: 10, completion: .save
        ))
        preferences.recordingFormat = .mp4
        XCTAssertEqual(preferences.recordingProfile.completion, .editor)
        XCTAssertEqual(preferences.recordingProfile.fps, 15)
        XCTAssertEqual(preferences.recordingProfile.resolution, .original)
    }
}
