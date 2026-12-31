@testable import SubtitleKit
import CoreGraphics
import Foundation
import os
@testable import SharedKit
import Testing

struct SubtitlePNGPublicationTests {
    private func makePNGFrame() throws -> CGImage {
        let context = try makeBitmapContext(width: 160, height: 100)
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 100))
        return try #require(context.makeImage())
    }

    enum Interruption: CaseIterable {
        case cancel, edit, replace, none
    }

    @Test("A clipboard export preserves collisions and never removes a newer file at its path")
    func clipboardFileLifetime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Frame.png")
        let destination = ScreenshotFileDestination(suggested: url)
        let first = try destination.write(Data([1]))
        let second = try destination.write(Data([2]))
        #expect(first.currentURL == url)
        #expect(second.currentURL == directory.appendingPathComponent("Frame 2.png"))
        try Data([3]).write(to: url, options: .atomic)
        #expect(try !first.removeIfCurrent())
        #expect(try Data(contentsOf: url) == Data([3]))
        #expect(try second.removeIfCurrent())
        #expect(second.currentURL == nil)
        #expect(try !second.removeIfCurrent())
    }

    @Test("Concurrent saves with one suggested name preserve every file")
    func concurrentSaves() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("Screenshot.png")
        try Data([0]).write(to: url)
        let destination = ScreenshotFileDestination(suggested: url)
        var paths = Set<URL>()
        try await withThrowingTaskGroup(of: (URL, UInt8).self) { group in
            for index in UInt8(1)...8 {
                group.addTask {
                    let saved = try destination.write(Data([index]))
                    return (try #require(saved.currentURL), index)
                }
            }
            for try await (path, index) in group {
                paths.insert(path)
                #expect(try Data(contentsOf: path) == Data([index]))
            }
        }
        #expect(paths.count == 8)
        #expect(try Data(contentsOf: url) == Data([0]))
    }

    @Test("Rendering a composition without saving never publishes a PNG")
    func renderOnly() async throws {
        let frame = try makePNGFrame()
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
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("Chosen.png")
        let original = Data("original".utf8)
        let replacement = Data("external writer".utf8)
        if existing { try original.write(to: target) }
        let before = SavedScreenshotFile(target)
        let frame = try makePNGFrame()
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
        let publications = OSAllocatedUnfairLock<[(CGImage, SavedScreenshotFile, Data)]>(initialState: [])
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
