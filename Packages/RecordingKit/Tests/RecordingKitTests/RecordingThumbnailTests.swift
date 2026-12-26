import AVFoundation
import CapsoTestSupport
import CoreGraphics
import CoreMedia
import Foundation
import Testing

@testable import RecordingKit

@Suite("RecordingThumbnail", .serialized)
struct RecordingThumbnailTests {
    @Test("Formats duration and file size consistently")
    func formatsDurationAndFileSize() {
        #expect(RecordingThumbnail.formattedDuration(0) == "0:00")
        #expect(RecordingThumbnail.formattedDuration(5) == "0:05")
        #expect(RecordingThumbnail.formattedDuration(125) == "2:05")
        #expect(RecordingThumbnail.formattedDuration(3661) == "61:01")
        #expect(!RecordingThumbnail.formattedFileSize(0).isEmpty)
        #expect(!RecordingThumbnail.formattedFileSize(1_500_000).isEmpty)
    }

    @Test("Returns exact file size for existing file and 0 for missing file")
    func fileSizeForExistingAndMissingFile() throws {
        try withTemporaryDirectory(prefix: "recording-thumb-size") { dir in
            let missing = dir.url(named: "does-not-exist.mov")
            #expect(RecordingThumbnail.fileSize(at: missing) == 0)

            let payload = Data(repeating: 0xAB, count: 4096)
            let fileURL = dir.url(named: "sample file.mov")
            try payload.write(to: fileURL)
            #expect(RecordingThumbnail.fileSize(at: fileURL) == 4096)
        }
    }

    @Test("Extracts an upright thumbnail from a video file and returns nil for missing file", .timeLimit(.minutes(1)))
    func extractsThumbnailApplyingPreferredTransform() async throws {
        try await withTemporaryDirectory(prefix: "recording-thumb-extract") { dir in
            let missing = dir.url(named: "missing.mov")
            let missingImage = await RecordingThumbnail.extractThumbnail(from: missing)
            #expect(missingImage == nil)

            // 160x120 rotated 90 degrees -> upright portrait 120x160.
            let rotated = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 120, ty: 0)
            let source = try await makeVideoFile(
                url: dir.url(named: "portrait.mov"),
                width: 160,
                height: 120,
                duration: 1.0,
                color: .red,
                transform: rotated
            )

            let thumb = try #require(await RecordingThumbnail.extractThumbnail(from: source))
            #expect(thumb.width == 120)
            #expect(thumb.height == 160)

            let pixel = sampleCenterRGBA(thumb)
            #expect(pixel.r > 200)
            #expect(pixel.g < 40)
            #expect(pixel.b < 40)
        }
    }
}
