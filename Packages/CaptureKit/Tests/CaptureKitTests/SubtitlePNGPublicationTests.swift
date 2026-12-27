import CapsoTestSupport
import CaptureKit
import CoreGraphics
import Foundation
import os
@testable import SharedKit
import Testing

struct SubtitlePNGPublicationTests {
    enum Interruption: CaseIterable {
        case cancel, edit, replace, none
    }

    @Test("Rendering a composition without saving never publishes a PNG")
    func renderOnly() async throws {
        let frame = try makeSolidImage(width: 160, height: 100, r: 5, g: 6, b: 7)
        let source = await SubtitleSource(duration: nil, frameInterval: 0) { _ in frame }
        let session = try await SubtitleSession(source: source)
        let rendered = try await session.export(savingPNGTo: nil) { _, _, _ in
            Issue.record("Rendering alone must not report a saved file")
        }
        #expect(rendered.image === frame)
        #expect(rendered.savedFile == nil)
    }

    @Test(
        "Only a current subtitle export may publish a staged PNG",
        .serialized, arguments: Interruption.allCases, [true, false]
    )
    func stagedPNG(interruption: Interruption, existing: Bool) async throws {
        try await withTemporaryDirectory(prefix: "SubtitlePNG") { directory in
            let target = directory.url(named: "Chosen.png")
            let original = Data("original".utf8)
            let replacement = Data("external writer".utf8)
            if existing { try original.write(to: target) }
            let before = SavedScreenshotFile(target)
            let frame = try makeSolidImage(width: 160, height: 100, r: 5, g: 6, b: 7)
            let source = await SubtitleSource(duration: nil, frameInterval: 0) { _ in frame }
            let session = try await SubtitleSession(source: source)
            let (staged, signal) = AsyncStream<URL>.makeStream()
            let resume = DispatchSemaphore(value: 0)
            var destination = ScreenshotFileDestination(chosen: target)
            destination.didStage = { url in
                signal.yield(url)
                guard !Thread.isMainThread else {
                    Issue.record("PNG staging must run off the main thread")
                    return
                }
                #expect(resume.wait(timeout: .now() + 5) == .success)
            }
            let publications = OSAllocatedUnfairLock(initialState: [(CGImage, SavedScreenshotFile, Data)]())
            let save = Task { @MainActor [destination] in
                defer { signal.finish() }
                return try await session.export(savingPNGTo: destination) { image, file, data in
                    #expect(!Thread.isMainThread)
                    #expect(file.currentURL == target)
                    publications.withLock { $0.append((image, file, data)) }
                }
            }
            var iterator = staged.makeAsyncIterator()
            let temporary = try #require(await iterator.next())
            let stagedData: Data
            do {
                defer { resume.signal() }
                stagedData = try Data(contentsOf: temporary)
                #expect(ImageFileReader.image(at: temporary)?.height == frame.height)
                #expect(SavedScreenshotFile(target) == before)
                switch interruption {
                case .cancel: save.cancel()
                case .edit: try await session.append()
                case .replace: try replacement.write(to: target, options: .atomic)
                case .none: break
                }
            }

            let result = await save.result
            let published = publications.withLock { $0 }
            #expect(published.count == (interruption == .none ? 1 : 0))
            #expect(!FileManager.default.fileExists(atPath: temporary.deletingLastPathComponent().path))
            switch interruption {
            case .cancel, .edit:
                #expect(throws: CancellationError.self) { try result.get() }
                #expect(SavedScreenshotFile(target) == before)
                if existing { #expect(try Data(contentsOf: target) == original) }
            case .replace:
                #expect(throws: CocoaError(.fileWriteFileExists)) { try result.get() }
                #expect(try Data(contentsOf: target) == replacement)
            case .none:
                let export = try result.get()
                let (image, file, data) = try #require(published.first)
                #expect(image === export.image)
                #expect(file == export.savedFile)
                #expect(data == stagedData)
                #expect(try Data(contentsOf: target) == data)
                #expect(ImagePixelScale.ofImageFile(at: target) == 1)
                #expect(export.savedFile?.currentURL == target)
                #expect(ImageFileReader.image(at: target)?.height == frame.height)
            }
        }
    }
}
