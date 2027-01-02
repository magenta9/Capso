import AppKit
import HistoryKit
import SharedKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class CaptureLocalizationTests: XCTestCase {
    func testPackagedCaptureAndTranslationStringsUseTheSelectedLanguage() throws {
        let bundle = Bundle.main
        let language = try XCTUnwrap(bundle.preferredLocalizations.first)
        let path = try XCTUnwrap(bundle.path(forResource: language, ofType: "lproj"))
        let resources = try XCTUnwrap(Bundle(path: path))
        let usage = "NSScreenCaptureUsageDescription"
        let consent = try XCTUnwrap(bundle.object(forInfoDictionaryKey: usage) as? String)
        XCTAssertFalse(consent.isEmpty)
        if language != "en" {
            XCTAssertEqual(consent, resources.localizedString(forKey: usage, value: nil, table: "InfoPlist"))
        }
        for key in [
            "Connect to the Internet to download the translation languages.", "Freeform",
            "No text to translate.", "Cloud API · Streaming", "TRANSLATION", "Follow", "Report",
            "Add Screenshots", "Add Screenshots to PDF", "Insert (%lld)", "Page %lld",
            "PDF import incomplete. Missing pages in \"%@\" (%@).",
            "Could not import image \"%@\".",
            "Incorrect password for \"%@\".", "Click Start, then scroll", "Start Capture",
        ] {
            let value = resources.localizedString(forKey: key, value: language == "en" ? key : "<missing>", table: nil)
            XCTAssertNotEqual(value, "<missing>", "\(language): \(key)")
            XCTAssertEqual(bundle.localizedString(forKey: key, value: nil, table: nil), value)
        }
    }

    func testPDFCollectionAndInsertHeadersFitTheirWindows() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let history = HistoryCoordinator(settings: AppSettings(defaults: defaults), openStore: {
            throw CocoaError(.fileReadNoSuchFile)
        })
        let collection = HistoryCollection(title: "Meeting notes")
        let detail = HistoryCollectionDetailView(
            collection: HistoryCollectionSummary(collection: collection, pageCount: 0, coverEntry: nil),
            coordinator: history
        )
        let sheet = AddScreenshotsToCollectionSheet(
            coordinator: history, collectionID: collection.id, defaultInsertIndex: 1, onDismiss: {}
        )
        XCTAssertLessThanOrEqual(NSHostingView(rootView: detail.headerBar.fixedSize()).fittingSize.width, 964)
        XCTAssertLessThanOrEqual(NSHostingView(rootView: sheet.header.fixedSize()).fittingSize.width, 600)
        let small = CGSize(width: 640, height: 600)
        XCTAssertLessThanOrEqual(NSHostingController(rootView: detail).sizeThatFits(in: small).width, small.width)
    }

    func testScrollingToolbarFitsBeforeAndDuringLongCaptures() {
        let model = ScrollCaptureViewModel()
        for capturing in [false, true] {
            model.isCapturing = capturing
            model.currentHeight = capturing ? 125_000 : 0
            model.frameCount = capturing ? 472 : 0
            let bar = ScrollCaptureControlsView(viewModel: model, onStart: {}, onCancel: {}, onFinish: { _ in })
            let host = NSHostingController(rootView: bar)
            for width in [304, 560] {
                let available = CGSize(width: CGFloat(width), height: LongCaptureLayout.barHeight)
                XCTAssertEqual(host.sizeThatFits(in: available), available)
            }
        }
    }
}
