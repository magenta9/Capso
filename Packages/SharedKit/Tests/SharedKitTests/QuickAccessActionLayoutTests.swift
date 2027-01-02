import Testing
@testable import SharedKit

@Suite("Quick Access action layout")
struct QuickAccessActionLayoutTests {
    @Test("Core workflow remains one click without cloud sharing")
    func visibleActionsWithoutSharing() {
        #expect(QuickAccessActionLayout.visibleActions(sharingAvailable: false) == [
            .drag,
            .copy,
            .save,
            .annotate,
            .pin,
        ])
    }

    @Test("Cloud sharing adds Upload while intelligence actions stay in overflow")
    func visibleActionsWithSharing() {
        #expect(QuickAccessActionLayout.visibleActions(sharingAvailable: true) == [
            .drag,
            .copy,
            .save,
            .upload,
            .annotate,
            .pin,
        ])
        #expect(QuickAccessActionLayout.overflowActions == [.ocr, .translate])
    }

    @Test("Recording results only expose media actions and configured sharing")
    func recordingActions() {
        #expect(QuickAccessActionLayout.visibleActions(sharingAvailable: false, recording: true)
            == [.drag, .copy, .save, .play, .edit])
        #expect(QuickAccessActionLayout.visibleActions(sharingAvailable: true, recording: true)
            == [.drag, .copy, .save, .upload, .play, .edit])
    }

    @Test("Pages fit complete cards, put the newest first, and clamp when a page disappears")
    func paging() {
        #expect(QuickAccessStackGeometry.pageCapacity(visibleHeight: 120, cardHeight: 200) == 1)
        #expect(QuickAccessStackGeometry.pageCapacity(visibleHeight: 880, cardHeight: 200) == 4)
        #expect(QuickAccessStackGeometry.pageCapacity(visibleHeight: 600, cardHeight: 101) == 5)
        let first = QuickAccessStackGeometry.page(count: 7, capacity: 3, requested: 0)
        #expect(first.range == 4..<7)
        #expect(first.total == 3)
        let last = QuickAccessStackGeometry.page(count: 7, capacity: 3, requested: 4)
        #expect(last.index == 2)
        #expect(last.range == 0..<1)
        #expect(QuickAccessStackGeometry.page(count: 6, capacity: 3, requested: 2).range == 0..<3)
    }
}
