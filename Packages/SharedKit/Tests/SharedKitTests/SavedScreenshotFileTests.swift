import CapsoTestSupport
import Foundation
import Testing
@testable import SharedKit

@Suite("SavedScreenshotFile")
struct SavedScreenshotFileTests {
    @Test("Save As cannot replace a directory and its contents")
    func preservesDirectory() throws {
        try withTemporaryDirectory(prefix: "SavedScreenshotFileTests") { root in
            let folder = try root.makeSubdirectory(named: "Shot.png")
            let original = folder.appendingPathComponent("original")
            try Data([1]).write(to: original)

            #expect(throws: CocoaError.self) {
                _ = try ScreenshotFileDestination(chosen: folder).write(Data([2]))
            }
            #expect(try Data(contentsOf: original) == Data([1]))
        }
    }

    @Test("Automatic saves avoid collisions and Save As replaces only the chosen file")
    func publishesDistinctFiles() throws {
        try withTemporaryDirectory(prefix: "SavedScreenshotFileTests") { root in
            let url = root.url(named: "Shot.png")
            let original = try ScreenshotFileDestination(suggested: url).write(Data([1]))
            let numbered = try ScreenshotFileDestination(suggested: url).write(Data([2]))
            #expect(original.currentURL == url)
            #expect(numbered.currentURL?.lastPathComponent == "Shot 2.png")
            #expect(try Data(contentsOf: url) == Data([1]))

            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
            let chosen = try ScreenshotFileDestination(chosen: url).write(Data([3]))
            #expect(original.currentURL == nil)
            #expect(chosen.currentURL == url)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.posixPermissions] as? Int == 0o640)
            #expect(try Data(contentsOf: url) == Data([3]))
            #expect(try Data(contentsOf: #require(numbered.currentURL)) == Data([2]))
        }
    }

    @Test("Save As refuses a new or rewritten destination after confirmation", arguments: [false, true])
    func refusesChangedDestination(existing: Bool) throws {
        try withTemporaryDirectory(prefix: "SavedScreenshotFileTests") { root in
            let url = root.url(named: "Shot.png")
            if existing { try Data([1]).write(to: url) }
            let chosen = ScreenshotFileDestination(chosen: url)
            try Data([2]).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-120)], ofItemAtPath: url.path
            )

            #expect(throws: CocoaError(.fileWriteFileExists)) { try chosen.write(Data([3])) }
            #expect(try Data(contentsOf: url) == Data([2]))
            #expect(try FileManager.default.contentsOfDirectory(atPath: root.url.path) == ["Shot.png"])
        }
    }
}
