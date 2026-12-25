import CapsoTestSupport
import Foundation
import Testing
@testable import RecordingKit

@Suite("Interrupted recording marker")
struct InterruptedRecordingTests {
    private func makeFile(in dir: TemporaryTestDirectory, named name: String = "\(UUID().uuidString).mov") throws -> URL {
        let url = dir.url(named: name)
        try Data([0]).write(to: url)
        return url
    }

    @Test("Nothing to recover when no recording was marked")
    func emptyByDefault() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            #expect(InterruptedRecording.take(defaults: defaults) == nil)
        }
    }

    @Test("A marked recording is returned once")
    func markedFileIsReturnedOnce() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let file = try makeFile(in: dir)

                InterruptedRecording.mark(file, defaults: defaults)

                #expect(InterruptedRecording.take(defaults: defaults)?.videoURL.path == file.path)
                #expect(InterruptedRecording.take(defaults: defaults) == nil)
            }
        }
    }

    @Test("A finished recording is not recovered")
    func clearedMarkerIsIgnored() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let file = try makeFile(in: dir)

                InterruptedRecording.mark(file, defaults: defaults)
                InterruptedRecording.clear(defaults: defaults)

                #expect(InterruptedRecording.take(defaults: defaults) == nil)
            }
        }
    }

    @Test("A marked file that no longer exists is dropped")
    func missingFileIsDropped() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let missing = dir.url(named: "missing.mov")

                InterruptedRecording.mark(missing, defaults: defaults)

                #expect(InterruptedRecording.take(defaults: defaults) == nil)
                #expect(defaults.string(forKey: InterruptedRecording.key) == nil)
            }
        }
    }

    @Test("Format and recording dimensions come back with the video")
    func detailsAreRestored() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let video = try makeFile(in: dir, named: "video.mov")

                InterruptedRecording.mark(
                    video, format: .gif,
                    recordingAreaSize: CGSize(width: 1440, height: 900), defaults: defaults
                )

                let taken = try #require(InterruptedRecording.take(defaults: defaults))
                #expect(taken.format == .gif)
                #expect(taken.recordingAreaSize == CGSize(width: 1440, height: 900))
                #expect(defaults.data(forKey: InterruptedRecording.detailsKey) == nil)
            }
        }
    }

    @Test("Legacy details still decode without a format")
    func legacyDetails() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let video = try makeFile(in: dir)
                defaults.set(video.path, forKey: InterruptedRecording.key)
                defaults.set(try JSONSerialization.data(withJSONObject: [
                    "videoPath": video.path, "showsCursor": false, "recordingAreaWidth": 800, "recordingAreaHeight": 600,
                ]), forKey: InterruptedRecording.detailsKey)

                let taken = try #require(InterruptedRecording.take(defaults: defaults))
                #expect(taken.format == .video)
            }
        }
    }

    @Test("A marker from an older version still recovers the video")
    func legacyMarker() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let video = try makeFile(in: dir)
                defaults.set(video.path, forKey: "inProgressRecordingPath")

                let taken = try #require(InterruptedRecording.take(defaults: defaults))
                #expect(taken.videoURL.path == video.path)
                #expect(taken.format == .video)
                #expect(taken.recordingAreaSize == nil)
            }
        }
    }

    @Test("Details left by a different recording are not used")
    func staleDetailsAreIgnored() throws {
        try withIsolatedUserDefaults(prefix: "InterruptedRecordingTests") { defaults in
            try withTemporaryDirectory(prefix: "capso-interrupted") { dir in
                let old = try makeFile(in: dir, named: "old.mov")
                let new = try makeFile(in: dir, named: "new.mov")
                InterruptedRecording.mark(old, format: .gif, defaults: defaults)
                defaults.set(new.path, forKey: InterruptedRecording.key)

                #expect(InterruptedRecording.take(defaults: defaults)?.format == .video)
            }
        }
    }
}
