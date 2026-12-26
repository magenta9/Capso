// App/Sources/Recording/RecordingDeliverySession.swift
import CryptoKit
import Darwin
import Foundation
import os
import RecordingKit
import SharedKit

// MARK: - Bounded Background File I/O Executor

private enum RecordingFileIOExecutor {
    private static let queue = DispatchQueue(
        label: "com.capso.recording.file-io",
        qos: .userInitiated
    )

    static func run<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - Recording File Identity Verification

struct RecordingFileIdentity: Equatable, Sendable {
    let deviceID: dev_t
    let inode: ino_t
    let fileSize: Int64
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    nonisolated static func of(_ url: URL) -> RecordingFileIdentity? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return RecordingFileIdentity(
            deviceID: info.st_dev,
            inode: info.st_ino,
            fileSize: Int64(info.st_size),
            modifiedSeconds: info.st_mtimespec.tv_sec,
            modifiedNanoseconds: info.st_mtimespec.tv_nsec,
            changedSeconds: info.st_ctimespec.tv_sec,
            changedNanoseconds: info.st_ctimespec.tv_nsec
        )
    }

    nonisolated static func hasNonEmptyRegularFile(at url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG else {
            return false
        }
        return info.st_size > 0
    }
}

struct RecordingFileVersion: Equatable, Sendable {
    let identity: RecordingFileIdentity
    let contentSHA256: Data

    nonisolated static func captureAsync(of url: URL) async -> RecordingFileVersion? {
        guard let before = RecordingFileIdentity.of(url),
              let digest = try? await RecordingDeliverySession.computeContentSHA256Async(of: url),
              let after = RecordingFileIdentity.of(url),
              before == after else {
            return nil
        }
        return RecordingFileVersion(identity: before, contentSHA256: digest)
    }
}

// MARK: - Single-Flight Recording Delivery Session

@MainActor
final class RecordingDeliverySession {
    struct ExportKey: Hashable, Sendable {
        let format: DirectRecordingExportFormat
        let quality: ExportQuality
        let codec: VideoCodec
    }

    typealias ArtifactExporter = @Sendable (URL, DirectRecordingExportOptions, (@Sendable (Double) -> Void)?) async throws -> URL
    typealias ArtifactCopier = @Sendable (URL, URL) async throws -> Void

    private final class ProgressMulticaster: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock<[UUID: @Sendable (Double) -> Void]>(initialState: [:])

        @discardableResult
        func add(_ observer: @escaping @Sendable (Double) -> Void) -> UUID {
            let id = UUID()
            lock.withLock { $0[id] = observer }
            return id
        }

        func remove(_ id: UUID) {
            lock.withLock { $0[id] = nil }
        }

        func broadcast(_ value: Double) {
            let observers = lock.withLock { Array($0.values) }
            for observer in observers {
                observer(value)
            }
        }
    }

    private struct InFlightEntry {
        let task: Task<CompletedArtifact, Error>
        let progress: ProgressMulticaster
        let sourceVersion: RecordingFileVersion
    }

    private struct CompletedArtifact: Sendable {
        let url: URL
        let sourceVersion: RecordingFileVersion
        let artifactIdentity: RecordingFileIdentity
        let contentSHA256: Data
    }

    private let sourceURL: URL
    private var sourceVersion: RecordingFileVersion?
    private let exporter: ArtifactExporter
    private let fileCopier: ArtifactCopier
    private let stagingDirectory: URL
    private var inFlightTasks: [ExportKey: InFlightEntry] = [:]
    private var completedArtifacts: [ExportKey: CompletedArtifact] = [:]
    private var isInvalidated = false
    private var activeLeaseCount = 0
    private var pendingCleanupTasks: [Task<CompletedArtifact, Error>] = []
    private var stagingCleanupTask: Task<Void, Never>?
    private nonisolated(unsafe) var stagingCleanupStarted = false

    var stagingDirectoryForTesting: URL { stagingDirectory }
    var stagingCleanupTaskForTesting: Task<Void, Never>? { stagingCleanupTask }

    init(
        sourceURL: URL,
        sourceVersion: RecordingFileVersion? = nil,
        exporter: @escaping ArtifactExporter,
        fileCopier: @escaping ArtifactCopier = { source, destination in
            try await RecordingDeliverySession.cloneOrCopyItemAsync(from: source, to: destination)
        }
    ) {
        self.sourceURL = sourceURL
        self.sourceVersion = sourceVersion
        self.exporter = exporter
        self.fileCopier = fileCopier
        self.stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("capso-delivery-\(UUID().uuidString)", isDirectory: true)
    }

    deinit {
        if !stagingCleanupStarted {
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
    }

    /// Exports/reuses the shared artifact for `(format, quality, codec)` and clones/copies it
    /// to `destination` on the background file I/O executor while keeping the staging directory
    /// lease alive across the entire copy. Returns the verified SHA-256 content digest and the
    /// exact source file version that produced the exported artifact.
    @discardableResult
    func materializeSharedArtifact(
        format: RecordingKit.RecordingFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec,
        to destination: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> (contentSHA256: Data, sourceVersion: RecordingFileVersion) {
        guard !isInvalidated else { throw CancellationError() }
        activeLeaseCount += 1
        defer {
            activeLeaseCount -= 1
            scheduleStagingDirectoryRemovalIfReady()
        }
        let exportFormat: DirectRecordingExportFormat = format == .gif ? .gif : .mp4
        let key = ExportKey(format: exportFormat, quality: quality, codec: codec)
        let completed = try await sharedArtifact(
            format: format,
            quality: quality,
            codec: codec,
            progress: progress
        )
        let evictIfMatching = {
            if self.completedArtifacts[key]?.url == completed.url {
                self.completedArtifacts[key] = nil
            }
        }
        guard RecordingFileIdentity.of(completed.url) == completed.artifactIdentity,
              completed.artifactIdentity.fileSize > 0 else {
            evictIfMatching()
            throw CocoaError(.fileReadNoSuchFile)
        }
        try await fileCopier(completed.url, destination)
        guard RecordingFileIdentity.of(completed.url) == completed.artifactIdentity,
              let copiedIdentity = RecordingFileIdentity.of(destination),
              copiedIdentity.fileSize == completed.artifactIdentity.fileSize,
              copiedIdentity.fileSize > 0 else {
            evictIfMatching()
            try? FileManager.default.removeItem(at: destination)
            throw CocoaError(.fileWriteUnknown)
        }
        let copiedDigest: Data
        do {
            copiedDigest = try await Self.computeContentSHA256Async(of: destination)
        } catch {
            evictIfMatching()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        guard copiedDigest == completed.contentSHA256,
              RecordingFileIdentity.of(destination) == copiedIdentity else {
            evictIfMatching()
            try? FileManager.default.removeItem(at: destination)
            throw CocoaError(.fileWriteUnknown)
        }
        return (contentSHA256: copiedDigest, sourceVersion: completed.sourceVersion)
    }

    /// Single-flight export for `(format, quality, codec)`. Concurrent callers await the
    /// same task and receive multicast progress updates; subsequent callers reuse the
    /// immutable staged artifact only when the source file's identity still matches;
    /// failures clear the slot so retries can run cleanly.
    func sharedArtifactURL(
        format: RecordingKit.RecordingFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        try await sharedArtifact(
            format: format,
            quality: quality,
            codec: codec,
            progress: progress
        ).url
    }

    private func sharedArtifact(
        format: RecordingKit.RecordingFormat,
        quality: ExportQuality = .maximum,
        codec: VideoCodec,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> CompletedArtifact {
        guard !isInvalidated else { throw CancellationError() }
        let exportFormat: DirectRecordingExportFormat = format == .gif ? .gif : .mp4
        let key = ExportKey(format: exportFormat, quality: quality, codec: codec)

        // Register progress observers synchronously when joining an in-flight export whose
        // metadata matches so coalesced callers never miss early progress ticks while verifying
        // the source digest asynchronously.
        if let running = inFlightTasks[key],
           RecordingFileIdentity.of(sourceURL) == running.sourceVersion.identity {
            let observerID = progress.map { running.progress.add($0) }
            defer {
                if let observerID {
                    running.progress.remove(observerID)
                }
            }
            let verifiedRunningVersion = await RecordingFileVersion.captureAsync(of: sourceURL)
            guard !isInvalidated else { throw CancellationError() }
            if verifiedRunningVersion == running.sourceVersion {
                let completed = try await running.task.value
                guard !isInvalidated else { throw CancellationError() }
                return completed
            }
        }

        let capturedVersion = await RecordingFileVersion.captureAsync(of: sourceURL)
        guard !isInvalidated else { throw CancellationError() }
        guard let currentVersion = capturedVersion else {
            completedArtifacts.removeAll()
            cancelAndTrackInFlightTasks()
            sourceVersion = nil
            throw CocoaError(.fileReadNoSuchFile)
        }

        if sourceVersion != currentVersion {
            completedArtifacts.removeAll()
            cancelAndTrackInFlightTasks()
            sourceVersion = currentVersion
        }

        if let existing = completedArtifacts[key],
           existing.sourceVersion == currentVersion,
           RecordingFileIdentity.of(existing.url) == existing.artifactIdentity,
           existing.artifactIdentity.fileSize > 0 {
            progress?(1.0)
            return existing
        } else {
            completedArtifacts[key] = nil
        }

        if let running = inFlightTasks[key] {
            if running.sourceVersion == currentVersion {
                let observerID = progress.map { running.progress.add($0) }
                defer {
                    if let observerID {
                        running.progress.remove(observerID)
                    }
                }
                let completed = try await running.task.value
                guard !isInvalidated else { throw CancellationError() }
                return completed
            }
            running.task.cancel()
            pendingCleanupTasks.append(running.task)
            inFlightTasks[key] = nil
        }

        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        let destination = stagingDirectory
            .appendingPathComponent("shared_\(codec.rawValue)_\(UUID().uuidString)")
            .appendingPathExtension(exportFormat.rawValue)
        let options = DirectRecordingExportOptions(
            format: exportFormat,
            quality: quality,
            codec: codec,
            destination: destination
        )
        let stagingDir = stagingDirectory
        let source = sourceURL
        let exportFn = exporter
        let multicaster = ProgressMulticaster()
        let observerID = progress.map { multicaster.add($0) }
        defer {
            if let observerID {
                multicaster.remove(observerID)
            }
        }

        let task = Task<CompletedArtifact, Error> {
            try Task.checkCancellation()
            let inputDir = stagingDir
                .appendingPathComponent("input-\(UUID().uuidString)", isDirectory: true)
            let stagedInput = inputDir.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.createDirectory(at: inputDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: inputDir) }

            try await Self.cloneOrCopyItemAsync(from: source, to: stagedInput)
            guard let stagedVersion = await RecordingFileVersion.captureAsync(of: stagedInput),
                  stagedVersion.contentSHA256 == currentVersion.contentSHA256,
                  stagedVersion.identity.fileSize == currentVersion.identity.fileSize else {
                throw CocoaError(.fileReadCorruptFile)
            }

            try Task.checkCancellation()
            let artifact = try await exportFn(stagedInput, options, { value in
                multicaster.broadcast(value)
            })
            guard RecordingFileIdentity.of(stagedInput) == stagedVersion.identity,
                  let artifactIdentity = RecordingFileIdentity.of(artifact),
                  artifactIdentity.fileSize > 0 else {
                try? FileManager.default.removeItem(at: artifact)
                try? FileManager.default.removeItem(at: destination)
                throw CocoaError(.fileWriteUnknown)
            }
            let contentSHA256 = try await Self.computeContentSHA256Async(of: artifact)
            guard RecordingFileIdentity.of(artifact) == artifactIdentity else {
                try? FileManager.default.removeItem(at: artifact)
                try? FileManager.default.removeItem(at: destination)
                throw CocoaError(.fileWriteUnknown)
            }
            return CompletedArtifact(
                url: artifact,
                sourceVersion: currentVersion,
                artifactIdentity: artifactIdentity,
                contentSHA256: contentSHA256
            )
        }
        inFlightTasks[key] = InFlightEntry(
            task: task,
            progress: multicaster,
            sourceVersion: currentVersion
        )

        do {
            let completed = try await task.value
            if inFlightTasks[key]?.task == task {
                inFlightTasks[key] = nil
            }
            guard !isInvalidated else {
                try? FileManager.default.removeItem(at: completed.url)
                try? FileManager.default.removeItem(at: destination)
                throw CancellationError()
            }
            let postExportVersion = await RecordingFileVersion.captureAsync(of: sourceURL)
            guard !isInvalidated else {
                try? FileManager.default.removeItem(at: completed.url)
                try? FileManager.default.removeItem(at: destination)
                throw CancellationError()
            }
            if postExportVersion == currentVersion {
                completedArtifacts[key] = completed
            }
            return completed
        } catch {
            if inFlightTasks[key]?.task == task {
                inFlightTasks[key] = nil
            }
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    nonisolated static func computeContentSHA256Async(of url: URL) async throws -> Data {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await RecordingFileIOExecutor.run {
                try computeContentSHA256(of: url, isCancelled: { cancelled.withLock { $0 } })
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    nonisolated static func computeContentSHA256(
        of url: URL,
        isCancelled: () -> Bool
    ) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() {
                throw CancellationError()
            }
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 256 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }

    private func cancelAndTrackInFlightTasks() {
        let runningEntries = Array(inFlightTasks.values)
        inFlightTasks.removeAll()
        for entry in runningEntries {
            entry.task.cancel()
            pendingCleanupTasks.append(entry.task)
        }
    }

    /// Cancels all in-flight export tasks and deletes `stagingDirectory` only after all
    /// cancelled tasks and active copy leases have finished.
    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        cancelAndTrackInFlightTasks()
        completedArtifacts.removeAll()
        scheduleStagingDirectoryRemovalIfReady()
    }

    private func scheduleStagingDirectoryRemovalIfReady() {
        guard isInvalidated, activeLeaseCount == 0, !stagingCleanupStarted else { return }
        stagingCleanupStarted = true
        let tasksToDrain = pendingCleanupTasks
        pendingCleanupTasks.removeAll()
        let directory = stagingDirectory

        if tasksToDrain.isEmpty {
            try? FileManager.default.removeItem(at: directory)
            return
        }

        stagingCleanupTask = Task { @MainActor in
            for task in tasksToDrain {
                _ = await task.result
            }
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// Runs `cloneOrCopyItem(from:to:)` off `@MainActor` on the bounded file I/O queue so
    /// cross-volume multi-GB copies never block the UI.
    nonisolated static func cloneOrCopyItemAsync(from source: URL, to destination: URL) async throws {
        try await RecordingFileIOExecutor.run {
            try cloneOrCopyItem(from: source, to: destination)
        }
    }

    /// Prefers an instant APFS same-volume clone (`clonefile`) and falls back to `copyItem`
    /// across volumes or filesystems that do not support cloning.
    nonisolated static func cloneOrCopyItem(from source: URL, to destination: URL) throws {
        if clonefile(source.path, destination.path, 0) == 0 {
            return
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }
}
