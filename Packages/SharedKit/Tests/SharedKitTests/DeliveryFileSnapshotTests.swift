import Darwin
import Foundation
import Testing
@testable import SharedKit

@Suite("Recording file delivery")
struct DeliveryFileSnapshotTests {
    private func withFile(_ test: (DeliveryFileSnapshot, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("original.mov")
        try Data(repeating: 0x51, count: 131_077).write(to: source)
        try test(#require(DeliveryFileSnapshot(source)), folder.appendingPathComponent("output.mov"))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy {
            !$0.hasPrefix(".capso-copy-")
        })
    }

    @Test("Volumes without exclusive rename still deliver a verified file", arguments: [ENOTSUP, EOPNOTSUPP, EXDEV])
    func unsupportedRename(code: Int32) throws {
        try withFile { file, destination in
            let saved = try file.copy(to: destination) { _, _ in
                errno = code
                return -1
            }
            #expect(saved.currentURL == destination)
            #expect(try Data(contentsOf: destination) == Data(contentsOf: file.url))
            try Data([0x22]).write(to: destination, options: .atomic)
            saved.removeIfCurrent()
            #expect(saved.currentURL == nil)
            #expect(try Data(contentsOf: destination) == Data([0x22]))
        }
    }

    @Test("A short transfer cannot leave a partial export or a success receipt")
    func shortTransfer() throws {
        try withFile { file, destination in
            #expect(throws: CocoaError.self) {
                try file.copyExclusively(to: destination) { _, _ in }
            }
            #expect(!FileManager.default.fileExists(atPath: destination.path))
            #expect(file.currentURL != nil)
        }
    }

    @Test("A concurrent save on an unsupported volume keeps its name and contents")
    func collisionDuringFallback() throws {
        try withFile { file, destination in
            do {
                _ = try file.copy(to: destination) { _, target in
                    FileManager.default.createFile(atPath: target.path, contents: Data([42]))
                    errno = ENOTSUP
                    return -1
                }
                Issue.record("Overwrote a concurrent save")
            } catch CocoaError.fileWriteFileExists {}
            #expect(try Data(contentsOf: destination) == Data([42]))
        }
    }

    @Test("A failed transfer removes only its own partial file", arguments: [false, true])
    func failedTransfer(replaced: Bool) throws {
        try withFile { file, destination in
            do {
                _ = try file.copyExclusively(to: destination) { _, output in
                    try FileHandle(fileDescriptor: output, closeOnDealloc: false).write(contentsOf: Data([1]))
                    if replaced { try Data([42]).write(to: destination, options: .atomic) }
                    throw POSIXError(.ENOSPC)
                }
                Issue.record("Reported success after running out of space")
            } catch POSIXError.ENOSPC {}
            #expect(file.currentURL != nil)
            if replaced {
                #expect(try Data(contentsOf: destination) == Data([42]))
            } else {
                #expect(!FileManager.default.fileExists(atPath: destination.path))
            }
        }
    }

    @Test("A replacement at the source or target cannot become a delivery receipt", arguments: [false, true])
    func replacedDuringTransfer(source: Bool) throws {
        try withFile { file, destination throws in
            let replaced = source ? file.url : destination
            #expect(throws: CocoaError.self) {
                try file.copyExclusively(to: destination) { input, output in
                    try #require(fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA)) == 0)
                    try Data([42]).write(to: replaced, options: .atomic)
                }
            }
            let contents = try Data(contentsOf: replaced)
            #expect(contents == Data([42]))
            #expect(FileManager.default.fileExists(atPath: destination.path) == !source)
        }
    }
}
