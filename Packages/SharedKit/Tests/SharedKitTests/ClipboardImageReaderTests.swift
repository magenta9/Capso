import AppKit
import CapsoTestSupport
import ImageIO
import Testing
@testable import SharedKit

@Suite("ClipboardImageReader")
struct ClipboardImageReaderTests {
    @Test("reads image objects from the pasteboard")
    func readsImageObjects() throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        let image = try makeSolidImage(width: 7, height: 5, red: 0.2, green: 0.4, blue: 0.8)
        pasteboard.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])

        let result = try #require(ClipboardImageReader.image(from: pasteboard))

        #expect(result.width == 7)
        #expect(result.height == 5)
    }

    @Test("reads image file URLs from the pasteboard")
    func readsImageFileURLs() throws {
        try withTemporaryDirectory(prefix: "capso-clipboard") { dir in
            let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
            let image = try makeSolidImage(width: 9, height: 4, red: 0.2, green: 0.4, blue: 0.8)
            let url = dir.url(named: "sample.png")
            try #require(ImageUtilities.pngData(from: image)).write(to: url)
            pasteboard.writeObjects([url as NSURL])

            let result = try #require(ClipboardImageReader.image(from: pasteboard))

            #expect(result.width == 9)
            #expect(result.height == 4)
        }
    }

    @Test("returns nil when the pasteboard has no image")
    func returnsNilWithoutImage() throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        pasteboard.setString("not an image", forType: .string)

        #expect(ClipboardImageReader.image(from: pasteboard) == nil)
    }

    @Test("File pixels and DPI survive removal before first draw, then a new read uses the PNG")
    @MainActor
    func fileSnapshotSurvivesRemoval() async throws {
        try await withTemporaryDirectory { dir in
            let file = dir.url(named: "extensionless-photo")
            let photo = try makeCheckerboardImage(width: 737, height: 481, squareSize: 3)
            let jpeg = try #require(ImageUtilities.jpegData(from: photo, pixelScale: 2))
            try jpeg.write(to: file)
            let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
            let expected = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

            let board = makeTestPasteboard()
            defer { board.releaseGlobally() }
            let item = NSPasteboardItem()
            let preview = try makeCheckerboardImage(width: 19, height: 11)
            let png = try #require(ImageUtilities.pngData(from: preview, pixelScale: 1.5))
            try #require(item.setData(png, forType: .png))
            try #require(item.setString(file.absoluteString, forType: .fileURL))
            try #require(board.writeObjects([item]))

            let opened = try #require(ImageFileReader.imageForEditing(at: file))
            let copied = try #require(await ClipboardImageReader.imageForEditing(from: board))
            try FileManager.default.removeItem(at: file)

            for result in [opened, copied] {
                #expect(result.pixelScale == 2)
                #expect(maxChannelDifference(result.image, expected) == 0)
            }

            let fallback = try #require(await ClipboardImageReader.imageForEditing(from: board))
            #expect(fallback.image.width == 19)
            #expect(fallback.pixelScale == 1.5)
        }
    }

    @Test("Non-image files use only a bounded probe before falling back to the pasteboard PNG")
    @MainActor
    func nonImageFileFallsBackWithoutReadingToEnd() async throws {
        try await withTemporaryDirectory { dir in
            let preview = try makeCheckerboardImage(width: 19, height: 11)
            let png = try #require(ImageUtilities.pngData(from: preview, pixelScale: 1.5))
            let board = makeTestPasteboard()
            defer { board.releaseGlobally() }
            let archive = dir.url(named: "archive.zip")
            let movie = dir.url(named: "movie.mp4")
            let broken = dir.url(named: "broken.png")
            let folder = dir.url(named: "folder.png")
            try FileManager.default.createSymbolicLink(at: broken, withDestinationURL: dir.url(named: "missing"))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let headers = [
                (archive, Data([0x50, 0x4B, 3, 4])),
                (movie, Data([0, 0, 0, 24]) + Data("ftypmp42".utf8)),
            ]
            for (url, header) in headers {
                try (header + Data(count: 16384)).write(to: url)
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                #expect(try ImageFileReader.editingImageData(from: file) == nil)
                #expect(try file.offset() <= 4096)
            }
            for url in [archive, movie, broken, folder] {
                let item = NSPasteboardItem()
                try #require(item.setString(url.absoluteString, forType: .fileURL))
                try #require(item.setData(png, forType: .png))
                board.clearContents()
                try #require(board.writeObjects([item]))
                let fallback = try #require(await ClipboardImageReader.imageForEditing(from: board))
                #expect(fallback.image.width == 19)
                #expect(fallback.pixelScale == 1.5)
            }
        }
    }

    @Test("Clipboard pixels and scale come from the same successful representation")
    @MainActor
    func usesFirstDecodableRepresentation() async throws {
        let board = makeTestPasteboard()
        defer { board.releaseGlobally() }
        let formats: [(format: ScreenshotClipboardFormat, width: Int, scale: CGFloat)] = [
            (.png, 13, 1), (.jpeg, 17, 1.5), (.tiff, 23, 2),
        ]
        for index in formats.indices {
            let item = NSPasteboardItem()
            for (i, spec) in formats.enumerated().reversed() {
                let image = try makeCheckerboardImage(width: spec.width, height: 8)
                let payload = try #require(ScreenshotClipboard.prepareImagePayload(
                    from: image, format: spec.format, pixelScale: spec.scale
                ))
                try #require(item.setData(i < index ? Data([0]) : payload.data, forType: payload.pasteboardType))
            }
            board.clearContents()
            try #require(board.writeObjects([item]))

            let result = try #require(await ClipboardImageReader.imageForEditing(from: board))
            #expect(result.image.width == formats[index].width)
            #expect(result.pixelScale == formats[index].scale)
        }
    }

    @Test("Background decoding never falls back to a newly copied image", arguments: [false, true])
    @MainActor
    func imageAsyncDoesNotReturnNewerClipboardImageAfterChange(hasFileURL: Bool) async throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        if hasFileURL {
            try #require(item.setString("file:///tmp/clipboard-archive.zip", forType: .fileURL))
        }
        try #require(item.setData(Data([0x00, 0x01, 0x02, 0x03]), forType: .png))
        try #require(pasteboard.writeObjects([item]))
        let imageB = try makeSolidImage(width: 15, height: 11, red: 0.2, green: 0.4, blue: 0.8)
        let imageBNS = NSImage(cgImage: imageB, size: NSSize(width: imageB.width, height: imageB.height))
        nonisolated(unsafe) let targetPasteboard = pasteboard

        let result = await ClipboardImageReader.imageForEditing(from: pasteboard) { url, _ in
            #expect((url != nil) == hasFileURL)
            // Simulate user copying valid image B while A is being decoded off-main-thread.
            await MainActor.run {
                targetPasteboard.clearContents()
                targetPasteboard.writeObjects([imageBNS])
            }
            return nil
        }

        #expect(result == nil)
    }

    @Test("imageAsync snapshots highest-priority PNG without materializing lazy TIFF")
    @MainActor
    func imageAsyncDoesNotMaterializeLowerPriorityTIFFWhenPNGSucceeds() async throws {
        let pasteboard = makeTestPasteboard(prefix: "CapsoClipboardImageReaderTests")
        let image = try makeSolidImage(width: 13, height: 9, red: 0.2, green: 0.4, blue: 0.8)
        let pngData = try #require(ImageUtilities.pngData(from: image))
        let provider = TrackingPasteboardProvider(pngData: pngData)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png, .tiff])
        pasteboard.writeObjects([item])

        let decoded = try #require(await ClipboardImageReader.imageAsync(from: pasteboard))

        #expect(decoded.width == 13)
        #expect(decoded.height == 9)
        #expect(provider.requestedTypes == [.png])
    }
}

private final class TrackingPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
    let pngData: Data
    private(set) var requestedTypes: [NSPasteboard.PasteboardType] = []

    init(pngData: Data) {
        self.pngData = pngData
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        requestedTypes.append(type)
        if type == .png {
            item.setData(pngData, forType: .png)
        }
    }
}
