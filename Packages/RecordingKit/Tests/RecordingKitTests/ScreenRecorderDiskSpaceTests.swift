import CapsoTestSupport
import Testing
import Foundation
import os
@testable import RecordingKit

@Suite("ScreenRecorder disk space")
@MainActor
struct ScreenRecorderDiskSpaceTests {
    @Test("Recording preflight checks both destinations off main and keeps the smaller known capacity")
    func preflightCapacity() async {
        let export = URL(fileURLWithPath: "/Volumes/Export")
        for (exportBytes, localBytes) in [(Int64?(10), Int64?(20)), (30, 10), (nil, 10), (10, nil), (nil, nil)] {
            let checks = OSAllocatedUnfairLock(initialState: [URL]())
            let result = await DiskSpace.availableBytesForRecording(exportingTo: export) { url in
                #expect(!Thread.isMainThread)
                checks.withLock { $0.append(url) }
                return url == export ? exportBytes : localBytes
            }
            #expect(result == [exportBytes, localBytes].compactMap { $0 }.min())
            #expect(checks.withLock { $0.count } == 2)
        }
    }

    private func makeRecorder(freeBytes: Int64?) -> (
        recorder: ScreenRecorder,
        reports: () -> Int,
        checks: () -> Int
    ) {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        let providerInvocations = OSAllocatedUnfairLock(initialState: 0)
        recorder.availableDiskBytes = { _ in
            providerInvocations.withLock { $0 += 1 }
            return freeBytes
        }
        var reports = 0
        recorder.onDiskSpaceLow = { reports += 1 }
        return (recorder, { reports }, { providerInvocations.withLock { $0 } })
    }

    @Test("Enough free space never stops the recording")
    func enoughSpace() async {
        let (recorder, reports, checks) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording)
        for second in stride(from: 0.0, through: 60, by: 0.5) {
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: second)
            await recorder.waitForPendingDiskSpaceCheckForTesting()
        }
        #expect(checks() == 6)
        #expect(reports() == 0)
    }

    @Test("Low space is reported once, on the first check after the interval")
    func lowSpaceReportedOnce() async {
        let (recorder, reports, checks) = makeRecorder(freeBytes: DiskSpace.minimumToKeepRecording - 1)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval - 0.1)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 0)
        #expect(reports() == 0)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 1)
        #expect(reports() == 1)

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval * 3)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks() == 1)
        #expect(reports() == 1)
    }

    @Test("Paused recordings and unknown free space are not reported")
    func pausedOrUnknown() async {
        let (paused, pausedReports, pausedChecks) = makeRecorder(freeBytes: 0)
        paused.state = .paused
        paused.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await paused.waitForPendingDiskSpaceCheckForTesting()
        #expect(pausedChecks() == 0)
        #expect(pausedReports() == 0)

        let (unknown, unknownReports, unknownChecks) = makeRecorder(freeBytes: nil)
        unknown.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await unknown.waitForPendingDiskSpaceCheckForTesting()
        #expect(unknownChecks() == 1)
        #expect(unknownReports() == 0)
    }

    @Test("Free space of the boot volume can be read")
    func readsRealVolume() {
        let available = DiskSpace.availableBytes(at: ScreenRecorder.recordingDirectory)
        #expect((available ?? 0) > 0)
    }
    @Test("Background disk space check runs off-main and ignores stale sessions")
    func backgroundDiskSpaceCheckGuardsSessionID() async throws {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        let started = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        var didRelease = false
        defer { if !didRelease { release.signal() } }
        let ranOffMain = OSAllocatedUnfairLock(initialState: false)
        recorder.availableDiskBytes = { _ in
            ranOffMain.withLock { $0 = !Thread.isMainThread }
            started.signal()
            _ = release.wait(timeout: .now() + 2)
            return DiskSpace.minimumToKeepRecording - 1
        }
        var reports = 0
        recorder.onDiskSpaceLow = { reports += 1 }

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: ScreenRecorder.diskSpaceCheckInterval)
        // Wait for background check to start without blocking async executor.
        #expect(try await started.wait(timeout: .seconds(2)))

        // End recording before background check finishes -> stale callback must be ignored.
        recorder.state = .idle
        didRelease = true
        release.signal()
        await recorder.waitForPendingDiskSpaceCheckForTesting()

        #expect(ranOffMain.withLock { $0 })
        #expect(reports == 0)
    }

    @Test("A full export or recording volume stops the recording", arguments: [true, false])
    func eitherVolumeFull(exportVolumeIsFull: Bool) async {
        let export = URL(fileURLWithPath: "/Volumes/Export")
        let (recorder, reports, _) = makeRecorder(freeBytes: nil)
        var config = RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: false,
            captureMicrophone: false,
            showCursor: true
        )
        config.exportDirectoryURL = export
        recorder.recordingConfig = config
        recorder.availableDiskBytes = { ($0 == export) == exportVolumeIsFull ? 0 : .max }

        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(reports() == 1)
    }

    @Test("An in-flight capacity result from an old export destination cannot stop a new destination")
    func changingExportVolume() async throws {
        let (recorder, reports, _) = makeRecorder(freeBytes: nil)
        let old = URL(fileURLWithPath: "/Volumes/Old")
        let next = URL(fileURLWithPath: "/Volumes/New")
        let waiting = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let checked = OSAllocatedUnfairLock(initialState: [URL]())
        var config = RecordingConfig(
            target: .window(windowID: 1),
            profile: .init(format: .mp4, resolution: .original, fps: 30),
            captureSystemAudio: false, captureMicrophone: false, showCursor: true
        )
        config.exportDirectoryURL = old
        recorder.recordingConfig = config
        recorder.exportDirectoryForDiskChecks = { old }
        recorder.availableDiskBytes = { url in
            #expect(!Thread.isMainThread)
            checked.withLock { $0.append(url) }
            if url == old {
                waiting.signal()
                _ = release.wait(timeout: .now() + 3)
                return 0
            }
            return .max
        }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        try #require(try await waiting.wait(timeout: .seconds(2)))
        recorder.exportDirectoryForDiskChecks = { next }
        release.signal()
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checked.withLock { $0.contains(next) })
        #expect(reports() == 0)

        recorder.availableDiskBytes = { $0 == next ? 0 : .max }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 70)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(reports() == 1)
    }

    @Test("A blocked new destination cannot delay this or the next local low-space warning", arguments: [2, 3])
    func blockedDestination(lowOnLocalCheck: Int) async throws {
        let recorder = ScreenRecorder()
        let local = URL(fileURLWithPath: "/Volumes/Recording", isDirectory: true)
        let first = URL(fileURLWithPath: "/Volumes/A", isDirectory: true)
        let blocked = URL(fileURLWithPath: "/Volumes/B", isDirectory: true)
        let entered = AsyncSignal(), localChecked = AsyncSignal(), warned = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let checks = OSAllocatedUnfairLock(initialState: [URL]())
        recorder.outputFileURL = local.appendingPathComponent("take.mov")
        recorder.state = .recording
        recorder.exportDirectoryForDiskChecks = { first }
        recorder.availableDiskBytes = { url in
            #expect(!Thread.isMainThread)
            let count = checks.withLock { calls in
                calls.append(url)
                return calls.filter { $0 == local }.count
            }
            if url == blocked {
                entered.signal()
                #expect(release.wait(timeout: .now() + 5) == .success)
                return 0
            }
            if url == local, count == 2 { localChecked.signal() }
            return url == local && count >= lowOnLocalCheck ? DiskSpace.minimumToKeepRecording - 1 : .max
        }
        var reports = 0
        recorder.onDiskSpaceLow = {
            reports += 1
            warned.signal()
        }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 10)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        recorder.exportDirectoryForDiskChecks = { blocked }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 20)
        try #require(try await entered.wait(timeout: .seconds(2)))
        try #require(try await localChecked.wait(timeout: .seconds(2)))
        if lowOnLocalCheck == 3 {
            #expect(reports == 0)
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: 30)
        }
        #expect(try await warned.wait(timeout: .seconds(1)))
        #expect(checks.withLock { $0.filter { $0 == local }.count } == lowOnLocalCheck)
        release.signal()
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(reports == 1)
        #expect(checks.withLock { $0.filter { $0 == blocked }.count } == 1)
    }

    @Test("Active monitoring follows the actual output even when the preferred directory was unavailable")
    func activeOutputVolume() async {
        let (recorder, reports, _) = makeRecorder(freeBytes: nil)
        let output = URL(fileURLWithPath: "/Volumes/Temporary/recording.mov")
        recorder.outputFileURL = output
        recorder.availableDiskBytes = { url in
            #expect(!Thread.isMainThread)
            return url == output.deletingLastPathComponent() ? 0 : .max
        }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 60)
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(reports() == 1)
    }

    @Test("A blocked export check is coalesced and cannot report for a replacement session or a reselected volume",
          arguments: [false, true])
    func supersededExportCheck(newSession: Bool) async throws {
        let (recorder, reports, _) = makeRecorder(freeBytes: nil)
        let export = URL(fileURLWithPath: "/Volumes/Original", isDirectory: true)
        let other = URL(fileURLWithPath: "/Volumes/Other", isDirectory: true)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let entered = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        recorder.exportDirectoryForDiskChecks = { export }
        recorder.availableDiskBytes = { url in
            #expect(url != other)
            guard url == export else { return .max }
            let first = checks.withLock { count in
                count += 1
                return count == 1
            }
            if first {
                entered.signal()
                #expect(release.wait(timeout: .now() + 5) == .success)
                return 0
            }
            return .max
        }
        recorder.scheduleDiskSpaceCheckIfDue(elapsed: 10)
        try #require(try await entered.wait(timeout: .seconds(2)))
        if newSession {
            do {
                _ = try await recorder.stopRecording()
                Issue.record("The synthetic session has no frames")
            } catch RecordingError.noFramesCaptured {}
            recorder.state = .recording
        } else {
            recorder.exportDirectoryForDiskChecks = { other }
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: 20)
            recorder.exportDirectoryForDiskChecks = { export }
        }
        for tick in 3...100 {
            recorder.scheduleDiskSpaceCheckIfDue(elapsed: Double(tick) * ScreenRecorder.diskSpaceCheckInterval)
        }
        #expect(checks.withLock { $0 } == 1)
        release.signal()
        await recorder.waitForPendingDiskSpaceCheckForTesting()
        #expect(checks.withLock { $0 } == 2)
        #expect(reports() == 0)
    }

    @Test("A directory that doesn't exist yet uses the volume of its parent")
    func missingDirectory() throws {
        try withTemporaryDirectory(prefix: "capso-disk-missing") { dir in
            let missing = dir.url(named: "a/b")
            #expect((DiskSpace.availableBytes(at: missing) ?? 0) > 0)
        }
    }

    @Test("Recordings fall back to the temporary directory when theirs can't be created")
    func directoryFallback() throws {
        try withTemporaryDirectory(prefix: "capso-disk-fallback") { dir in
            let usable = dir.url(named: "Capso/InProgress")
            #expect(ScreenRecorder.recordingDirectory(preferred: usable) == usable)
            #expect(FileManager.default.fileExists(atPath: usable.path))

            let file = dir.url(named: "file")
            try Data().write(to: file)
            #expect(
                ScreenRecorder.recordingDirectory(preferred: file.appendingPathComponent("InProgress"))
                    == FileManager.default.temporaryDirectory
            )
        }
    }

    @Test("Only old, unchanged recording leftovers are deleted")
    func staleFiles() throws {
        try withTemporaryDirectory(prefix: "capso-stale-files") { dir in
            let old = dir.url(named: "old.mov"), new = dir.url(named: "new.mov")
            let edited = dir.url(named: "edited.mov"), unrelated = dir.url(named: "unrelated.mov")
            let past = Date(timeIntervalSinceNow: -1000)
            try withIsolatedUserDefaults(prefix: "capso-stale-files") { defaults in
                for file in [old, new, edited, unrelated] {
                    try Data([1, 2]).write(to: file)
                    if file != new {
                        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
                    }
                    if file != unrelated {
                        InterruptedRecording.mark(file, defaults: defaults)
                        try #require(InterruptedRecording.take(defaults: defaults)?.videoURL == file)
                    }
                }
                let handle = try FileHandle(forWritingTo: edited)
                try handle.write(contentsOf: Data([3, 4]))
                try handle.close()
                try FileManager.default.setAttributes([.modificationDate: past.addingTimeInterval(1)], ofItemAtPath: edited.path)
                ScreenRecorder.removeStaleRecordings(in: dir.url, before: Date(timeIntervalSinceNow: -500), defaults: defaults)
                #expect(!FileManager.default.fileExists(atPath: old.path))
                #expect(try Data(contentsOf: new) == Data([1, 2]))
                #expect(try Data(contentsOf: edited) == Data([3, 4]))
                #expect(try Data(contentsOf: unrelated) == Data([1, 2]))
                ScreenRecorder.removeStaleRecordings(in: dir.url, before: Date(timeIntervalSinceNow: 1), defaults: defaults)
                #expect(!FileManager.default.fileExists(atPath: new.path))
            }
        }
    }

    @Test("Stale file cleanup never recurses into folders or follows links")
    func staleCleanupPreservesNonRecordings() throws {
        try withTemporaryDirectory(prefix: "capso-stale-safety") { dir in
            let folder = dir.url(named: "folder.mov")
            let nested = folder.appendingPathComponent("keep.mov")
            let folderLink = dir.url(named: "linked-directory")
            let other = dir.url(named: "notes.txt")
            let link = dir.url(named: "link.mov")
            let manager = FileManager.default
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data([2]).write(to: nested)
            try manager.createSymbolicLink(at: folderLink, withDestinationURL: folder)
            try Data([1]).write(to: other)
            try manager.createSymbolicLink(at: link, withDestinationURL: other)
            try withIsolatedUserDefaults(prefix: "capso-stale-safety") { defaults in
                InterruptedRecording.mark(nested, defaults: defaults)
                try #require(InterruptedRecording.take(defaults: defaults) != nil)
                ScreenRecorder.removeStaleRecordings(in: folderLink, before: Date(timeIntervalSinceNow: 1), defaults: defaults)
                ScreenRecorder.removeStaleRecordings(in: dir.url, before: Date(timeIntervalSinceNow: 1), defaults: defaults)
            }
            #expect(manager.fileExists(atPath: folder.path))
            #expect(try Data(contentsOf: nested) == Data([2]))
            #expect(try Data(contentsOf: other) == Data([1]))
            #expect(try manager.destinationOfSymbolicLink(atPath: link.path) == other.path)
        }
    }

    @Test("Pausing and resuming report the same host time the video is cut at")
    func pauseNotifications() {
        let recorder = ScreenRecorder()
        recorder.state = .recording
        var changes: [(Bool, TimeInterval)] = []
        recorder.onPauseChanged = { changes.append(($0, $1)) }

        recorder.pause()
        recorder.pause()
        #expect(recorder.pauseTimeline.isPaused(at: changes[0].1))
        recorder.resume()

        #expect(changes.map(\.0) == [true, false])
        #expect(!recorder.pauseTimeline.isPaused(at: changes[1].1))
        #expect(abs(recorder.pauseTimeline.totalPausedDuration(upTo: .infinity) - (changes[1].1 - changes[0].1)) < 1e-6)
    }
}
