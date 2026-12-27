// Packages/CameraKit/Sources/CameraKit/CameraManager.swift
import Foundation
import AVFoundation
import Combine
import CoreAudio
import Observation
import os

public enum CameraClipShape: String, CaseIterable, Sendable {
    case circle
    case roundedRect
}

public enum CameraPosition: String, CaseIterable, Sendable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight
}

public enum CameraError: Error, LocalizedError {
    case permissionDenied

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Camera access is required. Grant permission in System Settings → Privacy & Security → Camera."
        }
    }
}

public struct CameraDevice: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool

    public init(id: String, name: String, isBuiltIn: Bool) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
    }

    public init(from device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.name = device.localizedName
        self.isBuiltIn = device.deviceType == .builtInWideAngleCamera
    }
}

/// Immutable, `Sendable` metadata snapshot for a discovered audio or video capture device.
public struct CaptureDeviceDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isBuiltIn: Bool
    public let isContinuityCamera: Bool

    public init(
        id: String,
        name: String,
        isBuiltIn: Bool,
        isContinuityCamera: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isContinuityCamera = isContinuityCamera
    }

    public init(from device: AVCaptureDevice) {
        self.id = device.uniqueID
        self.name = device.localizedName
        self.isBuiltIn = device.deviceType == .builtInWideAngleCamera
        self.isContinuityCamera = device.deviceType == .continuityCamera
    }

    public var asCameraDevice: CameraDevice {
        CameraDevice(id: id, name: name, isBuiltIn: isBuiltIn)
    }
}

/// Immutable snapshot of currently discovered microphones and cameras.
/// Preserves the product distinction between standard cameras (`[.builtInWideAngleCamera, .external]`)
/// and Continuity Camera devices (`[.builtInWideAngleCamera, .external, .continuityCamera]`).
public struct CaptureDeviceSnapshot: Sendable, Equatable {
    public let microphones: [CaptureDeviceDescriptor]
    public let defaultMicrophoneID: String?
    /// Standard camera list (`builtInWideAngleCamera`, `external`) matching PiP/toolbar menus.
    public let cameras: [CaptureDeviceDescriptor]
    /// Full camera list including Continuity Camera devices.
    public let camerasIncludingContinuity: [CaptureDeviceDescriptor]

    public init(
        microphones: [CaptureDeviceDescriptor],
        defaultMicrophoneID: String?,
        cameras: [CaptureDeviceDescriptor],
        camerasIncludingContinuity: [CaptureDeviceDescriptor]
    ) {
        self.microphones = microphones
        self.defaultMicrophoneID = defaultMicrophoneID
        self.cameras = cameras
        self.camerasIncludingContinuity = camerasIncludingContinuity
    }
}

protocol CaptureDeviceIdentifying {
    var uniqueID: String { get }
}

extension AVCaptureDevice: CaptureDeviceIdentifying {}

/// Shared, thread-safe capture device catalog that reuses `AVCaptureDevice.DiscoverySession`
/// instances and caches immutable device lists until invalidated by connect/disconnect or
/// default-input change events, while always resolving the live system default microphone ID.
public final class CaptureDeviceCatalog: @unchecked Sendable {
    public static let shared = CaptureDeviceCatalog()

    public enum DeviceChange: Sendable {
        case connected, disconnected
    }

    /// Kept by an unresolved selection, including while its toolbar is being rebuilt.
    public final class Connection: Sendable, Equatable {
        public let deviceID: String?

        fileprivate init(deviceID: String?) { self.deviceID = deviceID }

        public static func == (lhs: Connection, rhs: Connection) -> Bool { lhs === rhs }
    }

    private struct TrackedConnection: Sendable {
        weak var connection: Connection?
    }

    /// Delivered on the main queue after this catalog has invalidated its snapshot.
    public let deviceChanges: AnyPublisher<DeviceChange, Never>
    private let changeSubject = PassthroughSubject<DeviceChange, Never>()

    private struct CacheState: Sendable {
        var snapshot: CaptureDeviceSnapshot?
        /// Monotonically incremented on every `invalidate()`.
        var generation: UInt64 = 0
        var connections: [TrackedConnection] = []
        /// Generation at which `snapshot` was queried. Valid iff `snapshot != nil && snapshotGeneration == generation`.
        var snapshotGeneration: UInt64?
        var currentSnapshot: CaptureDeviceSnapshot? {
            snapshotGeneration == generation ? snapshot : nil
        }
        /// Cached system default microphone unique ID updated off `@MainActor` via
        /// `queryLiveDevicesOnQueue()` and the CoreAudio `kAudioHardwarePropertyDefaultInputDevice` listener.
        var cachedDefaultMicrophoneID: String?
        var hasCachedDefaultMicrophoneID = false
        /// Coalesces background `prewarm()` / hotplug dispatches onto `discoveryQueue`.
        var backgroundRefreshScheduled = false
    }

    private let discoveryQueue = DispatchQueue(label: "com.capso.camera.device-catalog", qos: .userInitiated)
    private let cacheLock = OSAllocatedUnfairLock(initialState: CacheState())
    private let notificationCenter: NotificationCenter
    private let provider: @Sendable () -> CaptureDeviceSnapshot
    private let defaultMicrophoneIDProvider: (@Sendable () -> String?)?

    // Lazily created & reused on `discoveryQueue` when using the live AVFoundation provider.
    private nonisolated(unsafe) var micDiscoverySession: AVCaptureDevice.DiscoverySession?
    private nonisolated(unsafe) var continuityCameraDiscoverySession: AVCaptureDevice.DiscoverySession?
    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var defaultInputPropertyListener: AudioObjectPropertyListenerBlock?

    public convenience init() {
        self.init(notificationCenter: .default, defaultMicrophoneIDProvider: nil, provider: nil)
    }

    internal init(
        notificationCenter: NotificationCenter = .default,
        defaultMicrophoneIDProvider: (@Sendable () -> String?)? = nil,
        provider: (@Sendable () -> CaptureDeviceSnapshot)?
    ) {
        self.notificationCenter = notificationCenter
        self.deviceChanges = changeSubject.receive(on: DispatchQueue.main).eraseToAnyPublisher()
        let liveDiscovery = (provider == nil)
        self.useLiveDiscovery = liveDiscovery
        if let provider {
            self.provider = provider
            self.defaultMicrophoneIDProvider = defaultMicrophoneIDProvider
        } else {
            self.provider = {
                CaptureDeviceSnapshot(
                    microphones: [],
                    defaultMicrophoneID: nil,
                    cameras: [],
                    camerasIncludingContinuity: []
                )
            }
            // Live discovery tracks `defaultMicrophoneID` asynchronously via CoreAudio's
            // `kAudioHardwarePropertyDefaultInputDevice` listener and `queryLiveDevicesOnQueue()`
            // so `@MainActor` callers never block on `AVCaptureDevice.default(for: .audio)`.
            self.defaultMicrophoneIDProvider = defaultMicrophoneIDProvider
        }
        installObservers(on: notificationCenter)
        if liveDiscovery {
            installDefaultInputAudioListener()
        }
    }

    private let useLiveDiscovery: Bool

    deinit {
        for token in notificationTokens {
            notificationCenter.removeObserver(token)
        }
        if let listener = defaultInputPropertyListener {
            var address = Self.defaultInputDeviceAddress
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                discoveryQueue,
                listener
            )
            defaultInputPropertyListener = nil
        }
    }

    /// Asynchronously returns the device snapshot, executing any needed `AVCaptureDevice.DiscoverySession`
    /// queries (including Continuity Camera) on `discoveryQueue` without blocking the caller or `@MainActor`.
    public func snapshotAsync(forceRefresh: Bool = false) async -> CaptureDeviceSnapshot {
        if !forceRefresh, let cached = cachedSnapshot(allowStale: false) {
            return cached
        }
        let base = await onDiscoveryQueue { self.fetchDeviceListOnQueue(forceRefresh: forceRefresh) }
        return applyDefaultMicrophone(to: base)
    }

    /// Revalidate an explicit input immediately before recording. A warm menu snapshot
    /// may predate the device's removal, even before its notification arrives.
    @MainActor
    public func isMicrophoneAvailable(_ deviceID: String) async -> Bool {
        let connection = trackConnection(to: deviceID)
        let available = await onDiscoveryQueue {
            guard self.useLiveDiscovery else {
                return self.provider().microphones.contains { $0.id == deviceID }
            }
            guard let device = AVCaptureDevice(uniqueID: deviceID) else { return false }
            return device.isConnected && device.hasMediaType(.audio)
        }
        return available && !hasDisconnected(connection)
    }

    /// Recheck the generation on the UI actor after each suspension. A hot-plug can
    /// supersede an in-flight result, in which case we share the next prewarm.
    @MainActor
    public func snapshotForSelection(forceRefresh: Bool = false) async -> CaptureDeviceSnapshot? {
        var force = forceRefresh
        while !Task.isCancelled {
            if !force, let snapshot = cachedSnapshot(allowStale: false) { return snapshot }
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            await withTaskCancellationHandler {
                await onDiscoveryQueue { [force] in
                    guard !cancelled.withLock({ $0 }) else { return }
                    _ = self.fetchDeviceListOnQueue(forceRefresh: force)
                }
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
            force = false
        }
        return nil
    }

    /// Menus can display the previous list while discovery runs. Resolving or removing
    /// a selection requires the current generation, so pass `allowStale: false` there.
    public func cachedSnapshot(allowStale: Bool = true) -> CaptureDeviceSnapshot? {
        let cached = cacheLock.withLock { allowStale ? $0.snapshot : $0.currentSnapshot }
        return cached.map(applyDefaultMicrophone)
    }

    /// Schedules an asynchronous, coalesced refresh on `discoveryQueue` if the cache is empty or dirty.
    /// Safe to call from `@MainActor` at app startup or menu open without blocking.
    public func prewarm() {
        let shouldSchedule = cacheLock.withLock { state -> Bool in
            guard state.currentSnapshot == nil, !state.backgroundRefreshScheduled else { return false }
            state.backgroundRefreshScheduled = true
            return true
        }
        guard shouldSchedule else { return }
        discoveryQueue.async { [self] in
            self.cacheLock.withLock { $0.backgroundRefreshScheduled = false }
            _ = self.fetchDeviceListOnQueue(forceRefresh: false)
        }
    }

    /// Returns the current system default microphone unique ID without blocking `@MainActor`.
    public func defaultMicrophoneID() -> String? {
        if let defaultMicrophoneIDProvider {
            return defaultMicrophoneIDProvider()
        }
        if useLiveDiscovery {
            let cached: (hasValue: Bool, value: String?) = cacheLock.withLock { state in
                (state.hasCachedDefaultMicrophoneID, state.cachedDefaultMicrophoneID)
            }
            if cached.hasValue {
                return cached.value
            }
            if Thread.isMainThread {
                prewarm()
                return nil
            }
            return discoveryQueue.sync {
                let liveDefaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
                cacheLock.withLock { state in
                    state.cachedDefaultMicrophoneID = liveDefaultMic
                    state.hasCachedDefaultMicrophoneID = true
                }
                return liveDefaultMic
            }
        }
        return cachedDeviceListSnapshot(forceRefresh: false).defaultMicrophoneID
    }

    /// Asynchronously resolves `AVCaptureDevice.default(for: .video)?.uniqueID` off `@MainActor`.
    public func defaultCameraIDAsync() async -> String? {
        guard useLiveDiscovery else {
            return (await snapshotAsync()).cameras.first?.id
        }
        return await onDiscoveryQueue { AVCaptureDevice.default(for: .video)?.uniqueID }
    }

    public func cameras(includeContinuity: Bool = false, forceRefresh: Bool = false) -> [CaptureDeviceDescriptor] {
        let current = cachedDeviceListSnapshot(forceRefresh: forceRefresh)
        return includeContinuity ? current.camerasIncludingContinuity : current.cameras
    }

    public func camerasAsync(includeContinuity: Bool = false, forceRefresh: Bool = false) async -> [CaptureDeviceDescriptor] {
        let current = await snapshotAsync(forceRefresh: forceRefresh)
        return includeContinuity ? current.camerasIncludingContinuity : current.cameras
    }

    /// Marks the cached snapshot dirty by advancing the monotonic generation so any
    /// in-flight concurrent query cannot mark the cache clean with stale results.
    public func invalidate() {
        cacheLock.withLock { $0.generation &+= 1 }
    }

    /// Track only outstanding selections. A new setup never inherits a previous disconnect.
    public func trackConnection(to deviceID: String?) -> Connection {
        let connection = Connection(deviceID: deviceID)
        cacheLock.withLock { state in
            state.connections.removeAll { $0.connection == nil }
            state.connections.append(TrackedConnection(connection: connection))
        }
        return connection
    }

    public func hasDisconnected(_ connection: Connection) -> Bool {
        cacheLock.withLock { state in
            !state.connections.contains { $0.connection === connection }
        }
    }

    private func applyDefaultMicrophone(to base: CaptureDeviceSnapshot) -> CaptureDeviceSnapshot {
        let resolvedDefaultMic: String?
        if let defaultMicrophoneIDProvider {
            resolvedDefaultMic = defaultMicrophoneIDProvider()
        } else if useLiveDiscovery {
            let cached: (hasValue: Bool, value: String?) = cacheLock.withLock { state in
                (state.hasCachedDefaultMicrophoneID, state.cachedDefaultMicrophoneID)
            }
            guard cached.hasValue else { return base }
            resolvedDefaultMic = cached.value
        } else {
            return base
        }
        guard resolvedDefaultMic != base.defaultMicrophoneID else {
            return base
        }
        return CaptureDeviceSnapshot(
            microphones: base.microphones,
            defaultMicrophoneID: resolvedDefaultMic,
            cameras: base.cameras,
            camerasIncludingContinuity: base.camerasIncludingContinuity
        )
    }

    private func cachedDeviceListSnapshot(forceRefresh: Bool) -> CaptureDeviceSnapshot {
        if !forceRefresh, let cached = cacheLock.withLock({ $0.currentSnapshot }) {
            return cached
        }

        return discoveryQueue.sync {
            fetchDeviceListOnQueue(forceRefresh: forceRefresh)
        }
    }

    private func onDiscoveryQueue<Result: Sendable>(_ work: @escaping @Sendable () -> Result) async -> Result {
        await withCheckedContinuation { continuation in
            discoveryQueue.async { continuation.resume(returning: work()) }
        }
    }

    private func fetchDeviceListOnQueue(forceRefresh: Bool) -> CaptureDeviceSnapshot {
        let check: (cached: CaptureDeviceSnapshot?, generation: UInt64) = cacheLock.withLock { state in
            if !forceRefresh, let snapshot = state.currentSnapshot {
                return (snapshot, state.generation)
            }
            return (nil, state.generation)
        }
        if let cached = check.cached {
            return cached
        }

        let queryGeneration = check.generation
        let fresh = useLiveDiscovery ? queryLiveDevicesOnQueue() : provider()
        cacheLock.withLock { state in
            guard state.generation == queryGeneration else { return }
            if useLiveDiscovery {
                state.cachedDefaultMicrophoneID = fresh.defaultMicrophoneID
                state.hasCachedDefaultMicrophoneID = true
            }
            state.snapshot = fresh
            state.snapshotGeneration = queryGeneration
        }
        return fresh
    }

    private static var defaultInputDeviceAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func installDefaultInputAudioListener() {
        var address = Self.defaultInputDeviceAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.handleDefaultInputDeviceChangedOnQueue()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            discoveryQueue,
            listener
        )
        if status == noErr {
            defaultInputPropertyListener = listener
        }
    }

    private func handleDefaultInputDeviceChangedOnQueue() {
        let liveDefaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
        cacheLock.withLock { state in
            state.cachedDefaultMicrophoneID = liveDefaultMic
            state.hasCachedDefaultMicrophoneID = true
            if let existing = state.snapshot, existing.defaultMicrophoneID != liveDefaultMic {
                state.snapshot = CaptureDeviceSnapshot(
                    microphones: existing.microphones,
                    defaultMicrophoneID: liveDefaultMic,
                    cameras: existing.cameras,
                    camerasIncludingContinuity: existing.camerasIncludingContinuity
                )
            }
        }
    }

    private func installObservers(on center: NotificationCenter) {
        let events: [(Notification.Name, DeviceChange)] = [
            (AVCaptureDevice.wasConnectedNotification, .connected),
            (AVCaptureDevice.wasDisconnectedNotification, .disconnected),
        ]
        notificationTokens = events.map { name, change in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                guard let self else { return }
                let deviceID = (notification.object as? CaptureDeviceIdentifying)?.uniqueID
                self.cacheLock.withLock { state in
                    state.generation &+= 1
                    guard change == .disconnected else { return }
                    state.connections.removeAll {
                        // An unidentified disconnect cannot safely exclude the selected device.
                        guard let trackedID = $0.connection?.deviceID, let deviceID else { return true }
                        return trackedID == deviceID
                    }
                }
                self.prewarm()
                self.changeSubject.send(change)
            }
        }
    }

    private func queryLiveDevicesOnQueue() -> CaptureDeviceSnapshot {
        if micDiscoverySession == nil {
            micDiscoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone, .external],
                mediaType: .audio,
                position: .unspecified
            )
        }
        if continuityCameraDiscoverySession == nil {
            continuityCameraDiscoverySession = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                mediaType: .video,
                position: .unspecified
            )
        }

        let mics = (micDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
        let defaultMic = AVCaptureDevice.default(for: .audio)?.uniqueID
        // Single video DiscoverySession query: standard cameras are the non-Continuity subset.
        let allCameras = (continuityCameraDiscoverySession?.devices ?? []).map(CaptureDeviceDescriptor.init(from:))
        let standardCameras = allCameras.filter { !$0.isContinuityCamera }
        return CaptureDeviceSnapshot(
            microphones: mics,
            defaultMicrophoneID: defaultMic,
            cameras: standardCameras,
            camerasIncludingContinuity: allCameras
        )
    }
}

/// Desired lifecycle state for the camera capture session, paired with a
/// monotonically increasing generation so stale work on `sessionQueue`
/// never overrides a newer start/stop/switch intent.
enum CameraDesiredState: Equatable, Sendable {
    case stopped
    case running(deviceID: String, connection: CaptureDeviceCatalog.Connection)
}

/// Internal hardware abstraction so `CameraManager` lifecycle ordering and
/// race protection can be verified deterministically in unit tests without
/// physical camera hardware.
protocol CameraSessionControlling: AnyObject, Sendable {
    var captureSession: AVCaptureSession { get }
    var isRunningOnSessionQueue: Bool { get }
    func configure(deviceID: String) -> Bool
    func startRunning()
    func stopRunningAndTeardown()
}

@MainActor
@Observable
public final class CameraManager {
    /// Logical capture state requested by callers (`true` as soon as `start()`
    /// schedules a valid device, `false` on `stop()` or startup failure).
    public private(set) var isRunning = false

    /// Hardware session state updated once `AVCaptureSession.startRunning()`
    /// completes on the background session queue.
    public private(set) var isSessionRunning = false

    public private(set) var availableDevices: [CameraDevice] = []

    public var selectedDeviceID: String?

    /// Tracks the selected camera from the permission prompt through the lifetime
    /// of PiP, including intervals when there is no recording toolbar.
    @ObservationIgnored
    public private(set) var activationConnection: CaptureDeviceCatalog.Connection?

    /// Read-only `AVCaptureSession` for zero-copy hardware preview via
    /// `AVCaptureVideoPreviewLayer(session:)`. All mutating configuration and
    /// `startRunning()`/`stopRunning()` calls run on a dedicated serial queue.
    @ObservationIgnored
    public var captureSession: AVCaptureSession {
        coordinator.captureSession
    }

    /// Invoked on the MainActor when the currently active start generation fails to reach
    /// a running `AVCaptureSession` (stale generations never fire this callback).
    @ObservationIgnored
    public var onSessionStartFailed: (@MainActor () -> Void)?

    @ObservationIgnored
    private let coordinator: CameraSessionCoordinator
    @ObservationIgnored
    public let deviceCatalog: CaptureDeviceCatalog
    private let authorizationStatus: () -> AVAuthorizationStatus
    private let requestVideoAccess: () async -> Bool

    @ObservationIgnored
    private var activeGeneration: UInt64 = 0
    @ObservationIgnored
    private var completionEpoch: UInt64 = 0
    @ObservationIgnored
    private var deviceRefreshGeneration: UInt64 = 0

    @ObservationIgnored
    private var deviceRefreshTask: Task<Void, Never>?

    public convenience init(deviceCatalog: CaptureDeviceCatalog = .shared) {
        self.init(backend: AVCaptureSessionController(), deviceCatalog: deviceCatalog)
    }

    init(
        backend: any CameraSessionControlling,
        deviceCatalog: CaptureDeviceCatalog = .shared,
        sessionQueue: DispatchQueue = DispatchQueue(
            label: "com.capso.camera.session",
            qos: .userInitiated
        ),
        authorizationStatus: @escaping () -> AVAuthorizationStatus = {
            AVCaptureDevice.authorizationStatus(for: .video)
        },
        requestVideoAccess: @escaping () async -> Bool = {
            await AVCaptureDevice.requestAccess(for: .video)
        }
    ) {
        self.deviceCatalog = deviceCatalog
        self.authorizationStatus = authorizationStatus
        self.requestVideoAccess = requestVideoAccess
        self.coordinator = CameraSessionCoordinator(
            backend: backend,
            sessionQueue: sessionQueue
        )
    }

    deinit {
        deviceRefreshTask?.cancel()
        coordinator.shutdown()
    }

    public func refreshDevices(force: Bool = false) {
        let generation = beginDeviceRefresh()
        if let cached = deviceCatalog.cachedSnapshot(allowStale: false) {
            applyDiscoveredCameras(cached.cameras)
            if !force { return }
        }
        let catalog = deviceCatalog
        deviceRefreshTask = Task { @MainActor [weak self] in
            guard let snapshot = await catalog.snapshotForSelection(forceRefresh: force),
                  let self, self.deviceRefreshGeneration == generation else { return }
            self.applyDiscoveredCameras(snapshot.cameras)
        }
    }

    public func refreshDevicesAsync(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        let generation = beginDeviceRefresh()
        guard let snapshot = await deviceCatalog.snapshotForSelection(forceRefresh: force),
              deviceRefreshGeneration == generation else { return }
        applyDiscoveredCameras(snapshot.cameras)
    }

    private func beginDeviceRefresh() -> UInt64 {
        deviceRefreshGeneration &+= 1
        deviceRefreshTask?.cancel()
        deviceRefreshTask = nil
        return deviceRefreshGeneration
    }

    private func applyDiscoveredCameras(_ discovered: [CaptureDeviceDescriptor]) {
        availableDevices = discovered.map(\.asCameraDevice)
        // Discovery may finish after the user selected a device or PiP started.
        guard activationConnection == nil else { return }
        if selectedDeviceID == nil
            || !availableDevices.contains(where: { $0.id == selectedDeviceID }) {
            selectedDeviceID = availableDevices.first?.id
        }
    }

    /// Preserve an explicit selection while camera access is pending. A caller
    /// abandoning the activation must call stop() to release the selection.
    public func selectForActivation(deviceID: String) {
        selectedDeviceID = deviceID
        if let activationConnection, activationConnection.deviceID == deviceID,
           !deviceCatalog.hasDisconnected(activationConnection) { return }
        activationConnection = deviceCatalog.trackConnection(to: deviceID)
    }

    /// An explicit choice in an authorized PiP can renew a disconnected camera.
    /// Resuming an older permission request through start() must keep its original connection.
    public func switchCamera(to deviceID: String) -> Bool {
        selectForActivation(deviceID: deviceID)
        return (try? start()) != nil && isRunning
    }

    /// Requests camera permission without starting a capture session.
    public func requestAccess() async throws {
        try Task.checkCancellation()
        switch authorizationStatus() {
        case .authorized:
            return
        case .notDetermined:
            let granted = await requestVideoAccess()
            try Task.checkCancellation()
            guard granted else { throw CameraError.permissionDenied }
        default:
            throw CameraError.permissionDenied
        }
    }

    public func requestAccessAndStart() async throws {
        try await requestAccess()
        try Task.checkCancellation()
        try start()
    }

    /// Schedules capture session configuration and startup on the dedicated
    /// serial background queue without blocking the main thread.
    public func start() throws {
        guard let deviceID = selectedDeviceID else { return }
        let connection: CaptureDeviceCatalog.Connection
        if let activationConnection, activationConnection.deviceID == deviceID {
            connection = activationConnection
        } else {
            connection = deviceCatalog.trackConnection(to: deviceID)
        }
        guard !deviceCatalog.hasDisconnected(connection) else {
            stop()
            return
        }
        let desired = CameraDesiredState.running(deviceID: deviceID, connection: connection)

        guard let generation = coordinator.commitIntent(desired) else { return }

        activeGeneration = generation
        completionEpoch &+= 1
        let startEpoch = completionEpoch
        activationConnection = connection
        isRunning = true
        isSessionRunning = false

        coordinator.enqueueReconcile(
            generation: generation,
            desired: desired
        ) { [weak self] completedGeneration, sessionRunning in
            Task { @MainActor [weak self] in
                guard let self,
                      self.activeGeneration == completedGeneration,
                      self.completionEpoch == startEpoch else { return }
                self.isSessionRunning = sessionRunning
                if !sessionRunning {
                    self.activationConnection = nil
                    self.isRunning = false
                    self.onSessionStartFailed?()
                }
            }
        }
    }

    nonisolated static func preferredPreset(
        isSupported: (AVCaptureSession.Preset) -> Bool
    ) -> AVCaptureSession.Preset {
        [.hd1280x720, .high].first(where: isSupported) ?? .medium
    }

    /// Immediately marks capture stopped and schedules hardware teardown on the
    /// dedicated serial background queue without blocking the main thread.
    public func stop() {
        activationConnection = nil
        isRunning = false
        isSessionRunning = false
        // Advance the MainActor-only completion epoch so any queued start completion
        // from before this stop is rejected without mutating hardware generation.
        completionEpoch &+= 1

        guard let generation = coordinator.commitIntent(.stopped) else { return }
        activeGeneration = generation
        coordinator.enqueueReconcile(
            generation: generation,
            desired: .stopped,
            onCompleted: nil
        )
    }

    /// Waits for all queued background session operations to finish. Used in tests.
    func waitForPendingOperations() async {
        await coordinator.waitUntilIdle()
        await Task.yield()
    }
}

private final class CameraSessionCoordinator: @unchecked Sendable {
    private struct IntentState: Sendable {
        var generation: UInt64 = 0
        var desired: CameraDesiredState = .stopped
    }

    private let backend: any CameraSessionControlling
    private let sessionQueue: DispatchQueue
    private let intentLock = OSAllocatedUnfairLock(initialState: IntentState())

    // Accessed exclusively on `sessionQueue`.
    private var activeConnection: CaptureDeviceCatalog.Connection?

    var captureSession: AVCaptureSession {
        backend.captureSession
    }

    init(backend: any CameraSessionControlling, sessionQueue: DispatchQueue) {
        self.backend = backend
        self.sessionQueue = sessionQueue
    }

    /// Records `desired` if it differs from the latest intent and returns its
    /// monotonically increasing generation, or `nil` when unchanged.
    func commitIntent(_ desired: CameraDesiredState) -> UInt64? {
        intentLock.withLock { state in
            if state.desired == desired {
                return nil
            }
            state.generation &+= 1
            state.desired = desired
            return state.generation
        }
    }

    func enqueueReconcile(
        generation: UInt64,
        desired: CameraDesiredState,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        sessionQueue.async { [self] in
            self.reconcile(
                generation: generation,
                expectedDesired: desired,
                onCompleted: onCompleted
            )
        }
    }

    func shutdown() {
        let generation: UInt64 = intentLock.withLock { state in
            state.generation &+= 1
            state.desired = .stopped
            return state.generation
        }
        sessionQueue.async { [self] in
            self.reconcile(
                generation: generation,
                expectedDesired: .stopped,
                onCompleted: nil
            )
        }
    }

    func waitUntilIdle() async {
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume()
            }
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool {
        intentLock.withLock { $0.generation == generation }
    }

    private func resetDesiredToStoppedIfCurrent(_ generation: UInt64) {
        intentLock.withLock { state in
            if state.generation == generation {
                state.desired = .stopped
            }
        }
    }

    private func reconcile(
        generation: UInt64,
        expectedDesired: CameraDesiredState,
        onCompleted: (@Sendable (_ generation: UInt64, _ isSessionRunning: Bool) -> Void)?
    ) {
        // Coalesce superseded intents without touching hardware.
        guard isCurrent(generation) else { return }

        switch expectedDesired {
        case .stopped:
            backend.stopRunningAndTeardown()
            activeConnection = nil
            guard isCurrent(generation) else { return }
            onCompleted?(generation, false)

        case let .running(deviceID, connection):
            // A reconnected USB camera can reuse its ID while the old input is still running.
            let needsConfigure = activeConnection !== connection || !backend.isRunningOnSessionQueue

            if needsConfigure {
                let configured = backend.configure(deviceID: deviceID)
                guard configured else {
                    activeConnection = nil
                    resetDesiredToStoppedIfCurrent(generation)
                    guard isCurrent(generation) else { return }
                    onCompleted?(generation, false)
                    return
                }

                // Immediately record the hardware configuration that was just committed
                // so any newer intent sees the true active device even if we bail out below.
                activeConnection = connection

                // A newer stop/switch may have arrived while opening the device input.
                guard isCurrent(generation) else {
                    if intentLock.withLock({ $0.desired }) == .stopped {
                        backend.stopRunningAndTeardown()
                        activeConnection = nil
                    }
                    return
                }

                backend.startRunning()
            }

            // A newer stop/switch may have arrived while `startRunning()` blocked.
            guard isCurrent(generation) else {
                if intentLock.withLock({ $0.desired }) == .stopped {
                    backend.stopRunningAndTeardown()
                    activeConnection = nil
                }
                return
            }

            let runningNow = backend.isRunningOnSessionQueue
            if !runningNow {
                backend.stopRunningAndTeardown()
                activeConnection = nil
                resetDesiredToStoppedIfCurrent(generation)
            }
            onCompleted?(generation, runningNow)
        }
    }
}

private final class AVCaptureSessionController: CameraSessionControlling, @unchecked Sendable {
    let captureSession = AVCaptureSession()

    var isRunningOnSessionQueue: Bool {
        captureSession.isRunning
    }

    func configure(deviceID: String) -> Bool {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else {
            stopRunningAndTeardown()
            return false
        }

        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            stopRunningAndTeardown()
            return false
        }

        var didAddInput = false
        captureSession.beginConfiguration()

        for existingInput in captureSession.inputs {
            captureSession.removeInput(existingInput)
        }
        for existingOutput in captureSession.outputs {
            captureSession.removeOutput(existingOutput)
        }

        if captureSession.canAddInput(input) {
            captureSession.addInput(input)
            didAddInput = true
            // Checked after adding the input, since support depends on the camera.
            let preset = CameraManager.preferredPreset(isSupported: captureSession.canSetSessionPreset)
            if captureSession.canSetSessionPreset(preset) {
                captureSession.sessionPreset = preset
            }
        }
        captureSession.commitConfiguration()

        if !didAddInput {
            stopRunningAndTeardown()
        }
        return didAddInput
    }

    func startRunning() {
        if !captureSession.isRunning {
            captureSession.startRunning()
        }
    }

    func stopRunningAndTeardown() {
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        guard !captureSession.inputs.isEmpty || !captureSession.outputs.isEmpty else { return }
        captureSession.beginConfiguration()
        for existingInput in captureSession.inputs {
            captureSession.removeInput(existingInput)
        }
        for existingOutput in captureSession.outputs {
            captureSession.removeOutput(existingOutput)
        }
        captureSession.commitConfiguration()
    }
}
