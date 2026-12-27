import CapsoTestSupport
import Foundation
import SharedKit
import Testing

struct ScreenshotFilePublicationCheckTests {
    @Test("Save As preserves a file installed during the publication check", arguments: [true, false])
    func preservesReplacementDuringCheck(existing: Bool) throws {
        try withTemporaryDirectory(prefix: "ScreenshotFilePublication") { root in
            let url = root.url(named: "Shot.png")
            if existing { try Data([1]).write(to: url) }
            let chosen = ScreenshotFileDestination(chosen: url)
            let replacement = Data([2])
            var external: SavedScreenshotFile?

            #expect(throws: CocoaError(.fileWriteFileExists)) {
                try chosen.write(Data([3])) {
                    try replacement.write(to: url, options: .atomic)
                    external = SavedScreenshotFile(url)
                }
            }

            let owner = try #require(external)
            #expect(owner.currentURL == url)
            #expect(try Data(contentsOf: url) == replacement)
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path) == ["Shot.png"])
        }
    }

    @Test("Save As rejects an obsolete choice before invoking the publication check")
    func rejectsObsoleteChoiceBeforeCheck() throws {
        try withTemporaryDirectory(prefix: "ScreenshotFilePublication") { root in
            let url = root.url(named: "Shot.png")
            try Data([1]).write(to: url)
            let chosen = ScreenshotFileDestination(chosen: url)
            try Data([2]).write(to: url, options: .atomic)
            #expect(throws: CocoaError(.fileWriteFileExists)) {
                try chosen.write(Data([3])) {
                    Issue.record("The confirmed file was already replaced")
                }
            }
            #expect(try Data(contentsOf: url) == Data([2]))
        }
    }

    @Test("Cancelling the publication check leaves the confirmed file untouched")
    func cancellationPreservesChoice() throws {
        try withTemporaryDirectory(prefix: "ScreenshotFilePublication") { root in
            let url = root.url(named: "Shot.png")
            let original = try ScreenshotFileDestination(suggested: url).write(Data([1]))
            let chosen = ScreenshotFileDestination(chosen: url)
            #expect(throws: CancellationError.self) {
                try chosen.write(Data([2])) { throw CancellationError() }
            }
            #expect(original.currentURL == url)
            #expect(try Data(contentsOf: url) == Data([1]))
        }
    }
}
