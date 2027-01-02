@testable import SubtitleKit
import Testing

@Suite("Subtitle selection")
struct SubtitleBandTests {
    @Test("Invalid drag coordinates cannot change the selection or overflow the pixel range")
    func invalidDrag() {
        let band = SubtitleBand(frameHeight: 1000)
        #expect(band.dragged(from: .nan, to: 30, previewHeight: 250) == band)
        #expect(band.dragged(from: 250, to: .infinity, previewHeight: 250) == band)
        #expect(band.dragged(from: 250, to: 30, previewHeight: 0) == band)
        #expect(band.dragged(from: 200, to: -.greatestFiniteMagnitude, previewHeight: 250).rows == 0..<1000)
    }

    @Test("The handles use preview coordinates but select source pixels from the top")
    func adjustBand() {
        let band = SubtitleBand(frameHeight: 1000)
        #expect(band.rows == 800..<1000)
        let raised = band.dragged(from: 250, to: 230, previewHeight: 250)
        #expect(raised.rows == 800..<920)
        let moved = raised.dragged(from: 215, to: 300, previewHeight: 250)
        #expect(moved.rows == 880..<1000)
        let redrawn = moved.dragged(from: 60, to: 15, previewHeight: 250)
        #expect(redrawn.rows == 60..<240)
        #expect(redrawn.dragged(from: 15, to: -15, previewHeight: 250).rows == 0..<240)
    }
}
