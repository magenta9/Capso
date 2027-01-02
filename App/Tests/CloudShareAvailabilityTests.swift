import ShareKit
import SwiftUI
import XCTest
@testable import Capso

@MainActor
final class CloudShareAvailabilityTests: XCTestCase {
    func testShareShortcutChangesOnlyWhenTheServiceAppearsOrDisappears() {
        let availability = CloudShareAvailability()
        var registrations: [Bool] = []
        func refresh(_ coordinator: ShareCoordinator?) {
            availability.update(with: coordinator) { registrations.append($0) }
        }

        refresh(nil)
        refresh(ShareCoordinator(destination: DelayedUploadDestination()))
        refresh(ShareCoordinator(destination: DelayedUploadDestination()))
        refresh(nil)
        refresh(nil)
        refresh(ShareCoordinator(destination: DelayedUploadDestination()))
        XCTAssertEqual(registrations, [true, false, true])
    }

    func testOpenAutomationSheetAndCopyAllFollowTheLiveService() {
        let availability = CloudShareAvailability.shared
        defer { availability.update(with: nil) }
        let sheet = AutomationURLsSheetView(isPresented: .constant(true))
        let share = "capso://grab/share"
        let local = sheet.allURLs.components(separatedBy: "\n")
        XCTAssertTrue(local.contains("capso://grab/area"))
        XCTAssertFalse(local.contains(share))

        availability.update(with: ShareCoordinator(destination: DelayedUploadDestination()))
        let configured = sheet.sections.flatMap(\.items).map(\.urlString)
        XCTAssertTrue(configured.contains(share))
        XCTAssertEqual(sheet.allURLs.components(separatedBy: "\n"), configured)
        XCTAssertEqual(configured.filter { $0 != share }, local)

        availability.update(with: nil)
        XCTAssertEqual(sheet.sections.flatMap(\.items).map(\.urlString), local)
        XCTAssertEqual(sheet.allURLs.components(separatedBy: "\n"), local)
    }
}
