// Packages/CameraKit/Tests/CameraKitTests/CameraManagerTests.swift
import AVFoundation
import CapsoTestSupport
import Foundation
import os
import Testing
@testable import CameraKit

@Suite("CameraManager")
struct CameraManagerTests {
    @Test("Cancelling while camera access is pending ignores a late grant")
    @MainActor
    func cancelledPermissionRequestDoesNotStartCapture() async throws {
        let backend = MockSessionController()
        let permission = AsyncGate()
        defer { permission.open() }
        let manager = CameraManager(
            backend: backend,
            authorizationStatus: { .notDetermined },
            requestVideoAccess: {
                await permission.waitIgnoringCancellation()
                return true
            }
        )
        manager.selectedDeviceID = "cam-1"
        let pending = Task { try await manager.requestAccessAndStart() }
        try #require(await permission.waitUntilWaiting())
        pending.cancel()
        permission.open()

        await #expect(throws: CancellationError.self) { try await pending.value }
        await flush(manager)
        #expect(!manager.isRunning)
        #expect(!manager.isSessionRunning)
        #expect(backend.snapshotEvents().isEmpty)
    }

    @Test("onSessionStartFailed fires for active generation failure and ignores stale generations")
    @MainActor
    func startFailureCallbackRespectsActiveGeneration() async throws {
        let backend = MockSessionController()
        backend.startRunningSucceeds = false
        let manager = CameraManager(backend: backend)
        var failureCount = 0
        manager.onSessionStartFailed = { failureCount += 1 }
        manager.selectedDeviceID = "cam-broken"

        try manager.start()
        await flush(manager)

        #expect(!manager.isRunning)
        #expect(!manager.isSessionRunning)
        #expect(failureCount == 1)

        // If a newer stop supersedes a failing start, the stale failure must not fire the callback.
        let enteredConfigure = AsyncSignal()
        let releaseConfigure = DispatchSemaphore(value: 0)
        var released = false
        defer { if !released { releaseConfigure.signal() } }
        backend.onConfigureHook = {
            enteredConfigure.signal()
            _ = releaseConfigure.wait(timeout: .now() + 5)
        }
        try manager.start()
        try #require(await enteredConfigure.wait(timeout: .seconds(5)))
        manager.stop()
        releaseConfigure.signal()
        released = true
        await flush(manager)

        #expect(failureCount == 1, "Stale failed start superseded by stop must not invoke onSessionStartFailed")
    }

    @Test("Explicit stop after background failure already reset desired state still rejects queued failure callback")
    @MainActor
    func queuedStartFailureIsRejectedAfterExplicitStop() async throws {
        let queue = DispatchQueue(label: "test.camera.queued-failure")
        let backend = MockSessionController()
        backend.startRunningSucceeds = false
        let manager = CameraManager(backend: backend, sessionQueue: queue)
        var failureCount = 0
        manager.onSessionStartFailed = { failureCount += 1 }
        manager.selectedDeviceID = "cam-broken"

        try manager.start()
        // Drain `sessionQueue` synchronously while holding MainActor so `reconcile` runs
        // `resetDesiredToStoppedIfCurrent` and queues the MainActor failure task BEFORE `stop()`.
        queue.sync {}

        // Explicit stop runs while desired state is already `.stopped` and failure task is still queued.
        manager.stop()

        // Let queued MainActor tasks drain: the stale failure must be rejected.
        await Task.yield()
        await Task.yield()
        #expect(failureCount == 0, "Queued failure callback must not fire after explicit stop()")
    }

    @Test("Calling stop() twice while sessionQueue is suspended still executes queued hardware teardown")
    @MainActor
    func repeatedStopWhileSessionQueueSuspendedStillStopsHardware() async throws {
        let queue = DispatchQueue(label: "test.camera.repeated-stop")
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend, sessionQueue: queue)
        manager.selectedDeviceID = "cam-1"

        try manager.start()
        await flush(manager)
        #expect(backend.isRunningSnapshot == true)

        // Suspend sessionQueue so both stop() calls run before queued teardown executes.
        let gate = DispatchSemaphore(value: 0)
        let enteredBlocker = AsyncSignal()
        var released = false
        defer { if !released { gate.signal() } }
        queue.async {
            enteredBlocker.signal()
            _ = gate.wait(timeout: .now() + 5)
        }
        try #require(await enteredBlocker.wait(timeout: .seconds(5)))

        manager.stop()
        manager.stop()

        gate.signal()
        released = true
        await flush(manager)

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false, "Second stop() must not invalidate the first stop()'s hardware teardown")
    }

    @Test("refreshDevicesAsync resolves hot-plugged camera and replaces disconnected selection")
    @MainActor
    func refreshDevicesAsyncRecoversAfterHotPlug() async {
        let camerasState = OSAllocatedUnfairLock<[CaptureDeviceDescriptor]>(initialState: [])
        let center = NotificationCenter()
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let cams = camerasState.withLock { $0 }
            return CaptureDeviceSnapshot(
                microphones: [],
                defaultMicrophoneID: nil,
                cameras: cams,
                camerasIncludingContinuity: cams
            )
        }
        let manager = CameraManager(backend: MockSessionController(), deviceCatalog: catalog)

        await manager.refreshDevicesAsync(force: true)
        #expect(manager.availableDevices.isEmpty)
        #expect(manager.selectedDeviceID == nil)

        // Hot-plug a USB camera after launch.
        camerasState.withLock {
            $0 = [CaptureDeviceDescriptor(id: "usb-cam-1", name: "USB Cam 1", isBuiltIn: false)]
        }
        await manager.refreshDevicesAsync(force: true)
        #expect(manager.selectedDeviceID == "usb-cam-1")

        // Unplug usb-cam-1 and plug usb-cam-2.
        camerasState.withLock {
            $0 = [CaptureDeviceDescriptor(id: "usb-cam-2", name: "USB Cam 2", isBuiltIn: false)]
        }
        await manager.refreshDevicesAsync(force: true)
        #expect(manager.selectedDeviceID == "usb-cam-2")
    }

    @Test("Checking permission alone never starts capture", arguments: [true, false])
    @MainActor
    func permissionOnly(granted: Bool) async throws {
        let backend = MockSessionController()
        let manager = CameraManager(
            backend: backend, authorizationStatus: { .notDetermined }, requestVideoAccess: { granted }
        )
        manager.selectedDeviceID = "cam-1"
        if granted {
            try await manager.requestAccess()
        } else {
            await #expect(throws: CameraError.permissionDenied) { try await manager.requestAccess() }
        }
        await flush(manager)
        #expect(!manager.isRunning)
        #expect(backend.snapshotEvents().isEmpty)
    }

    @Test("start and stop execute off the main thread and keep state synchronized")
    @MainActor
    func startAndStopRunOnBackgroundQueueAndSyncState() async throws {
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-1"

        #expect(manager.captureSession === backend.captureSession)
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        try manager.start()
        #expect(manager.isRunning == true)

        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", onMainThread: false),
            .startRunning(onMainThread: false),
        ])

        // Duplicate start for the same device is idempotent.
        try manager.start()
        await flush(manager)
        #expect(backend.snapshotEvents().count == 2)

        manager.stop()
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        await flush(manager)

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", onMainThread: false),
            .startRunning(onMainThread: false),
            .stopRunningAndTeardown(onMainThread: false),
        ])
    }

    @Test("stop while startRunning is blocked prevents stale start from leaving camera active")
    @MainActor
    func stopDuringInFlightStartRunningPreventsStaleStart() async throws {
        let enteredStart = AsyncSignal()
        let releaseStart = DispatchSemaphore(value: 0)
        var didReleaseStart = false
        defer { if !didReleaseStart { releaseStart.signal() } }
        let backend = MockSessionController()
        backend.onStartRunningHook = {
            enteredStart.signal()
            _ = releaseStart.wait(timeout: .now() + 5)
        }

        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-slow"

        try manager.start()
        // Wait until `sessionQueue` is blocked inside `startRunning()`.
        try #require(await enteredStart.wait(timeout: .seconds(5)))

        // Calling `stop()` on MainActor returns immediately without waiting for `startRunning()`.
        manager.stop()
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)

        // Now let the stale `startRunning()` complete.
        didReleaseStart = true
        releaseStart.signal()
        await flush(manager)

        // Stale start must NOT flip state back to running and must tear down hardware.
        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        #expect(backend.snapshotEvents().last == .stopRunningAndTeardown(onMainThread: false))
    }

    @Test("stop while configure is blocked aborts before calling startRunning")
    @MainActor
    func stopDuringInFlightConfigureSkipsStartRunning() async throws {
        let enteredConfigure = AsyncSignal()
        let releaseConfigure = DispatchSemaphore(value: 0)
        var didReleaseConfigure = false
        defer { if !didReleaseConfigure { releaseConfigure.signal() } }
        let backend = MockSessionController()
        backend.onConfigureHook = {
            enteredConfigure.signal()
            _ = releaseConfigure.wait(timeout: .now() + 5)
        }

        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-usb"

        try manager.start()
        try #require(await enteredConfigure.wait(timeout: .seconds(5)))

        manager.stop()
        didReleaseConfigure = true
        releaseConfigure.signal()

        await flush(manager)

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)
        let startCalls = backend.snapshotEvents().filter {
            if case .startRunning = $0 { return true }
            return false
        }
        #expect(startCalls.isEmpty)
    }

    @Test("rapid toggle and device switch coalesces superseded intents to latest device")
    @MainActor
    func rapidToggleCoalescesToLatestDevice() async throws {
        let queue = DispatchQueue(label: "test.camera.session.coalesce")
        let gateEntered = AsyncSignal()
        let gateRelease = DispatchSemaphore(value: 0)
        var didReleaseGate = false
        defer { if !didReleaseGate { gateRelease.signal() } }
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend, sessionQueue: queue)

        // Hold the serial queue so rapid MainActor transitions queue up ahead of execution.
        queue.async {
            gateEntered.signal()
            _ = gateRelease.wait(timeout: .now() + 5)
        }
        try #require(await gateEntered.wait(timeout: .seconds(5)))

        manager.selectedDeviceID = "cam-A"
        try manager.start()
        manager.stop()
        manager.selectedDeviceID = "cam-B"
        try manager.start()
        manager.stop()
        manager.selectedDeviceID = "cam-C"
        try manager.start()

        didReleaseGate = true
        gateRelease.signal()
        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.isRunningSnapshot == true)
        // Only the final intent ("cam-C") should touch hardware.
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-C", onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("switching selectedDeviceID while running reconfigures to the new device")
    @MainActor
    func switchingDeviceWhileRunningReconfigures() async throws {
        let backend = MockSessionController()
        let manager = CameraManager(backend: backend)

        manager.selectedDeviceID = "cam-1"
        try manager.start()
        await flush(manager)
        #expect(manager.isSessionRunning == true)

        manager.selectedDeviceID = "cam-2"
        try manager.start()
        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-1", onMainThread: false),
            .startRunning(onMainThread: false),
            .configure(deviceID: "cam-2", onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("configuration failure resets state and allows subsequent retry")
    @MainActor
    func configureFailureResetsStateAndAllowsRetry() async throws {
        let backend = MockSessionController()
        backend.configureResult = false
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-flaky"

        try manager.start()
        await flush(manager)

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.isRunningSnapshot == false)

        // Device recovers; retrying start() with the same deviceID must succeed.
        backend.configureResult = true
        try manager.start()
        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.isRunningSnapshot == true)
    }

    @Test("switching A -> B (in-flight) -> A reconfigures hardware back to A")
    @MainActor
    func switchAtoBInFlightThenBackToAReconfiguresHardwareToA() async throws {
        let enteredConfigureB = AsyncSignal()
        let releaseConfigureB = DispatchSemaphore(value: 0)
        var didReleaseConfigureB = false
        let backend = MockSessionController()
        defer {
            backend.onConfigureHook = nil
            if !didReleaseConfigureB { releaseConfigureB.signal() }
        }
        let manager = CameraManager(backend: backend)

        manager.selectedDeviceID = "cam-A"
        try manager.start()
        await flush(manager)
        #expect(manager.isSessionRunning == true)

        // Block while configuring cam-B; switch back to cam-A before cam-B returns.
        backend.onConfigureHook = {
            enteredConfigureB.signal()
            _ = releaseConfigureB.wait(timeout: .now() + 5)
        }
        manager.selectedDeviceID = "cam-B"
        try manager.start()
        try #require(await enteredConfigureB.wait(timeout: .seconds(5)))

        backend.onConfigureHook = nil
        manager.selectedDeviceID = "cam-A"
        try manager.start()
        didReleaseConfigureB = true
        releaseConfigureB.signal()

        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.activeConfiguredDeviceID == "cam-A")
        #expect(backend.snapshotEvents() == [
            .configure(deviceID: "cam-A", onMainThread: false),
            .startRunning(onMainThread: false),
            .configure(deviceID: "cam-B", onMainThread: false),
            .configure(deviceID: "cam-A", onMainThread: false),
            .startRunning(onMainThread: false),
        ])
    }

    @Test("startRunning failure tears down configured session and allows retry")
    @MainActor
    func startRunningFailureTearsDownAndAllowsRetry() async throws {
        let backend = MockSessionController()
        backend.startRunningSucceeds = false
        let manager = CameraManager(backend: backend)
        manager.selectedDeviceID = "cam-1"

        try manager.start()
        await flush(manager)

        #expect(manager.isRunning == false)
        #expect(manager.isSessionRunning == false)
        #expect(backend.activeConfiguredDeviceID == nil)
        #expect(backend.snapshotEvents().last == .stopRunningAndTeardown(onMainThread: false))

        backend.startRunningSucceeds = true
        try manager.start()
        await flush(manager)

        #expect(manager.isRunning == true)
        #expect(manager.isSessionRunning == true)
        #expect(backend.activeConfiguredDeviceID == "cam-1")
    }

    @Test("CaptureDeviceCatalog caches snapshots, preserves Continuity Camera separation, and invalidates on device changes")
    func deviceCatalogCachesAndInvalidates() async {
        let center = NotificationCenter()
        let queryCount = OSAllocatedUnfairLock(initialState: 0)
        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let count = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            let builtIn = CaptureDeviceDescriptor(id: "cam-built-in-\(count)", name: "FaceTime", isBuiltIn: true)
            let continuity = CaptureDeviceDescriptor(id: "cam-iphone-\(count)", name: "iPhone", isBuiltIn: false, isContinuityCamera: true)
            let mic = CaptureDeviceDescriptor(id: "mic-\(count)", name: "Studio Mic", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [builtIn],
                camerasIncludingContinuity: [builtIn, continuity]
            )
        }

        // First read queries provider once.
        let s1 = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 1)
        #expect(s1.cameras.count == 1)
        #expect(s1.camerasIncludingContinuity.count == 2)

        // Repeated reads reuse cached snapshot without re-querying.
        let s2 = await catalog.snapshotAsync()
        #expect(s2 == s1)
        #expect(catalog.cameras(includeContinuity: false) == s1.cameras)
        #expect(catalog.cameras(includeContinuity: true) == s1.camerasIncludingContinuity)
        #expect(queryCount.withLock { $0 } == 1)

        // Device connect notification invalidates cache -> next read refreshes.
        center.post(name: AVCaptureDevice.wasConnectedNotification, object: nil)
        let s3 = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(s3.cameras.first?.id == "cam-built-in-2")

        // Device disconnect notification also invalidates cache.
        center.post(name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        let s4 = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 3)
        #expect(s4.microphones.first?.id == "mic-3")
    }

    @Test("CaptureDeviceCatalog reflects system default microphone switch without connect/disconnect events")
    func deviceCatalogTracksDefaultMicrophoneSwitchWithoutDeviceListRefresh() async {
        let center = NotificationCenter()
        let queryCount = OSAllocatedUnfairLock(initialState: 0)
        let activeDefaultMic = OSAllocatedUnfairLock<String?>(initialState: "mic-A")

        let catalog = CaptureDeviceCatalog(
            notificationCenter: center,
            defaultMicrophoneIDProvider: { activeDefaultMic.withLock { $0 } }
        ) {
            queryCount.withLock { $0 += 1 }
            let micA = CaptureDeviceDescriptor(id: "mic-A", name: "Built-in Mic", isBuiltIn: true)
            let micB = CaptureDeviceDescriptor(id: "mic-B", name: "USB Studio Mic", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [micA, micB],
                defaultMicrophoneID: activeDefaultMic.withLock { $0 },
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        let initial = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 1)
        #expect(initial.defaultMicrophoneID == "mic-A")
        #expect(initial.microphones.map(\.id) == ["mic-A", "mic-B"])

        // Switch system default input from mic-A to mic-B without plugging/unplugging any device.
        activeDefaultMic.withLock { $0 = "mic-B" }

        let updated = await catalog.snapshotAsync()
        #expect(updated.defaultMicrophoneID == "mic-B")
        #expect(catalog.defaultMicrophoneID() == "mic-B")
        #expect(updated.microphones.map(\.id) == ["mic-A", "mic-B"])
        // Cached device list is still reused (no expensive DiscoverySession re-query).
        #expect(queryCount.withLock { $0 } == 1)
    }

    @Test("CaptureDeviceCatalog concurrent invalidate during query keeps cache dirty via generation")
    func deviceCatalogConcurrentInvalidatePreventsMarkingStaleResultClean() async throws {
        let center = NotificationCenter()
        let enteredFirstQuery = AsyncSignal()
        let releaseFirstQuery = DispatchSemaphore(value: 0)
        var didReleaseFirstQuery = false
        defer { if !didReleaseFirstQuery { releaseFirstQuery.signal() } }
        let queryCount = OSAllocatedUnfairLock(initialState: 0)

        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            let call = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            if call == 1 {
                enteredFirstQuery.signal()
                _ = releaseFirstQuery.wait(timeout: .now() + 5)
            }
            let mic = CaptureDeviceDescriptor(id: "mic-v\(call)", name: "Mic v\(call)", isBuiltIn: false)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [],
                camerasIncludingContinuity: []
            )
        }

        // Start query 1 on a background thread; it pauses mid-query.
        let firstTask = Task.detached {
            await catalog.snapshotAsync()
        }
        try #require(await enteredFirstQuery.wait(timeout: .seconds(5)))

        // While query 1 is in flight, invalidate the cache (advancing generation).
        catalog.invalidate()
        didReleaseFirstQuery = true
        releaseFirstQuery.signal()

        let firstSnapshot = await firstTask.value
        #expect(firstSnapshot.microphones.first?.id == "mic-v1")
        #expect(queryCount.withLock { $0 } == 1)

        // Because generation changed during query 1, the cache MUST remain dirty and re-query now!
        let secondSnapshot = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(secondSnapshot.microphones.first?.id == "mic-v2")

        // Without another invalidation, subsequent reads hit the clean v2 cache.
        let thirdSnapshot = await catalog.snapshotAsync()
        #expect(queryCount.withLock { $0 } == 2)
        #expect(thirdSnapshot.microphones.first?.id == "mic-v2")
    }

    @Test("CaptureDeviceCatalog snapshotAsync and prewarm run off MainActor without blocking")
    @MainActor
    func deviceCatalogSnapshotAsyncAndPrewarmRunOffMainActor() async {
        let center = NotificationCenter()
        let ranOnMainThread = OSAllocatedUnfairLock(initialState: true)
        let queryCount = OSAllocatedUnfairLock(initialState: 0)

        let catalog = CaptureDeviceCatalog(notificationCenter: center) {
            ranOnMainThread.withLock { $0 = Thread.isMainThread }
            let count = queryCount.withLock { c -> Int in
                c += 1
                return c
            }
            let cam = CaptureDeviceDescriptor(id: "cam-\(count)", name: "Cam \(count)", isBuiltIn: true)
            let mic = CaptureDeviceDescriptor(id: "mic-\(count)", name: "Mic \(count)", isBuiltIn: true)
            return CaptureDeviceSnapshot(
                microphones: [mic],
                defaultMicrophoneID: mic.id,
                cameras: [cam],
                camerasIncludingContinuity: [cam]
            )
        }

        // Before prewarm/query, cachedSnapshot() returns nil without triggering a sync query.
        #expect(catalog.cachedSnapshot() == nil)
        #expect(queryCount.withLock { $0 } == 0)

        // snapshotAsync runs discovery off MainActor.
        let asyncSnap = await catalog.snapshotAsync()
        #expect(ranOnMainThread.withLock { $0 } == false)
        #expect(queryCount.withLock { $0 } == 1)
        #expect(asyncSnap.cameras.first?.id == "cam-1")
        #expect(catalog.cachedSnapshot() == asyncSnap)

        // Invalidate and prewarm asynchronously; cachedSnapshot() still returns stale value immediately.
        catalog.invalidate()
        #expect(catalog.cachedSnapshot()?.cameras.first?.id == "cam-1")
        catalog.prewarm()
        let refreshed = await catalog.snapshotAsync()
        #expect(refreshed.cameras.first?.id == "cam-2")
        #expect(queryCount.withLock { $0 } == 2)
    }

    @Test("720p is preferred, falling back to what the camera supports")
    func preset() {
        #expect(CameraManager.preferredPreset { _ in true } == .hd1280x720)
        #expect(CameraManager.preferredPreset { $0 != .hd1280x720 } == .high)
        #expect(CameraManager.preferredPreset { _ in false } == .medium)
    }

    // MARK: - Helpers

    @MainActor
    private func flush(_ manager: CameraManager) async {
        await manager.waitForPendingOperations()
        for _ in 0..<4 {
            await Task.yield()
        }
    }
}

private final class MockSessionController: CameraSessionControlling, @unchecked Sendable {
    enum Event: Equatable, Sendable {
        case configure(deviceID: String, onMainThread: Bool)
        case startRunning(onMainThread: Bool)
        case stopRunningAndTeardown(onMainThread: Bool)
    }

    private struct State: Sendable {
        var events: [Event] = []
        var isRunning = false
        var activeConfiguredDeviceID: String?
        var configureResult = true
        var startRunningSucceeds = true
        var onConfigureHook: (@Sendable () -> Void)?
        var onStartRunningHook: (@Sendable () -> Void)?
    }

    let captureSession = AVCaptureSession()
    private let state = OSAllocatedUnfairLock(initialState: State())

    var configureResult: Bool {
        get { state.withLock { $0.configureResult } }
        set { state.withLock { $0.configureResult = newValue } }
    }

    var startRunningSucceeds: Bool {
        get { state.withLock { $0.startRunningSucceeds } }
        set { state.withLock { $0.startRunningSucceeds = newValue } }
    }

    var activeConfiguredDeviceID: String? {
        state.withLock { $0.activeConfiguredDeviceID }
    }

    var onConfigureHook: (@Sendable () -> Void)? {
        get { state.withLock { $0.onConfigureHook } }
        set { state.withLock { $0.onConfigureHook = newValue } }
    }

    var onStartRunningHook: (@Sendable () -> Void)? {
        get { state.withLock { $0.onStartRunningHook } }
        set { state.withLock { $0.onStartRunningHook = newValue } }
    }

    var isRunningOnSessionQueue: Bool {
        state.withLock { $0.isRunning }
    }

    var isRunningSnapshot: Bool {
        state.withLock { $0.isRunning }
    }

    func snapshotEvents() -> [Event] {
        state.withLock { $0.events }
    }

    func configure(deviceID: String) -> Bool {
        let onMain = Thread.isMainThread
        let hook = state.withLock { s -> (@Sendable () -> Void)? in
            s.events.append(.configure(
                deviceID: deviceID,
                onMainThread: onMain
            ))
            return s.onConfigureHook
        }
        hook?()
        let ok = state.withLock { $0.configureResult }
        if ok {
            state.withLock { $0.activeConfiguredDeviceID = deviceID }
        } else {
            state.withLock {
                $0.isRunning = false
                $0.activeConfiguredDeviceID = nil
            }
        }
        return ok
    }

    func startRunning() {
        let onMain = Thread.isMainThread
        let hook = state.withLock { s -> (@Sendable () -> Void)? in
            s.events.append(.startRunning(onMainThread: onMain))
            return s.onStartRunningHook
        }
        hook?()
        state.withLock { s in
            s.isRunning = s.startRunningSucceeds
        }
    }

    func stopRunningAndTeardown() {
        let onMain = Thread.isMainThread
        state.withLock { s in
            s.isRunning = false
            s.activeConfiguredDeviceID = nil
            s.events.append(.stopRunningAndTeardown(onMainThread: onMain))
        }
    }
}
