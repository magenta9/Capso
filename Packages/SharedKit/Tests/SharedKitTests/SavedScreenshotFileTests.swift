import CapsoTestSupport
import Darwin
import Foundation
import Testing
@testable import SharedKit

@Suite("SavedScreenshotFile")
struct SavedScreenshotFileTests {
    @Test("A receipt survives publication but rejects same-size edits with restored mtime", arguments: [false, true])
    func rejectsRewrittenFileWithRestoredTimestamp(overwrite: Bool) throws {
        try withTemporaryDirectory(prefix: "SavedScreenshotFileTests") { root in
            let url = root.url(named: "Shot.png")
            if overwrite { try Data([0]).write(to: url) }
            let destination = overwrite ? ScreenshotFileDestination(chosen: url) : .init(suggested: url)
            let written = try destination.write(Data([1]))
            let adopted = try #require(SavedScreenshotFile(url))
            let choice = ScreenshotFileDestination(chosen: url)
            #expect(written.currentURL == url)
            #expect(adopted == written)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: Data([2]))
            try #require(futimens(handle.fileDescriptor, [info.st_atimespec, info.st_mtimespec]) == 0)
            try handle.close()
            #expect(DeliveryFileIdentity.of(url) == written.identity)
            #expect(written.currentURL == nil)
            #expect(adopted.currentURL == nil)
            #expect(throws: CocoaError(.fileWriteFileExists)) { try choice.write(Data([3])) }
            #expect(try Data(contentsOf: url) == Data([2]))
        }
    }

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
