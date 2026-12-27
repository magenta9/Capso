// Packages/SharedKit/Tests/SharedKitTests/QuickAccessDragFileStoreTests.swift
import CapsoTestSupport
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import os
import UniformTypeIdentifiers
import Testing
@testable import SharedKit

@Suite("QuickAccessDragFileStore")
struct QuickAccessDragFileStoreTests {
    @Test("creates readable PNG file in app-managed temp storage")
    func createsReadablePNGFile() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(for: image, id: UUID())

            #expect(url.deletingLastPathComponent() == dir.url)
            #expect(url.pathExtension == "png")
            #expect(FileManager.default.isReadableFile(atPath: url.path))
            let data = try Data(contentsOf: url)
            #expect(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
        }
    }

    @Test("uses screenshot output options and filename template")
    func usesOutputOptionsAndFilenameTemplate() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(
                for: image,
                id: UUID(),
                output: ScreenshotOutputOptions(format: .jpeg, quality: 0.85),
                date: Date(timeIntervalSince1970: 1_800),
                sourceAppName: "Safari",
                sourceWindowTitle: "Example",
                template: "Drag {app} {window}"
            )

            #expect(url.deletingLastPathComponent() == dir.url)
            #expect(url.lastPathComponent == "Drag Safari Example.jpeg")
            let data = try Data(contentsOf: url)
            #expect(data.starts(with: [0xFF, 0xD8]))
        }
    }

    @Test("writes HEIC bytes when the output format is HEIC")
    func writesHEICOutput() throws {
        guard ScreenshotOutputFormat.heic.isAvailable else { return }
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let url = try store.fileURL(
                for: image,
                id: UUID(),
                output: ScreenshotOutputOptions(format: .heic, quality: 0.85),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Drag"
            )

            #expect(url.lastPathComponent == "Drag.heic")
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            #expect(CGImageSourceGetType(source) as String? == UTType.heic.identifier)
        }
    }

    @Test("returns the same readable file for repeated access")
    func returnsSameFileForRepeatedAccess() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()

            let firstURL = try store.fileURL(for: image, id: id)
            let secondURL = try store.fileURL(for: image, id: id)

            #expect(firstURL == secondURL)
            #expect(FileManager.default.isReadableFile(atPath: secondURL.path))
        }
    }

    @Test("a reusable file must match both the source pixels and the capture scale")
    func reuseRequiresMatchingImageAndScale() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let id = UUID()
            let image = try makeSampleImage()
            let other = try makeSolidImage(width: 2, height: 2, red: 1, green: 0, blue: 0)
            let standard = try store.fileURL(for: image, id: id, pixelScale: 1)
            let retina = try await store.prepareFileURL(for: image, id: id, pixelScale: 2)
            #expect(retina != standard)
            #expect(ImagePixelScale.ofImageFile(at: retina) == 2)
            #expect(try store.fileURL(for: image, id: id, pixelScale: 2.0001) == retina)
            let changed = try store.fileURL(for: other, id: id, pixelScale: 2)
            #expect(changed != retina)
            #expect(try Data(contentsOf: changed) == ImageUtilities.pngData(from: other, pixelScale: 2))
            #expect(try Data(contentsOf: standard) == ImageUtilities.pngData(from: image))
            #expect(try Data(contentsOf: retina) == ImageUtilities.pngData(from: image, pixelScale: 2))
        }
    }

    @Test("An unusable scale does not prevent a repeat lookup", arguments: [CGFloat(0.001), .greatestFiniteMagnitude])
    func repeatLookupWithUnusableScale(_ scale: CGFloat) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let image = try makeSampleImage()
            let store = QuickAccessDragFileStore(directory: dir.url)
            let id = UUID()
            try #require(ImagePixelScale.normalized(scale) == 1)
            let url = try store.fileURL(for: image, id: id, pixelScale: scale)
            #expect(try store.fileURL(for: image, id: id, pixelScale: scale) == url)
            #expect(try await store.prepareFileURL(for: image, id: id, pixelScale: scale) == url)
        }
    }

    @Test("concurrent requests for different pixels or DPI never join an earlier encode", arguments: [false, true])
    func independentEncodesForDifferentPixelsOrScale(changeScale: Bool) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let other = try changeScale ? image : makeSolidImage(width: 2, height: 2, red: 1, green: 0, blue: 0)
            let id = UUID()
            let first = Task { try await store.prepareFileURL(for: image, id: id) }
            defer { gate.releaseFirst() }
            try #require(try await gate.waitForFirstStart())
            let second = Task {
                try await store.prepareFileURL(for: other, id: id, pixelScale: changeScale ? 2 : 1)
            }
            try #require(try await waitUntil(timeout: .seconds(3)) { gate.callCount == 2 })
            gate.releaseFirst()
            let firstURL = try await first.value
            let secondURL = try await second.value
            #expect(firstURL != secondURL)
        }
    }

    @Test("saved PNG reuse checks the actual encoded type, dimensions and DPI")
    func checksSavedPNGProperties() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let large = try makeSolidImage(width: 4, height: 4, red: 1, green: 0, blue: 0)
            let id = UUID()
            let valid = try #require(ImageUtilities.pngData(from: image, pixelScale: 2))
            let invalid = [
                try #require(ImageEncoders.default.encode(image, format: .jpeg, quality: 0.8, pixelScale: 2)),
                try #require(ImageUtilities.pngData(from: large, pixelScale: 2)),
                try #require(ImageUtilities.pngData(from: image)),
            ]
            for data in invalid + [valid] {
                let file = try ScreenshotFileDestination(suggested: dir.url.appendingPathComponent("Saved.png")).write(data)
                store.recordSavedPNG(file, data: data, for: image, id: id, pixelScale: 2)
                let reused = store.savedPNGData(file, for: image, id: id, pixelScale: 2)
                #expect(reused == (data == valid ? valid : nil))
            }
        }
    }

    @Test("managed PNG reads require the same export, pixels and DPI and stay off the main thread")
    func managedPNGRequiresMatchingExport() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let other = try makeSampleImage()
            let id = UUID()
            let url = try await store.prepareFileURL(for: image, id: id, pixelScale: 2)
            let file = try #require(SavedScreenshotFile(url))
            let data = try #require(ImageUtilities.pngData(from: image, pixelScale: 2))
            #expect(store.savedPNGData(file, for: image, id: id, pixelScale: 2) == data)
            #expect(store.savedPNGData(file, for: other, id: id, pixelScale: 2) == nil)
            #expect(store.savedPNGData(file, for: image, id: UUID(), pixelScale: 2) == nil)
            #expect(store.savedPNGData(file, for: image, id: id, pixelScale: 1) == nil)
            await MainActor.run {
                #expect(store.savedPNGData(file, for: image, id: id, pixelScale: 2) == nil)
            }
        }
    }

    @Test("file metadata is bounded and does not extend the lifetime of a capture")
    func savedPNGMetadataIsBoundedAndDoesNotRetainPixels() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            weak var source: CGImage?
            try autoreleasepool {
                let image = try makeSampleImage()
                source = image
                let first = UUID()
                let data = try #require(ImageUtilities.pngData(from: image))
                let file = try ScreenshotFileDestination(suggested: dir.url.appendingPathComponent("Saved.png")).write(data)
                _ = try store.fileURL(for: image, id: first)
                store.recordSavedPNG(file, data: data, for: image, id: first, pixelScale: 1)
                #expect(store.savedPNGData(file, for: image, id: first, pixelScale: 1) == data)
                for _ in 0..<20 {
                    store.recordSavedPNG(file, data: data, for: image, id: UUID(), pixelScale: 1)
                }
                #expect(store.savedPNGData(file, for: image, id: first, pixelScale: 1) == nil)
                #expect(file.currentURL != nil)
            }
            #expect(source == nil)
        }
    }

    @Test("released or cancelled drag files cannot evict a saved PNG's provenance")
    func releasedDragsDoNotDisplaceSavedPNG() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()
            let data = try #require(ImageUtilities.pngData(from: image))
            let saved = try ScreenshotFileDestination(suggested: dir.url(named: "Saved.png")).write(data)
            store.recordSavedPNG(saved, data: data, for: image, id: id, pixelScale: 1)
            for index in 0..<24 {
                let dragID = index == 0 ? id : UUID()
                let url = try await store.prepareFileURL(for: image, id: dragID)
                if index.isMultiple(of: 2) {
                    store.releaseCacheEntry(for: dragID)
                    #expect(FileManager.default.isReadableFile(atPath: url.path))
                } else {
                    try await store.removeFileAsync(for: dragID)
                    #expect(!FileManager.default.fileExists(atPath: url.path))
                }
            }
            #expect(store.savedPNGData(saved, for: image, id: id, pixelScale: 1) == data)
        }
    }

    @Test("managed paths with a changed ctime are neither reused nor deleted", arguments: [false, true], [false, true])
    func preservesEditedFileWithRestoredModificationTime(lookupFirst: Bool, metadataOnly: Bool) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let image = try makeSampleImage()
            let id = UUID()
            let url = try await store.prepareFileURL(for: image, id: id)
            let written = try #require(SavedScreenshotFile(url))
            let original = try Data(contentsOf: url)
            let replacement = metadataOnly ? original : Data(repeating: 0xA5, count: original.count)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            if metadataOnly {
                try #require(chmod(url.path, info.st_mode ^ S_IXUSR) == 0)
            } else {
                let handle = try FileHandle(forWritingTo: url)
                try handle.write(contentsOf: replacement)
                try #require(futimens(handle.fileDescriptor, [info.st_atimespec, info.st_mtimespec]) == 0)
                try handle.close()
            }
            try #require(DeliveryFileIdentity.of(url) == written.identity)
            #expect(written.currentURL == nil)
            if lookupFirst { #expect(store.cachedFileURL(for: id) == nil) }
            try await store.removeFileAsync(for: id)
            #expect(try store.pruneStaleFiles(referenceDate: Date().addingTimeInterval(120)).isEmpty)
            #expect(try Data(contentsOf: url) == replacement)
        }
    }

    @Test("cachedFileURL rejects a same-size in-place edit and allows a fresh export")
    func rejectsEditedCachedFile() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()
            let original = try store.fileURL(for: image, id: id, template: "Drag")
            let screenshot = try Data(contentsOf: original)
            let handle = try FileHandle(forWritingTo: original)
            try handle.write(contentsOf: Data([0]))
            try handle.close()
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: original.path
            )

            #expect(store.cachedFileURL(for: id) == nil)
            let retry = try store.fileURL(for: image, id: id, template: "Drag", preEncodedData: screenshot)
            #expect(retry != original)
            #expect(try Data(contentsOf: retry) == screenshot)
            #expect(store.cachedFileURL(for: id) == retry)
        }
    }

    @Test("direct drag requests regenerate an atomically replaced file", arguments: [false, true])
    func regeneratesAtomicallyReplacedFile(asynchronously: Bool) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()
            let original = try await store.prepareFileURL(for: image, id: id, template: "Drag")
            let screenshot = try Data(contentsOf: original)
            let replacement = Data(repeating: 0xA5, count: screenshot.count)
            try replacement.write(to: original, options: .atomic)

            let regenerated: URL
            if asynchronously {
                regenerated = try await store.prepareFileURL(
                    for: image, id: id, template: "Drag", preEncodedData: screenshot
                )
            } else {
                regenerated = try store.fileURL(for: image, id: id, template: "Drag", preEncodedData: screenshot)
            }

            #expect(regenerated != original)
            #expect(try Data(contentsOf: regenerated) == screenshot)
            #expect(try Data(contentsOf: original) == replacement)
            #expect(try await store.prepareFileURL(for: image, id: id) == regenerated)
        }
    }

    @Test("regenerating a drag file leaves a dangling symlink at its old path intact")
    func retryPreservesDanglingSymlink() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let id = UUID()
            let original = try store.fileURL(for: image, id: id, template: "Drag")
            try FileManager.default.removeItem(at: original)
            try FileManager.default.createSymbolicLink(atPath: original.path, withDestinationPath: "missing")

            let retry = try store.fileURL(for: image, id: id, template: "Drag")

            #expect(retry != original)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: original.path) == "missing")
            #expect(store.cachedFileURL(for: id) == retry)
        }
    }

    @Test("creates unique files for distinct captures")
    func createsUniqueFilesForDistinctCaptures() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let firstURL = try store.fileURL(for: image, id: UUID())
            let secondURL = try store.fileURL(for: image, id: UUID())

            #expect(firstURL != secondURL)
            #expect(FileManager.default.fileExists(atPath: firstURL.path))
            #expect(FileManager.default.fileExists(atPath: secondURL.path))
        }
    }

    @Test("adds a suffix when generated drag filenames collide")
    func addsSuffixWhenGeneratedNamesCollide() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()

            let firstURL = try store.fileURL(
                for: image,
                id: UUID(),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Same Name"
            )
            let secondURL = try store.fileURL(
                for: image,
                id: UUID(),
                date: Date(timeIntervalSince1970: 1_800),
                template: "Same Name"
            )

            #expect(firstURL.lastPathComponent == "Same Name.png")
            #expect(secondURL.lastPathComponent == "Same Name 2.png")
        }
    }

    @Test("prunes every stale output format while preserving active drag files")
    func prunesStaleFiles() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let now = Date(timeIntervalSince1970: 2_000)
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let activeURL = try store.fileURL(for: try makeSampleImage(), id: UUID())
            // Drain any initial background auto-prune before creating historical-timestamp test fixtures.
            _ = try store.pruneStaleFiles(referenceDate: now)
            let staleURLs = ["stale.png", "stale.jpeg", "stale.jpg", "stale.heic"]
                .map { dir.url(named: $0) }
            let recentURL = dir.url(named: "recent.png")
            for url in staleURLs {
                try Data([1]).write(to: url)
                try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: url.path)
            }
            try Data([2]).write(to: recentURL)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: recentURL.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: activeURL.path)

            let removed = try store.pruneStaleFiles(referenceDate: now)

            #expect(removed.map(\.lastPathComponent).sorted() == staleURLs.map(\.lastPathComponent).sorted())
            for url in staleURLs {
                #expect(!FileManager.default.fileExists(atPath: url.path))
            }
            #expect(FileManager.default.fileExists(atPath: recentURL.path))
            #expect(FileManager.default.fileExists(atPath: activeURL.path))
        }
    }

    @Test("expires cached entries older than staleFileAge during pruning in a long-lived store")
    func expiresStaleCachedEntriesDuringPruning() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            // Advance past staleFileAge while file modificationDate is still its creation time.
            let futureReference = Date().addingTimeInterval(120)
            let removed = try store.pruneStaleFiles(referenceDate: futureReference)

            #expect(removed.map(\.lastPathComponent) == [url.lastPathComponent])
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("releaseCacheEntry preserves fresh files on disk and allows pruning once stale")
    func releaseCacheEntryAllowsPruningOnceStale() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let now = Date()
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            store.releaseCacheEntry(for: id)

            // Fresh file remains readable for clipboard paste / drop recipients.
            let removedWhileFresh = try store.pruneStaleFiles(referenceDate: now)
            #expect(removedWhileFresh.isEmpty)
            #expect(FileManager.default.isReadableFile(atPath: url.path))

            // Advance the clock without modifying the released file's identity.
            let removedWhenStale = try store.pruneStaleFiles(referenceDate: now.addingTimeInterval(120))
            #expect(removedWhenStale.map(\.lastPathComponent) == [url.lastPathComponent])
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("reports encoding failure without creating a file")
    func reportsEncodingFailure() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { _ in nil })

            #expect(throws: QuickAccessDragFileStoreError.encodingFailed) {
                _ = try store.fileURL(for: try makeSampleImage(), id: UUID())
            }
            let contents = try FileManager.default.contentsOfDirectory(atPath: dir.url.path)
            #expect(contents.isEmpty)
        }
    }

    @Test("reports storage failure when the temp directory cannot be prepared")
    func reportsStorageFailure() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { parent in
            let fileInsteadOfDirectory = parent.url(named: "drag-files")
            try Data([1]).write(to: fileInsteadOfDirectory)
            let store = QuickAccessDragFileStore(directory: fileInsteadOfDirectory)

            #expect(throws: QuickAccessDragFileStoreError.storageUnavailable) {
                _ = try store.fileURL(for: try makeSampleImage(), id: UUID())
            }
        }
    }

    @Test("removes the cached file for a dismissed drag preview")
    func removesCachedFileForDismissedPreview() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let id = UUID()
            let url = try store.fileURL(for: try makeSampleImage(), id: id)

            try await store.removeFileAsync(for: id)

            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
    }

    @Test("removeFileAsync preserves an edited or replaced file at the cached path", arguments: [false, true])
    func removalPreservesExternalFile(atomicReplacement: Bool) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let id = UUID()
            let original = try store.fileURL(for: try makeSampleImage(), id: id)
            let externalData = Data([1, 2, 3])
            try externalData.write(to: original, options: atomicReplacement ? .atomic : [])

            try await store.removeFileAsync(for: id)

            try #require(FileManager.default.fileExists(atPath: original.path))
            #expect(try Data(contentsOf: original) == externalData)
            #expect(store.cachedFileURL(for: id) == nil)
        }
    }

    @Test("pruning leaves changed files alone even after cache invalidation", arguments: [false, true], [false, true])
    func pruningPreservesReplacedFile(invalidateFirst: Bool, atomic: Bool) throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url, staleFileAge: 60)
            let id = UUID()
            let original = try store.fileURL(for: try makeSampleImage(), id: id)
            _ = try store.pruneStaleFiles()
            let replacement = Data(repeating: 0xA5, count: try Data(contentsOf: original).count)
            try replacement.write(to: original, options: atomic ? .atomic : [])
            if !atomic {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: original.path
                )
            }
            if invalidateFirst { #expect(store.cachedFileURL(for: id) == nil) }

            let removed = try store.pruneStaleFiles(referenceDate: Date().addingTimeInterval(120))

            #expect(removed.isEmpty)
            #expect(try Data(contentsOf: original) == replacement)
        }
    }

    @Test("a borrowed path is never treated as a managed file", arguments: [false, true])
    func borrowedFileRetainsItsWritersIdentity(asynchronously: Bool) async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: try dir.makeSubdirectory(named: "Drag"))
            let id = UUID()
            let image = try makeSampleImage()
            let original = Data([1])
            let url = dir.url(named: "Saved.png")
            let file = try ScreenshotFileDestination(suggested: url).write(original)
            #expect(try store.fileURL(for: image, id: id, preferredFile: file) == url)
            #expect(store.cachedFileURL(for: id) == nil)
            try Data([2]).write(to: url, options: .atomic)
            let fresh = if asynchronously {
                try await store.prepareFileURL(for: image, id: id, preferredFile: file, preEncodedData: original)
            } else {
                try store.fileURL(for: image, id: id, preferredFile: file, preEncodedData: original)
            }
            #expect(fresh != url)
            #expect(try Data(contentsOf: fresh) == original)
            try await store.removeFileAsync(for: id)
            #expect(try Data(contentsOf: url) == Data([2]))
        }
    }

    @Test("joins an in-flight encode by default without duplicate encoding")
    func joinsInFlightEncodeByDefault() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            let backgroundTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            let joinTask = Task.detached(priority: .userInitiated) {
                try store.fileURL(for: image, id: id)
            }

            // Wait deterministically until both producer and joiner are registered on the in-flight operation.
            try #require(try await waitUntil(timeout: .seconds(5)) {
                store.debugInFlightWaiterCount(for: id) >= 2
            })
            gate.releaseFirst()

            let backgroundURL = try await backgroundTask.value
            let joinedURL = try await joinTask.value

            #expect(backgroundURL == joinedURL)
            #expect(gate.callCount == 1)
            #expect(FileManager.default.isReadableFile(atPath: joinedURL.path))
        }
    }

    @Test("deduplicates concurrent in-flight prepares into a single encode")
    func deduplicatesConcurrentInFlightEncodes() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let encodeCount = OSAllocatedUnfairLock(initialState: 0)
            let enteredEncode = AsyncSignal()
            let releaseEncode = DispatchSemaphore(value: 0)
            defer { releaseEncode.signal() }

            let store = QuickAccessDragFileStore(directory: dir.url) { image in
                encodeCount.withLock { $0 += 1 }
                enteredEncode.signal()
                _ = releaseEncode.wait(timeout: .now() + 10)
                return ImageUtilities.pngData(from: image)
            }
            let image = try makeSampleImage()
            let id = UUID()

            let releaseDriver = Task.detached {
                _ = try? await enteredEncode.wait(timeout: .seconds(5))
                let allJoined = (try? await waitUntil(timeout: .seconds(5)) {
                    store.debugInFlightWaiterCount(for: id) >= 4
                }) ?? false
                releaseEncode.signal()
                return allJoined
            }
            defer { releaseDriver.cancel() }

            let urls = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<4 {
                    group.addTask {
                        try await store.prepareFileURL(for: image, id: id)
                    }
                }
                var collected: [URL] = []
                for try await url in group {
                    collected.append(url)
                }
                return collected
            }

            #expect(await releaseDriver.value)
            #expect(Set(urls.map(\.standardizedFileURL)).count == 1)
            #expect(encodeCount.withLock { $0 } == 1)
        }
    }

    @MainActor
    @Test("main-thread fileURL joins in-flight prepare without duplicate encode or priority inversion")
    func mainThreadFileURLJoinsInFlightPrepareWithoutDuplicateEncodeOrPriorityInversion() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let encodeCount = OSAllocatedUnfairLock(initialState: 0)
            let enteredEncode = AsyncSignal()
            let releaseEncode = DispatchSemaphore(value: 0)
            let store = QuickAccessDragFileStore(directory: dir.url) { image in
                encodeCount.withLock { $0 += 1 }
                enteredEncode.signal()
                _ = releaseEncode.wait(timeout: .now() + 10)
                return ImageUtilities.pngData(from: image)
            }
            let image = try makeSampleImage()
            let id = UUID()

            let prepareTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { releaseEncode.signal() }

            #expect(try await enteredEncode.wait(timeout: .seconds(10)))

            let releaser = Task.detached(priority: .userInitiated) {
                let joined = (try? await waitUntil(timeout: .seconds(5)) {
                    store.debugInFlightWaiterCount(for: id) >= 2
                }) ?? false
                releaseEncode.signal()
                return joined
            }
            defer { releaser.cancel() }

            // Main-thread synchronous join on an in-flight prepareFileURL must coalesce without TPC QoS warnings.
            let mainThreadURL = try store.fileURL(for: image, id: id)
            let preparedURL = try await prepareTask.value

            #expect(await releaser.value)
            #expect(mainThreadURL.standardizedFileURL == preparedURL.standardizedFileURL)
            #expect(encodeCount.withLock { $0 } == 1)
            #expect(FileManager.default.isReadableFile(atPath: mainThreadURL.path))
        }
    }

    @Test("cachedFileURL returns nil while in-flight and returns URL once cached without blocking")
    func cachedFileURLIsNonBlocking() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            #expect(store.cachedFileURL(for: id) == nil)

            let prepareTask = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            // Must return nil immediately instead of blocking on in-flight encode/IO.
            #expect(store.cachedFileURL(for: id) == nil)
            // Releasing another cache entry must also not block on in-flight work.
            store.releaseCacheEntry(for: UUID())

            gate.releaseFirst()
            let url = try await prepareTask.value
            #expect(store.cachedFileURL(for: id)?.standardizedFileURL == url.standardizedFileURL)
        }
    }

    @Test("concurrent distinct writes with same template reserve unique filenames without overwriting")
    func concurrentDistinctWritesReserveUniqueNames() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let fixedDate = Date(timeIntervalSince1970: 1_800)

            let urls = try await withThrowingTaskGroup(of: URL.self) { group in
                for _ in 0..<8 {
                    let id = UUID()
                    group.addTask {
                        try await store.prepareFileURL(
                            for: image,
                            id: id,
                            date: fixedDate,
                            template: "Collision"
                        )
                    }
                }
                var result: [URL] = []
                for try await url in group {
                    result.append(url)
                }
                return result
            }

            #expect(Set(urls.map(\.lastPathComponent)).count == 8)
            for url in urls {
                #expect(FileManager.default.isReadableFile(atPath: url.path))
            }
        }
    }

    @Test("background auto-prune on pruneQueue does not block urgent drag-file writes")
    func backgroundAutoPruneDoesNotBlockUrgentWrites() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let enteredPrune = AsyncSignal()
            let releasePrune = DispatchSemaphore(value: 0)

            let store = QuickAccessDragFileStore(
                directory: dir.url,
                staleFileAge: 60,
                onPruneDirectoryScan: {
                    enteredPrune.signal()
                    _ = releasePrune.wait(timeout: .now() + 5)
                }
            )
            defer { releasePrune.signal() }

            let image = try makeSampleImage()
            // First write completes and schedules background auto-prune after write finishes.
            let firstURL = try await store.prepareFileURL(for: image, id: UUID(), template: "First")
            #expect(FileManager.default.isReadableFile(atPath: firstURL.path))

            #expect(try await enteredPrune.wait(timeout: .seconds(5)))

            // While background prune is blocked inside directory scan, an urgent write must succeed immediately.
            let clock = ContinuousClock()
            let start = clock.now
            let urgentURL = try await store.prepareFileURL(for: image, id: UUID(), template: "Urgent")
            #expect(clock.now - start < .seconds(2))
            #expect(FileManager.default.isReadableFile(atPath: urgentURL.path))
        }
    }

    @Test("prepareFileURL waitAsync responds immediately to cancellation without breaking other waiters")
    func waitAsyncRespondsToTaskCancellation() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let gate = EncodeGate()
            let store = QuickAccessDragFileStore(directory: dir.url, encoder: { gate.encode($0) })
            let image = try makeSampleImage()
            let id = UUID()

            let producer = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            defer { gate.releaseFirst() }

            #expect(try await gate.waitForFirstStart())

            let cancelledWaiter = Task {
                try await store.prepareFileURL(for: image, id: id)
            }
            try #require(try await waitUntil(timeout: .seconds(5)) {
                store.debugInFlightWaiterCount(for: id) >= 2
            })

            let clock = ContinuousClock()
            let cancelStart = clock.now
            cancelledWaiter.cancel()
            do {
                _ = try await cancelledWaiter.value
                Issue.record("Expected CancellationError for cancelled waiter")
            } catch {
                #expect(error is CancellationError)
            }
            #expect(clock.now - cancelStart < .seconds(1))

            gate.releaseFirst()
            let producedURL = try await producer.value
            #expect(FileManager.default.isReadableFile(atPath: producedURL.path))
        }
    }

    @Test("removeFileAsync deletes managed file asynchronously and never deletes a replacement file with the same name")
    func removeFileAsyncIsSerializedAndIdScoped() async throws {
        try await withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { dir in
            let store = QuickAccessDragFileStore(directory: dir.url)
            let image = try makeSampleImage()
            let fixedDate = Date(timeIntervalSince1970: 1_800)

            let firstID = UUID()
            let firstURL = try await store.prepareFileURL(
                for: image,
                id: firstID,
                date: fixedDate,
                template: "SharedName"
            )
            #expect(firstURL.lastPathComponent == "SharedName.png")

            try await store.removeFileAsync(for: firstID)
            #expect(!FileManager.default.fileExists(atPath: firstURL.path))

            let secondID = UUID()
            let secondURL = try await store.prepareFileURL(
                for: image,
                id: secondID,
                date: fixedDate,
                template: "SharedName"
            )
            #expect(secondURL.lastPathComponent == "SharedName.png")

            // A redundant removal for firstID must be a no-op and must never delete secondID's file.
            try await store.removeFileAsync(for: firstID)
            #expect(FileManager.default.isReadableFile(atPath: secondURL.path))
            #expect(store.cachedFileURL(for: secondID)?.standardizedFileURL == secondURL.standardizedFileURL)
        }
    }

    @Test("pruning preserves active files stored through symlinked directory using cached canonical paths")
    func pruningPreservesActiveFilesAcrossSymlinkedDirectory() throws {
        try withTemporaryDirectory(prefix: "QuickAccessDragFileStoreTests") { base in
            let realDir = try base.makeSubdirectory(named: "real")
            let symlinkDir = base.url(named: "link")
            try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

            let now = Date()
            let store = QuickAccessDragFileStore(directory: symlinkDir, staleFileAge: 60)
            let activeID = UUID()
            let activeURL = try store.fileURL(for: try makeSampleImage(), id: activeID, template: "Active")
            // Drain any initial background auto-prune before creating the test's stale file.
            _ = try store.pruneStaleFiles(referenceDate: now)

            let staleURL = realDir.appendingPathComponent("stale.png")
            try Data([1, 2, 3]).write(to: staleURL)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: staleURL.path)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-120)], ofItemAtPath: activeURL.path)

            let removed = try store.pruneStaleFiles(referenceDate: now)
            #expect(removed.map(\.lastPathComponent) == ["stale.png"])
            #expect(FileManager.default.fileExists(atPath: activeURL.path))
            #expect(!FileManager.default.fileExists(atPath: staleURL.path))
        }
    }

    private final class EncodeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private let enteredFirst = AsyncSignal()
        private let allowFirst = DispatchSemaphore(value: 0)

        var callCount: Int {
            lock.withLock { count }
        }

        func encode(_ image: CGImage) -> Data? {
            let isFirst = lock.withLock { () -> Bool in
                count += 1
                return count == 1
            }
            if isFirst {
                enteredFirst.signal()
                _ = allowFirst.wait(timeout: .now() + 10)
            }
            return ImageEncoders.default.encode(image, format: .png, quality: 0.85)
        }

        func waitForFirstStart() async throws -> Bool {
            try await enteredFirst.wait(timeout: .seconds(10))
        }

        func releaseFirst() {
            allowFirst.signal()
        }
    }

    private func makeSampleImage() throws -> CGImage {
        try makeSolidImage(width: 2, height: 2, red: 0.2, green: 0.4, blue: 0.8)
    }
}
