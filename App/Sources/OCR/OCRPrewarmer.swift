import Darwin
import Foundation
import SharedKit

@MainActor
final class OCRPrewarmer {
    static let shared = OCRPrewarmer()

    private let systemBuild: String
    private let sleep: @MainActor (Duration) async throws -> Void
    private let helper: @MainActor (OCRProcessFallback.PrewarmStage) async throws -> Void
    private var task: Task<Void, Never>?
    private var waiters: [UUID: AsyncStream<Void>.Continuation]?

    init(
        systemBuild: String = OCRPrewarmer.currentSystemBuild(),
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        helper: @escaping @MainActor (OCRProcessFallback.PrewarmStage) async throws -> Void =
            OCRProcessFallback.prewarmInFreshProcess
    ) {
        self.systemBuild = systemBuild
        self.sleep = sleep
        self.helper = helper
    }

    @discardableResult
    func start(settings: AppSettings) -> Task<Void, Never>? {
        guard task == nil, settings.ocrPrewarmSystemBuild != systemBuild else { return nil }
        waiters = [:]
        task = Task(priority: .utility) {
            for attempt in 1...3 {
                let prepared: Bool
                do {
                    prepared = try await prepareIfNeeded(settings)
                } catch {
                    releaseWaiters()
                    guard !Task.isCancelled, attempt < 3 else { return }
                    do { try await sleep(.seconds(60)) } catch { return }
                    guard !Task.isCancelled, settings.ocrPrewarmSystemBuild != systemBuild else { return }
                    waiters = [:]
                    continue
                }
                releaseWaiters()
                if prepared, !Task.isCancelled { try? await helper(.otherScripts) }
                return
            }
        }
        return task
    }

    /// A second running copy must wait for the same preparation, not race Vision
    /// or assume that merely starting the first helper means it succeeded.
    private func prepareIfNeeded(_ settings: AppSettings) async throws -> Bool {
        let name = Bundle.main.bundleIdentifier ?? "Capso"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).ocr-prewarm.lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let deadline = ContinuousClock.now + .seconds(OCRProcessFallback.prewarmTimeout)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard ContinuousClock.now < deadline else { throw OCRProcessFallbackError.helperTimedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard settings.ocrPrewarmSystemBuild != systemBuild else { return false }
        try await PerformanceSignpost.withAsyncInterval(.coldStart, name: "Launch.DeferredOCRPrewarm") {
            try await helper(.primary)
        }
        try Task.checkCancellation()
        settings.ocrPrewarmSystemBuild = systemBuild
        return true
    }

    /// Each request owns its stream so cancelling one cannot wake or cancel another.
    func waitForHelper() async throws {
        try Task.checkCancellation()
        if task?.isCancelled == true { throw CancellationError() }
        guard waiters != nil else { return }
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        waiters?[id] = continuation
        defer { waiters?[id] = nil }
        for await _ in stream {}
        try Task.checkCancellation()
        if task?.isCancelled == true { throw CancellationError() }
    }

    func stop() {
        task?.cancel()
        releaseWaiters()
    }

    private func releaseWaiters() {
        guard let pending = waiters else { return }
        waiters = nil
        for waiter in pending.values { waiter.finish() }
    }

    private static func currentSystemBuild() -> String {
        var buffer = [UInt8](repeating: 0, count: 256)
        var size = buffer.count
        guard sysctlbyname("kern.osversion", &buffer, &size, nil, 0) == 0 else {
            return ProcessInfo.processInfo.operatingSystemVersionString
        }
        return String(decoding: buffer.prefix(size).dropLast(), as: UTF8.self)
    }
}
