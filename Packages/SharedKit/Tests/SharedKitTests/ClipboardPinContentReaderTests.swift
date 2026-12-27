import AppKit
import CapsoTestSupport
import Testing
import Vision
@testable import SharedKit

@Suite("ClipboardPinContentReader")
struct ClipboardPinContentReaderTests {
    @Test("keeps clipboard images at their original pixel dimensions")
    @MainActor
    func keepsClipboardImages() throws {
        let pasteboard = makePasteboard()
        let source = try makeImage(width: 11, height: 7)
        pasteboard.writeObjects([NSImage(cgImage: source, size: NSSize(width: source.width, height: source.height))])

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected the clipboard image, got \(result)")
            return
        }
        #expect(image.width == 11)
        #expect(image.height == 7)
    }

    @Test("renderAsync decodes clipboard images off main thread with matching dimensions")
    @MainActor
    func renderAsyncDecodesClipboardImage() async throws {
        let pasteboard = makePasteboard()
        let source = try makeImage(width: 19, height: 13)
        let pngData = try #require(ImageUtilities.pngData(from: source))
        pasteboard.setData(pngData, forType: .png)

        let result = await ClipboardPinContentReader.renderAsync(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected the clipboard image, got \(result)")
            return
        }
        #expect(image.width == 19)
        #expect(image.height == 13)
    }

    @Test("renderAsync loads image file URLs off main thread")
    @MainActor
    func renderAsyncLoadsImageFileURL() async throws {
        try await withTemporaryDirectory(prefix: "CapsoClipboardPinAsync") { dir in
            let url = dir.url(named: "sample.png")
            let source = try makeImage(width: 17, height: 11)
            let pngData = try #require(ImageUtilities.pngData(from: source))
            try pngData.write(to: url)

            let pasteboard = makePasteboard()
            pasteboard.writeObjects([url as NSURL])

            let result = await ClipboardPinContentReader.renderAsync(from: pasteboard)

            guard case let .image(image) = result else {
                Issue.record("Expected the clipboard file image, got \(result)")
                return
            }
            #expect(image.width == 17)
            #expect(image.height == 11)
        }
    }

    @Test("renderAsync does not read newer clipboard image B when clipboard changes mid-decode")
    @MainActor
    func renderAsyncDoesNotMixWithNewerClipboardImage() async throws {
        let pasteboard = makePasteboard()
        // Clipboard A has corrupted PNG data and a secondary TIFF type.
        let itemA = NSPasteboardItem()
        itemA.setData(Data([0x01, 0x02, 0x03]), forType: .png)
        itemA.setData(Data([0x04, 0x05, 0x06]), forType: .tiff)
        pasteboard.writeObjects([itemA])

        let imageB = try makeImage(width: 23, height: 17)
        let pngB = try #require(ImageUtilities.pngData(from: imageB))
        nonisolated(unsafe) let targetPasteboard = pasteboard

        let result = await ClipboardPinContentReader.renderAsync(
            from: pasteboard,
            visibleFrame: nil,
            priority: .userInitiated,
            readFileOverride: nil
        ) { _ in
            await MainActor.run {
                targetPasteboard.clearContents()
                targetPasteboard.setData(pngB, forType: .png)
                targetPasteboard.setData(pngB, forType: .tiff)
                targetPasteboard.setString("<p>new html B</p>", forType: .html)
            }
            return nil
        }

        guard case .unsupported = result else {
            Issue.record("Expected .unsupported instead of mixing clipboard B, got \(result)")
            return
        }
    }

    @Test("renderAsync selects highest-priority PNG without materializing lazy TIFF")
    @MainActor
    func renderAsyncDoesNotMaterializeTIFFWhenPNGSucceeds() async throws {
        let pasteboard = makePasteboard()
        let source = try makeImage(width: 21, height: 15)
        let pngData = try #require(ImageUtilities.pngData(from: source))
        let provider = PinTrackingPasteboardProvider(pngData: pngData)
        let item = NSPasteboardItem()
        item.setDataProvider(provider, forTypes: [.png, .tiff])
        pasteboard.writeObjects([item])

        let result = await ClipboardPinContentReader.renderAsync(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected PNG image, got \(result)")
            return
        }
        #expect(image.width == 21)
        #expect(image.height == 15)
        #expect(provider.requestedTypes == [.png])
    }

    @Test("rejects image dimensions that exceed the clipboard pin memory budget")
    @MainActor
    func validatesImageDimensions() {
        #expect(ClipboardPinContentReader.isSafeImageDimensions(width: 6_016, height: 3_384))
        #expect(!ClipboardPinContentReader.isSafeImageDimensions(width: 50_000, height: 50_000))
        #expect(!ClipboardPinContentReader.isSafeImageDimensions(width: .max, height: 2))
        #expect(!ClipboardPinContentReader.isSafeImageDimensions(width: 0, height: 100))
    }

    @Test("renders hexadecimal clipboard colors as color cards")
    @MainActor
    func rendersHexColorCard() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("#00FF80", forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected a color card, got \(result)")
            return
        }
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(image.bitsPerComponent == 8)
        #expect(try rgbaPixel(in: image, x: 10, y: 10) == [0, 255, 128, 255])
    }

    @Test("renders color card labels upright")
    @MainActor
    func rendersColorLabelsUpright() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("#00FF80", forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected a color card, got \(result)")
            return
        }
        let recognized = try recognizedText(in: image)
        #expect(recognized.contains("00FF80"))
    }

    @Test("renders integer RGB clipboard colors as color cards")
    @MainActor
    func rendersIntegerRGBColorCard() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("rgb(255, 0, 128)", forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected a color card, got \(result)")
            return
        }
        #expect(try rgbaPixel(in: image, x: 10, y: 10) == [255, 0, 128, 255])
    }

    @Test("renders normalized RGB clipboard colors as color cards")
    @MainActor
    func rendersNormalizedRGBColorCard() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("1, 0.5, 0", forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected a color card, got \(result)")
            return
        }
        #expect(try rgbaPixel(in: image, x: 10, y: 10) == [255, 128, 0, 255])
    }

    @Test("preserves RTF font and color attributes")
    @MainActor
    func preservesRTFAttributes() throws {
        let pasteboard = makePasteboard()
        let source = NSAttributedString(
            string: "Styled text",
            attributes: [
                .font: NSFont.systemFont(ofSize: 26, weight: .bold),
                .foregroundColor: NSColor.systemRed,
            ]
        )
        let data = try source.data(
            from: NSRange(location: 0, length: source.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        pasteboard.setData(data, forType: .rtf)

        let parsed = try #require(ClipboardPinContentReader.attributedText(from: pasteboard))
        let font = try #require(parsed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let color = try #require(parsed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)

        #expect(font.pointSize == 26)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(color.usingColorSpace(.sRGB) == NSColor.systemRed.usingColorSpace(.sRGB))
    }

    @Test("renders RTF clipboard content as a pin image")
    @MainActor
    func rendersRTF() throws {
        let pasteboard = makePasteboard()
        let source = NSAttributedString(
            string: Array(repeating: "Styled text", count: 10).joined(separator: "\n"),
            attributes: [.font: NSFont.systemFont(ofSize: 42, weight: .bold)]
        )
        let data = try source.data(
            from: NSRange(location: 0, length: source.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        pasteboard.setData(data, forType: .rtf)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected rendered RTF content, got \(result)")
            return
        }
        #expect(image.height > 400)
    }

    @Test("reads RTFD clipboard content")
    @MainActor
    func readsRTFD() throws {
        let pasteboard = makePasteboard()
        let source = NSAttributedString(string: "RTFD content")
        let data = try source.data(
            from: NSRange(location: 0, length: source.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
        pasteboard.setData(data, forType: .rtfd)

        let parsed = try #require(ClipboardPinContentReader.attributedText(from: pasteboard))

        #expect(parsed.string == "RTFD content")
    }

    @Test("ignores empty rich text when the clipboard also contains an image")
    @MainActor
    func emptyRichTextFallsBackToImage() throws {
        let source = try makeImage(width: 11, height: 7)
        let pngData = try #require(ImageUtilities.pngData(from: source))
        let blank = NSAttributedString(string: " \n ")
        let rtfData = try blank.data(
            from: NSRange(location: 0, length: blank.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        let item = NSPasteboardItem()
        item.setData(rtfData, forType: .rtf)
        item.setData(pngData, forType: .png)
        let pasteboard = makePasteboard()
        pasteboard.writeObjects([item])

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected the clipboard image, got \(result)")
            return
        }
        #expect(image.width == 11)
        #expect(image.height == 7)
    }

    @Test("converts HTML locally without retaining remote resources or scripts")
    @MainActor
    func convertsHTMLSafely() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString(
            #"<p>Hello <strong>world</strong></p><img src="https://example.invalid/pixel.png"><p>Second &amp; third</p><script>bad()</script>"#,
            forType: .html
        )

        let text = try #require(ClipboardPinContentReader.htmlText(from: pasteboard))

        #expect(text == "Hello world\nSecond & third")
        #expect(!text.contains("https://"))
        #expect(!text.contains("bad()"))
    }

    @Test("decodes adversarial HTML entities within a bounded time")
    @MainActor
    func decodesHTMLEntitiesInLinearTime() throws {
        let pasteboard = makePasteboard()
        let html = "<p>\(String(repeating: "&", count: 50_000));</p>"
        pasteboard.setString(html, forType: .html)
        let clock = ContinuousClock()

        let duration = try clock.measure {
            _ = try #require(ClipboardPinContentReader.htmlText(from: pasteboard))
        }

        #expect(duration < .seconds(1))
    }

    @Test("describes every copied file instead of choosing the first one")
    @MainActor
    func describesFileLists() throws {
        try withTemporaryDirectory(prefix: "CapsoClipboardPinTests") { dir in
            let first = dir.url(named: "notes.txt")
            let second = dir.url(named: "archive.zip")
            try Data("notes".utf8).write(to: first)
            try Data("archive".utf8).write(to: second)
            let pasteboard = makePasteboard()
            pasteboard.writeObjects([first as NSURL, second as NSURL])

            let text = try #require(ClipboardPinContentReader.fileListText(from: pasteboard))

            #expect(text.contains("notes.txt"))
            #expect(text.contains("archive.zip"))
            #expect(text.contains(first.path))
            #expect(text.contains(second.path))

            guard case .image = ClipboardPinContentReader.render(from: pasteboard) else {
                Issue.record("Expected the copied file list to render as a pin image")
                return
            }
        }
    }

    @Test("loads an image from a copied plain file path")
    @MainActor
    func loadsImagePathString() throws {
        try withTemporaryDirectory(prefix: "CapsoClipboardPin") { dir in
            let url = dir.url(named: "sample.png")
            let source = try makeImage(width: 13, height: 9)
            let data = try #require(NSBitmapImageRep(cgImage: source).representation(using: .png, properties: [:]))
            try data.write(to: url)
            let pasteboard = makePasteboard()
            pasteboard.setString(url.path, forType: .string)

            let result = ClipboardPinContentReader.render(from: pasteboard)

            guard case let .image(image) = result else {
                Issue.record("Expected the copied image path to load, got \(result)")
                return
            }
            #expect(image.width == 13)
            #expect(image.height == 9)
        }
    }

    @Test("does not open arbitrary file paths as images")
    @MainActor
    func rejectsUnsupportedImagePathExtension() throws {
        try withTemporaryDirectory(prefix: "CapsoClipboardPin") { dir in
            let url = dir.url(named: "sample.txt")
            let source = try makeImage(width: 13, height: 9)
            let data = try #require(NSBitmapImageRep(cgImage: source).representation(using: .png, properties: [:]))
            try data.write(to: url)
            let pasteboard = makePasteboard()
            pasteboard.setString(url.path, forType: .string)

            let result = ClipboardPinContentReader.render(from: pasteboard)

            guard case let .image(image) = result else {
                Issue.record("Expected the path to render as text, got \(result)")
                return
            }
            #expect(image.width >= 320)
            #expect(image.height >= 100)
        }
    }

    @Test("rejects oversized text clipboard content")
    @MainActor
    func rejectsOversizedText() {
        let pasteboard = makePasteboard()
        pasteboard.setString(String(repeating: "x", count: 100_001), forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case .tooLarge = result else {
            Issue.record("Expected oversized clipboard content, got \(result)")
            return
        }
    }

    @Test("rejects rich text that expands beyond the text limit")
    @MainActor
    func rejectsExpandedRichText() throws {
        let source = NSAttributedString(string: String(repeating: "A", count: 100_001))
        let data = try source.data(
            from: NSRange(location: 0, length: source.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]
        )
        let item = NSPasteboardItem()
        item.setData(data, forType: .rtf)
        item.setString("short fallback", forType: .string)
        let pasteboard = makePasteboard()
        pasteboard.writeObjects([item])

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case .tooLarge = result else {
            Issue.record("Expected expanded rich text to be rejected, got \(result)")
            return
        }
    }

    @Test("rejects HTML that expands beyond the text limit")
    @MainActor
    func rejectsExpandedHTML() {
        let item = NSPasteboardItem()
        item.setString("<p>\(String(repeating: "A", count: 100_001))</p>", forType: .html)
        item.setString("short fallback", forType: .string)
        let pasteboard = makePasteboard()
        pasteboard.writeObjects([item])

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case .tooLarge = result else {
            Issue.record("Expected expanded HTML to be rejected, got \(result)")
            return
        }
    }

    @Test("renders plain text clipboard content as a pin image")
    @MainActor
    func rendersPlainText() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("First line\nSecond line", forType: .string)

        let result = ClipboardPinContentReader.render(
            from: pasteboard,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 900)
        )

        guard case let .image(image) = result else {
            Issue.record("Expected a rendered pin image, got \(result)")
            return
        }
        #expect(image.width >= 300)
        #expect(image.height >= 100)
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(image.bitsPerComponent == 8)
    }

    @Test("renders clipboard text upright")
    @MainActor
    func rendersTextUpright() throws {
        let pasteboard = makePasteboard()
        pasteboard.setString("CAPSO UPRIGHT 123", forType: .string)

        let result = ClipboardPinContentReader.render(from: pasteboard)

        guard case let .image(image) = result else {
            Issue.record("Expected rendered clipboard text, got \(result)")
            return
        }
        let recognized = try recognizedText(in: image)
        #expect(recognized.contains("CAPSO UPRIGHT 123"))
    }

    @Test("long plain text lets the next main task run and keeps the original pasteboard snapshot")
    @MainActor
    func rendersLongTextAsynchronously() async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        pasteboard.setString(String(repeating: "中\n", count: 60), forType: .string)
        let next = Task { @MainActor in
            pasteboard.clearContents()
            pasteboard.setString("#00FF80", forType: .string)
            return ContinuousClock.now
        }

        let result = await ClipboardPinContentReader.renderAsync(from: pasteboard, visibleFrame: frame)
        let finished = ContinuousClock.now
        #expect(await next.value < finished)
        guard case let .image(image) = result else {
            Issue.record("Expected the original text card, got \(result)")
            return
        }
        #expect(image.width == 320)
        let font = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        #expect(image.height == Int(ceil(60 * lineHeight + 48)))
        let lastLine = CGRect(x: 26, y: 24 + 59 * lineHeight, width: 24, height: lineHeight)
        let glyph = try #require(image.cropping(to: lastLine))
        let background = try #require(image.cropping(to: lastLine.offsetBy(dx: 100, dy: 0)))
        #expect(maxChannelDifference(glyph, background) > 0)
    }

    @Test("plain text retains native wrapping, paragraph direction and fallback fonts", arguments: [
        ("Capso records a screenshot. 这是一句普通的中文说明，用于演示长文在屏幕上的排版。", 600),
        ("中文🙂 Hello, 👩🏽‍💻 family 👨‍👩‍👧‍👦! 今日は 👨‍⚕️\nDéjà vu!\n🇺🇸 🚀 👩‍👩‍👦 🌏", 595),
        ("Test שלום 👋 שלום\n中文 العربية\nשלושה 🌸日本語\nمرحبا بالعالم\nשורה אחרונה", 600),
        ("Alpha\tBeta\r\n\r\nGamma\u{2028}Delta\u{2029}最后一行。", 595),
        ("שלום\tthe title is\texample\t바 탁\texamplefffffffffffff", 600),
        (Array(repeating: "कृपया अपना नाम लिखें।", count: 37).joined(separator: "\n"), 595),
        (String(repeating: "ABCDEFGH", count: 24), 600),
        ("שלום\n" + String(repeating: "x\n", count: 11) + "（1）请仔细阅读相关说明，确认后再继续。", 464),
        ("（1）请仔细阅读相关说明，确认后再继续。\n" + String(repeating: "x\n", count: 36) + "שלום", 475),
        ("\u{200E}\n" + String(repeating: "x\n", count: 36) + "（1）请仔细阅读相关说明，确认后再继续。", 475),
        (Array(repeating: "שלום（1）请仔细阅读相关说明，确认后再继续。", count: 25).joined(separator: "\n"), 1_440),
    ] as [(String, CGFloat)])
    @MainActor
    func preservesPlainTextLayout(_ text: String, _ screenWidth: CGFloat) async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(text, forType: .string)
        let frame = CGRect(x: 0, y: 0, width: screenWidth, height: 900)
        let reference = try nativeTextCard(text, frame: frame)
        let result = await ClipboardPinContentReader.renderAsync(from: pasteboard, visibleFrame: frame)
        guard case let .image(image) = result else {
            Issue.record("Expected a rendered pin image, got \(result)")
            return
        }
        #expect(image.colorSpace?.name == CGColorSpace.sRGB)
        #expect(image.bitsPerComponent == 8)
        #expect(maxChannelDifference(image, reference) <= 1)
    }

    @Test("cropped plain text keeps the widest line below the crop in the card width", arguments: [
        "X\n", "X\tY\n",
    ])
    @MainActor
    func preservesCroppedTextGeometry(_ line: String) async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        let frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let wideLine = String(repeating: "W", count: 48)
        let text = String(repeating: line, count: 450) + wideLine
        pasteboard.setString(text, forType: .string)
        let result = await ClipboardPinContentReader.renderAsync(from: pasteboard, visibleFrame: frame)
        let reference = try nativeTextCard(text, frame: frame)
        guard case let .image(image) = result else {
            Issue.record("Expected a cropped pin image, got \(result)")
            return
        }
        let font = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        #expect(image.width == Int(ceil((wideLine as NSString).size(withAttributes: [.font: font]).width + 52)))
        #expect(image.height == 8_000)
        let bottom = CGRect(x: 0, y: 7_900, width: image.width, height: 100)
        let crop = try #require(image.cropping(to: bottom))
        let expectedCrop = try #require(reference.cropping(to: bottom))
        #expect(maxChannelDifference(crop, expectedCrop) <= 1)
    }

    @Test("the card includes the last visible glyph's descenders and excludes the next line's accents", arguments: [
        "x\nẤ", "ဂွိ\nx", "ဂွိ\nẤ", "ဂွိ", "ဂွိ\nẤ\n" + String(repeating: "W", count: 48),
    ])
    @MainActor
    func preservesLastVisibleLine(_ end: String) async throws {
        let frame = CGRect(x: 0, y: 0, width: 780, height: 900)
        let font = NSFont.monospacedSystemFont(ofSize: 18, weight: .regular)
        let lines = Int(7_952 / NSLayoutManager().defaultLineHeight(for: font))
        let text = String(repeating: "x\n", count: lines - 1) + end
        let reference = try nativeTextCard(text, frame: frame)
        let card = ClipboardPinTextCard(visibleFrame: frame)
        let image = try #require(await card.renderAsync(text))
        #expect(image.width == reference.width)
        #expect(image.height == reference.height)
        let bottom = CGRect(x: 0, y: image.height - 100, width: image.width, height: 100)
        let actual = try #require(image.cropping(to: bottom))
        let expected = try #require(reference.cropping(to: bottom))
        #expect(maxChannelDifference(actual, expected) <= 1)
    }

    @Test("long native lines keep joined emoji, tab stops and rounded screen widths")
    @MainActor
    func preservesLongParagraphs() async throws {
        let tabbed = "Office visit 83 is a final test.\tRemember to call before opening these cases.  "
        let samples: [(String, CGFloat)] = [
            (String(repeating: "👩🏾‍💻", count: 2_200), 1_440),
            (String(repeating: tabbed, count: 200) + "end", 1_440),
            (String(repeating: "🇨🇳ð🇪🇺🇺🇸🇯🇵🌏", count: 700), 464),
        ]
        for (text, width) in samples {
            let frame = CGRect(x: 0, y: 0, width: width, height: 900)
            let reference = try nativeTextCard(text, frame: frame)
            let image = try #require(await ClipboardPinTextCard(visibleFrame: frame).renderAsync(text))
            #expect(image.width == reference.width)
            #expect(image.height == reference.height)
            let expected = try #require(reference.dataProvider?.data) as Data
            let actual = try #require(image.dataProvider?.data) as Data
            #expect(actual == expected)
        }
    }

    @Test("fallback glyphs blend directly into the dark card background", arguments: ["글꼴", "ගෙදර"])
    @MainActor
    func preservesDarkTextBlending(_ title: String) async throws {
        let text = title + "\n" + String(repeating: "x\n", count: 11) + "（1）请仔细阅读相关说明，确认后再继续。"
        let frame = CGRect(x: 0, y: 0, width: 475, height: 900)
        let dark = try #require(NSAppearance(named: .darkAqua))
        var snapshot: (ClipboardPinTextCard, CGImage)?
        dark.performAsCurrentDrawingAppearance {
            if let reference = try? nativeTextCard(text, frame: frame) {
                snapshot = (ClipboardPinTextCard(visibleFrame: frame), reference)
            }
        }
        let (card, reference) = try #require(snapshot)
        let image = try #require(await card.renderAsync(text))
        #expect(maxChannelDifference(image, reference) == 0)
    }

    @Test("wrapped tabs and discretionary hyphens keep the last line", arguments: ["\t", "\u{00AD}"])
    @MainActor
    func preservesLineBreakContent(_ separator: String) async throws {
        for (length, count) in [(66, 193), (67, 190)] {
            let run = String(repeating: "a", count: length) + separator
            let text = String(repeating: run, count: count) + "end"
            try await checkNativeClipboardCard(text, screenWidth: 1_440)
        }
    }

    @Test("a run of regional indicators keeps its preceding shaping context")
    @MainActor
    func preservesRegionalIndicatorContext() async throws {
        let text = "👉🏻 " + String(repeating: "🇺🇸", count: 3_100) + "end"
        try await checkNativeClipboardCard(text, screenWidth: 1_440)
    }

    @Test("preceding paragraphs affect CJK wrapping and visibility of the final flag", arguments: [1, 2, 377])
    @MainActor
    func preservesCJKWrapping(_ lines: Int) async throws {
        let prefix = lines == 1 ? "xx\n" : String(repeating: "x\r\n", count: lines)
        let text = prefix + "【a" + String(repeating: "中", count: 40) + "🇨🇳"
        try await checkNativeClipboardCard(text, screenWidth: 1_440, cropped: lines == 377)
    }

    @Test("identical right-to-left paragraphs retain the native emoji order", arguments: ["\r", "\n", "\r\n"])
    @MainActor
    func preservesRepeatedParagraphDirection(_ separator: String) async throws {
        try await checkNativeClipboardCard("😀שלום" + separator + "😀שלום", screenWidth: 1_440)
    }

    @Test("repeated Lao syllables keep native line breaks", arguments: [6_144, 6_145])
    @MainActor
    func preservesLaoLineBreaks(_ count: Int) async throws {
        let text = String(repeating: "\u{0EAA}\u{0EB9}", count: count)
        try await checkNativeClipboardCard(text, screenWidth: 1_440)
    }

    @Test("alternating short and long cards preserves the same system font on both workers")
    @MainActor
    func preservesFontAcrossWorkers() async throws {
        let workers = ClipboardPinTextCard.Workers()
        let short = "Design and screenshot 42"
        let long = "Title\n" + String(repeating: "A", count: 84)
        let boundary = String(repeating: "💻", count: 32)
        #expect(workers.executor(for: short) !== workers.executor(for: long))
        #expect(workers.executor(for: boundary) === workers.executor(for: short))
        #expect(workers.executor(for: boundary + "x") === workers.executor(for: long))
        for text in [short, long, boundary, boundary + "x"] {
            try await checkNativeClipboardCard(text, screenWidth: 1_440)
        }
    }

    @MainActor
    private func checkNativeClipboardCard(_ text: String, screenWidth: CGFloat, cropped: Bool = false) async throws {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(text, forType: .string)
        let frame = CGRect(x: 0, y: 0, width: screenWidth, height: 900)
        let reference = try nativeTextCard(text, frame: frame)
        #expect((reference.height == 8_000) == cropped)
        let expected = try #require(reference.dataProvider?.data) as Data
        let synchronous = ClipboardPinContentReader.render(from: pasteboard, visibleFrame: frame)
        let asynchronous = await ClipboardPinContentReader.renderAsync(from: pasteboard, visibleFrame: frame)
        for result in [synchronous, asynchronous] {
            guard case let .image(image) = result else {
                Issue.record("Expected a plain text pin")
                continue
            }
            #expect(image.width == reference.width)
            #expect(image.height == reference.height)
            let actual = try #require(image.dataProvider?.data) as Data
            let samePixels = actual == expected
            #expect(samePixels)
        }
    }

    @Test("cancelled plain text rendering does not deliver a stale card")
    @MainActor
    func cancelsPlainTextRendering() async {
        let pasteboard = makePasteboard()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString(String(repeating: "中\n", count: 60), forType: .string)
        let render = Task { @MainActor in
            await ClipboardPinContentReader.renderAsync(from: pasteboard)
        }
        render.cancel()
        guard case .unsupported = await render.value else {
            Issue.record("Expected cancellation to discard the rendered card")
            return
        }
    }

    @Test("a short card finishes while a cancelled long card is busy and its queued replacement never starts")
    func rendersShortPinWhileLongPinIsCancelling() async throws {
        let workers = ClipboardPinTextCard.Workers()
        let text = String(repeating: "👩🏾‍💻", count: 12_000)
        let longWorker = workers.executor(for: text)
        let started = AsyncSignal()
        let release = DispatchSemaphore(value: 0)
        let frame = CGRect(x: 0, y: 0, width: 1_440, height: 900)
        let (busyCard, card, reference) = try await MainActor.run {
            let busyCard = ClipboardPinTextCard(visibleFrame: frame) { _ in
                #expect(!Thread.isMainThread)
                started.signal()
                if release.wait(timeout: .now() + 10) == .timedOut {
                    Issue.record("The short card waited for the busy worker")
                }
            }
            return (busyCard, ClipboardPinTextCard(visibleFrame: frame), try nativeTextCard("Latest", frame: frame))
        }
        let running = Task { await busyCard.renderAsync(text, workers: workers) }
        do {
            defer {
                running.cancel()
                release.signal()
            }
            try #require(try await started.wait(timeout: .seconds(5)))
            running.cancel()

            let queued = Task { await card.renderAsync(text, workers: workers) }
            defer { queued.cancel() }
            try #require(try await waitUntil {
                await longWorker.stats().queuedWaiters == 1
            })
            queued.cancel()
            #expect(await queued.value == nil)

            let image = try #require(await card.renderAsync("Latest", workers: workers))
            #expect(maxChannelDifference(image, reference) == 0)
            #expect(await longWorker.stats().activeOperations == 1)
        }
        #expect(await running.value == nil)
        let finishedOnce = BoundedBlockingExecutor.Stats(
            activeOperations: 0, peakConcurrentOperations: 1, totalExecutedOperations: 1, queuedWaiters: 0
        )
        #expect(await longWorker.stats() == finishedOnce)
        #expect(await workers.executor(for: "Latest").stats() == finishedOnce)
    }

    @MainActor
    private func nativeTextCard(_ text: String, frame: CGRect) throws -> CGImage {
        // Use UTF-16 backing for AppKit's repeated regional-indicator lookups.
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .regular),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: NSParagraphStyle.default,
        ])
        return try #require(ClipboardPinTextCard(visibleFrame: frame).render(attributed))
    }

    private func recognizedText(in image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string.uppercased() }
            .joined(separator: " ")
    }

    private func makePasteboard() -> NSPasteboard {
        makeTestPasteboard(prefix: "CapsoClipboardPinContentReaderTests")
    }

    private func makeImage(width: Int, height: Int) throws -> CGImage {
        try makeSolidImage(width: width, height: height, red: 0.2, green: 0.4, blue: 0.8)
    }

    private func rgbaPixel(in image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        #expect(image.bitsPerPixel == 32)
        let px = samplePixel(image, x: x, y: y)
        return [px.r, px.g, px.b, px.a]
    }
}

private final class PinTrackingPasteboardProvider: NSObject, NSPasteboardItemDataProvider {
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
