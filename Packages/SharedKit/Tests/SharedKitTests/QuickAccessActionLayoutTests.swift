import Testing
@testable import SharedKit

@Suite("Quick Access action layout")
struct QuickAccessActionLayoutTests {
    @Test("Core workflow remains one click")
    func visibleActions() {
        #expect(QuickAccessActionLayout.visibleActions == [
            .annotate,
            .copy,
            .save,
            .drag,
            .pin,
        ])
        #expect(QuickAccessActionLayout.overflowActions == [.ocr, .translate])
    }
}
