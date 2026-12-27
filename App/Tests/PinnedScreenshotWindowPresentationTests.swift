import AppKit
import CaptureKit
import SharedKit
import XCTest

@testable import Capso

extension PinnedScreenshotChromeView {
    func hitFromRoot(_ target: NSView, xFraction: CGFloat = 0.5, mirrored: Bool = false) -> NSView? {
        let sample = NSPoint(x: target.bounds.minX + target.bounds.width * xFraction, y: target.bounds.midY)
        var point = target.convert(sample, to: self)
        if mirrored { point.y = 2 * bounds.midY - point.y }
        guard let root = superview else { return hitTest(point) }
        let hit = root.hitTest(convert(point, to: root.superview))
        // AppKit can return the panel's frame view for transparent areas.
        return hit === root ? nil : hit
    }
}

@MainActor
final class PinnedScreenshotWindowPresentationTests: XCTestCase {
    func testChromeRoutesWindowHitsOnlyToVisibleControls() {
        for activatesApp in [true, false] {
            let panel = PinnedScreenshotChromeWindow(
                frame: NSRect(x: 100, y: 100, width: 220, height: 120),
                activatesApp: activatesApp, initiallyPinned: false
            )
            defer { panel.close() }
            let view = panel.chromeView
            XCTAssertNotNil(view.superview)
            view.configureActions(onCopy: {}, onSave: {}, onAnnotate: nil, onOCR: nil, onTranslate: nil)
            view.showZoom(110)
            let bar = view.actionBarHost
            func check(barVisible: Bool) {
                view.layoutSubtreeIfNeeded()
                XCTAssertEqual(view.isActionBarVisible, barVisible)
                for button in [view.pinButton, view.lockButton, view.closeButton] {
                    if button.isHidden {
                        XCTAssertNil(view.hitFromRoot(button))
                    } else {
                        XCTAssertTrue(view.hitFromRoot(button) === button)
                    }
                    XCTAssertNil(view.hitFromRoot(button, mirrored: true))
                }
                XCTAssertNil(view.hitFromRoot(view))
                XCTAssertNil(view.hitFromRoot(view.zoomBadge))
                for fraction: CGFloat in [0.25, 0.75] {
                    let hit = view.hitFromRoot(bar, xFraction: fraction)
                    if barVisible {
                        XCTAssertTrue(hit === bar || hit?.isDescendant(of: bar) == true)
                    } else {
                        XCTAssertNil(hit)
                    }
                    XCTAssertNil(view.hitFromRoot(bar, xFraction: fraction, mirrored: true))
                }
            }
            check(barVisible: true)
            panel.setPinned(true)
            check(barVisible: false)
            view.setHovered(true, animated: false)
            check(barVisible: true)
            view.isLocked = true
            check(barVisible: false)
            view.isLocked = false
            view.setHovered(false, animated: false)
            panel.setPinned(false)
            check(barVisible: true)
            panel.setPinned(true)
            panel.sync(to: NSRect(x: 100, y: 100, width: 56, height: 949))
            check(barVisible: false)
        }
    }

    func testShortPreviewZoomBadgeAvoidsOnlyVisibleButtonsAndRelayoutsWhenPinned() throws {
        let controller = PinnedScreenshotController(
            image: try makeImage(width: 400, height: 120), anchorRect: nil, sourcePixelScale: 2,
            initiallyPinned: false, activatesApp: false, onCopy: {}, onSave: {}, onDidClose: { _ in }
        )
        defer { controller.close() }
        let pin = controller.contentWindowForTesting
        let chrome = controller.chromeWindowForTesting
        let view = chrome.chromeView
        func checkBadge(visible: Bool) {
            view.layoutSubtreeIfNeeded()
            let badge = view.zoomBadge
            XCTAssertEqual(view.lockButton.isHidden, !controller.isPinned)
            XCTAssertEqual(badge.isHiddenOrHasHiddenAncestor, !visible)
            if view.isActionBarVisible {
                let bar = view.actionBarFrameForTesting
                XCTAssertFalse(bar.isEmpty)
                XCTAssertTrue(view.bounds.contains(bar))
                for fraction: CGFloat in [0.25, 0.75] {
                    let hit = view.hitFromRoot(view.actionBarHost, xFraction: fraction)
                    XCTAssertTrue(hit === view.actionBarHost || hit?.isDescendant(of: view.actionBarHost) == true)
                }
            }
            if visible {
                XCTAssertGreaterThan(badge.alphaValue, 0)
                XCTAssertTrue(view.bounds.contains(badge.frame))
                XCTAssertEqual(badge.visibleRect, badge.bounds)
                XCTAssertFalse(badge.bounds.isEmpty)
                if view.isActionBarVisible {
                    XCTAssertFalse(badge.frame.intersects(view.actionBarFrameForTesting))
                }
            }
            for button in [view.pinButton, view.lockButton, view.closeButton] where !button.isHidden {
                XCTAssertTrue(view.hitFromRoot(button) === button)
                if visible { XCTAssertFalse(badge.frame.intersects(button.frame)) }
            }
        }
        pin.adjustScale(by: 1.1, animate: false)
        XCTAssertEqual(view.zoomBadge.stringValue, "110%")
        XCTAssertEqual(pin.frame.width, 220, accuracy: 1)
        XCTAssertEqual(pin.frame.height, 66, accuracy: 1)
        XCTAssertEqual(chrome.frame.size, pin.frame.size)
        checkBadge(visible: true)
        // AppKit can round the 1.1× target up to 221 pt. Also check the exact 220 pt boundary.
        pin.setFrame(NSRect(origin: pin.frame.origin, size: NSSize(width: 220, height: 66)), display: false)
        chrome.sync(to: pin.frame)
        XCTAssertEqual(chrome.frame.size, NSSize(width: 220, height: 66))
        XCTAssertTrue(view.lockButton.isHidden)
        checkBadge(visible: true)
        XCTAssertTrue(view.zoomBadge.frame.intersects(view.lockButton.frame))
        controller.setPinned(true)
        checkBadge(visible: true)
        controller.setPinned(false)
        checkBadge(visible: true)
        XCTAssertEqual(view.zoomBadge.frame.midX, view.bounds.midX)
        chrome.sync(to: NSRect(origin: pin.frame.origin, size: NSSize(width: 132, height: 56)))
        controller.setPinned(true)
        checkBadge(visible: false)
        chrome.sync(to: NSRect(origin: pin.frame.origin, size: NSSize(width: 132, height: 120)))
        view.setHovered(true, animated: false)
        checkBadge(visible: false)
        XCTAssertTrue(view.isActionBarVisible)
        chrome.sync(to: NSRect(origin: pin.frame.origin, size: NSSize(width: 220, height: 120)))
        checkBadge(visible: true)
        XCTAssertTrue(view.isActionBarVisible)
    }

    func testNarrowChromeKeepsIndependentTargetsAfterResizeAndPinChanges() {
        let chrome = PinnedScreenshotChromeWindow(
            frame: NSRect(x: 100, y: 100, width: 56, height: 672),
            activatesApp: false, initiallyPinned: false
        )
        defer { chrome.close() }
        let view = chrome.chromeView
        func checkTargets() {
            view.layoutSubtreeIfNeeded()
            let buttons = [view.pinButton, view.lockButton, view.closeButton].filter { !$0.isHidden }
            XCTAssertEqual(buttons.count, view.isPinned ? 3 : 2)
            for (index, button) in buttons.enumerated() {
                let rect = button.frame
                XCTAssertEqual(rect.size, NSSize(width: 32, height: 32))
                XCTAssertTrue(view.bounds.contains(rect), "\(rect) outside \(view.bounds)")
                XCTAssertTrue(view.hitFromRoot(button) === button, "\(rect) in \(view.bounds)")
                for other in buttons.dropFirst(index + 1) {
                    XCTAssertFalse(rect.intersects(other.frame), "\(rect) intersects \(other.frame)")
                }
                if view.isActionBarVisible {
                    XCTAssertFalse(rect.intersects(view.actionBarFrameForTesting))
                }
            }
        }
        checkTargets()
        chrome.setPinned(true)
        view.setHovered(true, animated: false)
        for (width, height) in [(56, 672), (100, 67), (18, 600), (640, 22), (180, 140), (94, 94), (90, 132), (56, 672)] {
            chrome.sync(to: NSRect(x: 100, y: 100, width: width, height: height))
            checkTargets()
            view.isLocked = true
            checkTargets()
            view.isLocked = false
        }
        chrome.setPinned(false)
        checkTargets()
    }

    func testPinControlsRemainOperableOnAThinPreviewThroughLockAndClose() throws {
        var closed = false
        let controller = PinnedScreenshotController(
            image: try makeImage(width: 80, height: 2560), anchorRect: nil,
            initiallyPinned: false, activatesApp: false, onCopy: {}, onSave: {}, onDidClose: { _ in closed = true }
        )
        defer { controller.close() }
        controller.show()
        let content = controller.contentWindowForTesting
        let chrome = controller.chromeWindowForTesting
        let controls = chrome.chromeView
        func press(_ expected: NSButton) throws {
            controls.layoutSubtreeIfNeeded()
            let hit = try XCTUnwrap(controls.hitFromRoot(expected) as? NSButton)
            XCTAssertTrue(hit === expected)
            let target = chrome.convertToScreen(controls.convert(expected.frame, to: nil))
            XCTAssertTrue(NSScreen.screens.contains { $0.visibleFrame.contains(target) }, "\(target) on \(chrome.frame)")
            XCTAssertTrue(hit.isEnabled && hit.canBecomeKeyView)
            XCTAssertTrue(hit.isAccessibilityElement())
            XCTAssertEqual(hit.accessibilityRole(), .button)
            XCTAssertFalse(try XCTUnwrap(hit.accessibilityLabel()).isEmpty)
            _ = hit.accessibilityPerformPress()
        }
        XCTAssertLessThan(content.frame.width, 56)
        XCTAssertEqual(content.frame.width, content.frame.height / 32, accuracy: 1)
        XCTAssertTrue(controls.lockButton.isHidden)
        try press(controls.pinButton)
        XCTAssertTrue(controller.isPinned)
        XCTAssertFalse(controls.lockButton.isHidden)
        try press(controls.lockButton)
        XCTAssertTrue(content.ignoresMouseEvents)
        try press(controls.pinButton)
        XCTAssertFalse(controller.isPinned)
        XCTAssertFalse(content.ignoresMouseEvents)
        content.adjustScale(by: 1.5, animate: false)
        try press(controls.pinButton)
        XCTAssertTrue(controller.isPinned)
        try press(controls.lockButton)
        XCTAssertTrue(content.isLocked)
        try press(controls.closeButton)
        XCTAssertTrue(closed)
        XCTAssertFalse(content.isVisible)
    }

    func testPinLayoutKeepsImageProportionsAtNegativeDisplayEdges() {
        for visible in [
            NSRect(x: -1500, y: -900, width: 1440, height: 800),
            NSRect(x: -630, y: 150, width: 580, height: 397),
            NSRect(x: -384, y: -1076, width: 1336, height: 768)
        ] {
            for pixels in [
                NSSize(width: 1200, height: 2600), NSSize(width: 1000, height: 12000),
                NSSize(width: 8, height: 12000), NSSize(width: 12000, height: 8),
                NSSize(width: 12000, height: 1000), NSSize(width: 37, height: 1277),
                NSSize(width: 979, height: 1033), NSSize(width: 600, height: 400)
            ] {
                for scale: CGFloat in [1, 2] {
                    for point in [visible.origin, NSPoint(x: visible.maxX - 2, y: visible.maxY - 2)] {
                        let frame = PinnedScreenshotWindow.computeInitialLayout(
                            imagePixelSize: pixels, backingScaleFactor: scale,
                            anchorRect: NSRect(origin: point, size: NSSize(width: 2, height: 2)), visibleFrame: visible
                        ).frame
                        XCTAssertTrue(visible.contains(frame), "\(pixels) at \(scale)× has \(frame) outside \(visible)")
                        XCTAssertEqual(frame.width / frame.height, pixels.width / pixels.height, accuracy: 0.000001)
                    }
                }
            }
        }
    }

    func testTallPinFitsNoncentralAnchorsWithoutLosingAnAxisToRounding() {
        let anchor = NSRect(x: 20, y: 36, width: 240, height: 160)
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 800)
        let layout = PinnedScreenshotWindow.computeInitialLayout(
            imagePixelSize: NSSize(width: 1200, height: 2600),
            backingScaleFactor: 2, anchorRect: anchor, visibleFrame: visible
        )
        XCTAssertTrue(visible.contains(layout.frame), "\(layout.frame)")
        XCTAssertEqual(layout.frame.minY, 0, accuracy: 0.001)
        XCTAssertEqual(layout.frame.height, 800, accuracy: 0.001)
        XCTAssertEqual(layout.frame.width / layout.frame.height, 12.0 / 26, accuracy: 0.000001)
    }

    func testTallPreviewFitsTheAvailableDisplayHeightWithoutChangingAspectRatio() {
        let visible = CGRect(x: -1280, y: -320, width: 1280, height: 600)
        let layout = PinnedScreenshotWindow.computeInitialLayout(
            imagePixelSize: CGSize(width: 1200, height: 2400),
            backingScaleFactor: 2,
            anchorRect: nil,
            visibleFrame: visible
        )
        XCTAssertEqual(layout.frame, CGRect(x: -790, y: -320, width: 300, height: 600))
        XCTAssertGreaterThanOrEqual(layout.frame.width, layout.minWidth)
        XCTAssertEqual(layout.baseDisplayWidth, layout.frame.width)
    }

    func testClipboardPinUsesNonactivatingPanel() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testExistingPinDefaultsToActivatingWindow() throws {
        let window = PinnedScreenshotWindow(
            image: try makeImage(),
            anchorRect: nil,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        defer { window.close() }

        XCTAssertFalse(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(window.activatesAppWhenShown)
    }

    func testCoordinatorRoutesClipboardContentToANonactivatingPin() async throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        pasteboard.setString("Pinned clipboard text", forType: .string)
        let existingWindows = Set(NSApp.windows.map(ObjectIdentifier.init))

        coordinator.pinFromClipboard(pasteboard: pasteboard)
        await coordinator.waitForClipboardTasksForTesting()

        let window = try XCTUnwrap(NSApp.windows.first {
            $0 is PinnedScreenshotWindow && !existingWindows.contains(ObjectIdentifier($0))
        } as? PinnedScreenshotWindow)
        defer { window.close() }
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(window.activatesAppWhenShown)
    }

    func testClipboardPinStaysHiddenUntilShowAllAfterRendering() async throws {
        try await checkClipboardPinVisibility(existingPin: true, showWhileRendering: false)
    }

    func testShowAllWhileRenderingAlsoShowsThePendingClipboardPin() async throws {
        try await checkClipboardPinVisibility(existingPin: true, showWhileRendering: true)
    }

    func testFirstClipboardPinTracksVisibilityWhileRendering() async throws {
        try await checkClipboardPinVisibility(existingPin: false, showWhileRendering: false)
    }

    func testFirstClipboardPinIsVisibleAfterTwoTogglesWhileRendering() async throws {
        try await checkClipboardPinVisibility(existingPin: false, showWhileRendering: true)
    }

    private func checkClipboardPinVisibility(existingPin: Bool, showWhileRendering: Bool) async throws {
        let pins = try ClipboardPins()
        defer { pins.cleanUp() }
        let coordinator = pins.coordinator
        let image = try makeImage()
        if existingPin {
            await pins.pin(image)
            XCTAssertTrue(try XCTUnwrap(pins.windows.first).isVisible)
        }

        let render = await pins.startRendering()
        coordinator.togglePinsVisibility()
        XCTAssertEqual(coordinator.hasPins, existingPin)
        XCTAssertEqual(coordinator.arePinsHidden, existingPin)
        if showWhileRendering { coordinator.togglePinsVisibility() }
        render.resume(returning: .image(image))
        await coordinator.waitForClipboardTasksForTesting()

        let count = existingPin ? 2 : 1
        XCTAssertEqual(pins.windows.count, count)
        XCTAssertEqual(coordinator.arePinsHidden, !showWhileRendering)
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, showWhileRendering ? count : 0)
        if coordinator.arePinsHidden { coordinator.togglePinsVisibility() }
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, count)
        XCTAssertTrue(pins.windows.allSatisfy { $0.childWindows?.isEmpty == false })
    }

    func testExplicitClipboardPinStartsVisibleWhileEarlierPinsStayHidden() async throws {
        let pins = try ClipboardPins()
        defer { pins.cleanUp() }
        let coordinator = pins.coordinator
        let image = try makeImage()
        coordinator.togglePinsVisibility()
        XCTAssertFalse(coordinator.hasPins)
        XCTAssertFalse(coordinator.arePinsHidden)
        await pins.pin(image)
        let first = try XCTUnwrap(pins.windows.first)
        XCTAssertTrue(first.isVisible)

        coordinator.togglePinsVisibility()
        XCTAssertTrue(coordinator.arePinsHidden)
        await pins.pin(image)
        XCTAssertFalse(first.isVisible)
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, 1)
        XCTAssertFalse(coordinator.arePinsHidden)

        coordinator.togglePinsVisibility()
        let render = await pins.startRendering()
        XCTAssertTrue(coordinator.arePinsHidden)
        coordinator.togglePinsVisibility()
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, 2)
        render.resume(returning: .image(image))
        await coordinator.waitForClipboardTasksForTesting()
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, 3)
    }

    func testClosingLastPinKeepsThePendingPinToggleable() async throws {
        let pins = try ClipboardPins()
        defer { pins.cleanUp() }
        let coordinator = pins.coordinator
        let image = try makeImage()
        await pins.pin(image)
        let first = try XCTUnwrap(pins.windows.first)
        let render = await pins.startRendering()
        coordinator.togglePinsVisibility()
        XCTAssertTrue(coordinator.arePinsHidden)
        first.close()
        XCTAssertFalse(coordinator.hasPins)
        XCTAssertFalse(coordinator.arePinsHidden)
        coordinator.togglePinsVisibility()
        render.resume(returning: .image(image))
        await coordinator.waitForClipboardTasksForTesting()
        XCTAssertEqual(pins.windows.filter(\.isVisible).count, 1)
    }

    func testFailedClipboardPinDoesNotHideTheNextPin() async throws {
        let image = try makeImage()
        for result in [ClipboardPinContentResult.unsupported, .tooLarge] {
            let pins = try ClipboardPins()
            defer { pins.cleanUp() }
            let failed = await pins.startRendering()
            pins.coordinator.togglePinsVisibility()
            failed.resume(returning: result)
            await pins.coordinator.waitForClipboardTasksForTesting()
            XCTAssertFalse(pins.coordinator.hasPins)
            XCTAssertFalse(pins.coordinator.arePinsHidden)
            await pins.pin(image)
            XCTAssertTrue(try XCTUnwrap(pins.windows.first).isVisible)
        }
    }

    func testReplacementIgnoresTheSupersededPinAndItsPendingHide() async throws {
        let pins = try ClipboardPins()
        defer { pins.cleanUp() }
        let coordinator = pins.coordinator
        let image = try makeImage()
        let (returned, finished) = AsyncStream<Void>.makeStream()
        let superseded = await pins.startRendering {
            XCTAssertTrue(Task.isCancelled)
            finished.finish()
        }
        coordinator.togglePinsVisibility()
        let replacement = await pins.startRendering()
        superseded.resume(returning: .image(image))
        for await _ in returned {}
        XCTAssertFalse(coordinator.hasPins)
        replacement.resume(returning: .image(image))
        await coordinator.waitForClipboardTasksForTesting()
        XCTAssertEqual(pins.windows.count, 1)
        XCTAssertTrue(try XCTUnwrap(pins.windows.first).isVisible)
    }

    @MainActor
    private struct ClipboardPins {
        private let suite = "PinnedScreenshotWindowPresentationTests.\(UUID().uuidString)"
        private let pasteboard = NSPasteboard.withUniqueName()
        private let existing = Set(NSApp.windows.compactMap { $0 as? PinnedScreenshotWindow })
        let coordinator: CaptureCoordinator

        init() throws {
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
            coordinator.toastPresenter = nil
        }

        var windows: [PinnedScreenshotWindow] {
            NSApp.windows.compactMap { $0 as? PinnedScreenshotWindow }.filter { !existing.contains($0) }
        }

        func pin(_ image: CGImage) async {
            coordinator.pinFromClipboard(pasteboard: pasteboard) { _, _ in .image(image) }
            await coordinator.waitForClipboardTasksForTesting()
        }

        func startRendering(
            onReturn: @escaping () -> Void = {}
        ) async -> CheckedContinuation<ClipboardPinContentResult, Never> {
            await withCheckedContinuation { started in
                coordinator.pinFromClipboard(pasteboard: pasteboard) { _, _ in
                    defer { onReturn() }
                    return await withCheckedContinuation { started.resume(returning: $0) }
                }
            }
        }

        func cleanUp() {
            windows.forEach { $0.close() }
            pasteboard.releaseGlobally()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    func testCoordinatorEditClipboardImageDecodesAsynchronously() async throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.Edit.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let coordinator = CaptureCoordinator(settings: AppSettings(defaults: defaults))
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("PinnedScreenshotWindowPresentationTests.Edit.\(UUID().uuidString)")
        )
        pasteboard.clearContents()
        let rep = NSBitmapImageRep(cgImage: try makeImage())
        let pngData = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        pasteboard.setData(pngData, forType: .png)

        coordinator.editClipboardImage(pasteboard: pasteboard)
        await coordinator.waitForClipboardTasksForTesting()

        let editorWindow = try XCTUnwrap(coordinator.annotationWindow)
        defer { editorWindow.close() }
        XCTAssertTrue(editorWindow.isVisible)
    }

    func testPinLockAnnouncesTheNextActionAndCurrentState() throws {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pin = PinnedScreenshotController(image: try makeImage(), anchorRect: nil, activatesApp: false,
                                             onCopy: {}, onSave: {}, onDidClose: { _ in })
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        defer { withExtendedLifetime(pin) { chrome.chromeView.closeButton.performClick(nil) } }
        let pinBtn = chrome.chromeView.pinButton
        let button = chrome.chromeView.lockButton
        let close = chrome.chromeView.closeButton
        XCTAssertEqual(chrome.appearance?.name, .darkAqua)
        XCTAssertEqual(pin.contentWindowForTesting.appearance?.name, .darkAqua)
        XCTAssertEqual(pinBtn.frame, NSRect(x: 12, y: 12, width: 32, height: 32))
        XCTAssertEqual(button.frame, NSRect(x: 50, y: 12, width: 32, height: 32))
        XCTAssertEqual(close.frame.size, button.frame.size)
        XCTAssertEqual(close.frame.maxX, chrome.chromeView.bounds.width - 12)
        let unlockedTint = button.contentTintColor
        XCTAssertEqual(button.accessibilityLabel(), String(localized: "Enable Click-Through"))
        XCTAssertEqual(button.accessibilityValue() as? String, String(localized: "Click-Through Off"))
        XCTAssertEqual(button.toolTip, String(localized: "Enable Click-Through — let clicks pass through this pin"))
        _ = button.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertEqual(button.contentTintColor, CapsoPalette.nsDarkAccent)
        XCTAssertFalse(pinBtn.isHidden, "Pin button must remain visible while locked so user can unpin")
        XCTAssertTrue(
            chrome.chromeView.hitFromRoot(pinBtn) === pinBtn,
            "Pin button must remain clickable while locked"
        )
        XCTAssertEqual(button.accessibilityLabel(), String(localized: "Disable Click-Through"))
        XCTAssertEqual(button.accessibilityValue() as? String, String(localized: "Click-Through On"))
        XCTAssertEqual(button.toolTip, String(localized: "Disable Click-Through — interact with this pin again"))
        _ = button.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertEqual(button.contentTintColor, unlockedTint)
    }

    func testLockedPinPausesHoverTimerWhileHiddenAndResumesOnUnhide() throws {
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pin = PinnedScreenshotController(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        defer { withExtendedLifetime(pin) { chrome.chromeView.closeButton.performClick(nil) } }

        // Unlocked -> timer inactive.
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Lock -> timer active.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Hide -> timer paused immediately.
        pin.setHidden(true)
        XCTAssertTrue(pin.isHidden)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Unhide -> timer resumes cleanly.
        pin.setHidden(false)
        XCTAssertFalse(pin.isHidden)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Repeated unhide keeps single valid timer.
        pin.setHidden(false)
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)

        // Unlock -> timer stopped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)

        // Lock then close -> timer stopped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(pin.isHoverTimerActiveForTesting)
        chrome.chromeView.closeButton.performClick(nil)
        XCTAssertFalse(pin.isHoverTimerActiveForTesting)
    }

    func testPinControlsTakeFocusOnlyOnRequestAndRespondToTabAndSpace() throws {
        let previousKey = NSApp.keyWindow
        let before = Set(NSApp.windows.map(ObjectIdentifier.init))
        var closes = 0
        let pin = PinnedScreenshotController(image: try makeImage(), anchorRect: nil, activatesApp: false,
                                             onCopy: {}, onSave: {}, onDidClose: { _ in closes += 1 })
        pin.show()
        let chrome = try XCTUnwrap(NSApp.windows.compactMap { $0 as? PinnedScreenshotChromeWindow }
            .first { !before.contains(ObjectIdentifier($0)) })
        let content = try XCTUnwrap(chrome.parent as? PinnedScreenshotWindow)
        defer { withExtendedLifetime(pin) { if closes == 0 { content.close() } } }
        XCTAssertTrue(NSApp.keyWindow === previousKey)
        XCTAssertTrue(chrome.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(chrome.canBecomeKey)
        let pinButton = chrome.chromeView.pinButton
        let lock = chrome.chromeView.lockButton
        let close = chrome.chromeView.closeButton
        XCTAssertEqual(pinButton.focusRingType, .exterior)
        XCTAssertEqual(lock.focusRingType, .exterior)
        XCTAssertEqual(close.focusRingType, lock.focusRingType)

        func press(_ key: String, code: UInt16, in window: NSWindow, modifiers: NSEvent.ModifierFlags = []) throws {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                    isARepeat: false, keyCode: code
                )))
            }
        }

        content.makeKey()
        let desktopAllowsFocus = content.isKeyWindow
        try press("\t", code: 48, in: content)
        if desktopAllowsFocus { XCTAssertTrue(chrome.isKeyWindow) }
        XCTAssertTrue(chrome.firstResponder === pinButton)
        try press("\t", code: 48, in: chrome)
        XCTAssertTrue(chrome.firstResponder === lock)
        try press("\t", code: 48, in: chrome)
        XCTAssertTrue(chrome.firstResponder === close)
        try press("\u{19}", code: 48, in: chrome, modifiers: .shift)
        XCTAssertTrue(chrome.firstResponder === lock)
        try press(" ", code: 49, in: chrome)
        XCTAssertTrue(content.ignoresMouseEvents)
        XCTAssertTrue(chrome.chromeView.isLocked)
        try press("\t", code: 48, in: chrome)
        try press(" ", code: 49, in: chrome)
        XCTAssertEqual(closes, 1)
        XCTAssertFalse(content.isVisible)
    }

    func testUserOpacityPersistsAcrossLockUnlockAndShowsCheckmarksInMenu() throws {
        let pin = PinnedScreenshotController(
            image: try makeImage(),
            anchorRect: nil,
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in }
        )
        pin.show()
        defer { pin.close() }

        let content = pin.contentWindowForTesting
        let chrome = pin.chromeWindowForTesting

        // Select 50% opacity via the Opacity submenu and verify checkmarks.
        let menu = try XCTUnwrap(content.contentView?.menu)
        let opacityParent = try XCTUnwrap(menu.item(withTitle: String(localized: "Opacity")))
        let opacityMenu = try XCTUnwrap(opacityParent.submenu)
        content.menuNeedsUpdate(opacityMenu)
        XCTAssertEqual(opacityMenu.item(withTitle: "100%")?.state, .on)
        XCTAssertEqual(opacityMenu.item(withTitle: "50%")?.state, .off)

        let fiftyIndex = try XCTUnwrap(opacityMenu.items.firstIndex { $0.title == "50%" })
        opacityMenu.performActionForItem(at: fiftyIndex)
        XCTAssertEqual(content.userOpacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(content.alphaValue, 0.5, accuracy: 0.001)
        content.menuNeedsUpdate(opacityMenu)
        XCTAssertEqual(opacityMenu.item(withTitle: "50%")?.state, .on)
        XCTAssertEqual(opacityMenu.item(withTitle: "100%")?.state, .off)

        // Lock then unlock — custom 50% opacity must be preserved instead of reset to 100%.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertLessThanOrEqual(content.alphaValue, 0.5 + 0.001)

        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertEqual(content.alphaValue, 0.5, accuracy: 0.001)
        XCTAssertEqual(content.userOpacity, 0.5, accuracy: 0.001)
    }

    func testUnpinnedInspectionStateAndQuickAccessPreviewRedirect() throws {
        let preview = QuickAccessPreviewWindow(image: try makeImage(), anchorScreen: NSScreen.main)
        preview.show()
        defer { preview.close() }

        let controller = try XCTUnwrap(preview.floatingControllerForTesting)
        let content = controller.contentWindowForTesting
        let chrome = controller.chromeWindowForTesting

        XCTAssertFalse(controller.isPinned)
        XCTAssertEqual(content.level, .normal)
        XCTAssertEqual(chrome.level, .normal)
        XCTAssertTrue(chrome.chromeView.lockButton.isHidden)

        // Toggling Pin upgrades the inspection window to an always-on-top pin.
        controller.togglePin()
        XCTAssertTrue(controller.isPinned)
        XCTAssertEqual(content.level, .floating)
        XCTAssertEqual(chrome.level, .floating)
        XCTAssertFalse(chrome.chromeView.lockButton.isHidden)

        // Locking and then unpinning must automatically unlock so clicks aren't trapped.
        _ = chrome.chromeView.lockButton.accessibilityPerformPress()
        XCTAssertTrue(content.ignoresMouseEvents)
        controller.togglePin()
        XCTAssertFalse(controller.isPinned)
        XCTAssertFalse(content.ignoresMouseEvents)
        XCTAssertEqual(content.level, .normal)
    }

    func testQuickAccessPreviewPinPromotionSurvivesSecondPreviewAndTogglesVisibility() throws {
        let suiteName = "PinnedScreenshotWindowPresentationTests.PinPromotion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        let settings = AppSettings(defaults: defaults)
        settings.quickAccessAutoClose = false
        let coordinator = CaptureCoordinator(settings: settings)
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let result1 = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 0, y: 0, width: 120, height: 80),
            displayID: screen.displayID
        )
        let result2 = CaptureResult(
            image: try makeImage(),
            mode: .area,
            captureRect: CGRect(x: 40, y: 40, width: 120, height: 80),
            displayID: screen.displayID
        )

        let card1 = coordinator.showQuickAccess(for: result1, captureID: UUID())
        let card2 = coordinator.showQuickAccess(for: result2, captureID: UUID())
        var promotedController: PinnedScreenshotController?
        defer {
            promotedController?.close()
            coordinator.quickAccessPreviewWindowForTesting?.close()
            coordinator.closeAllQuickAccess()
        }

        XCTAssertFalse(coordinator.hasPins)

        card1.onPreview?()
        let firstPreview = try XCTUnwrap(coordinator.quickAccessPreviewWindowForTesting)
        let controller1 = try XCTUnwrap(firstPreview.floatingControllerForTesting)
        promotedController = controller1
        XCTAssertFalse(controller1.isPinned)
        XCTAssertTrue(controller1.contentWindowForTesting.isVisible)
        XCTAssertFalse(coordinator.hasPins)
        let content = controller1.contentWindowForTesting
        XCTAssertEqual(content.screen?.displayID, card1.targetScreen.displayID)
        content.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 70, y: screen.visibleFrame.minY + 90))
        let moved = content.frame
        content.adjustScale(by: 1.5, animate: false)
        let zoomed = content.frame
        XCTAssertGreaterThan(zoomed.width, moved.width)
        XCTAssertEqual(zoomed.midX, moved.midX, accuracy: 1)
        XCTAssertEqual(zoomed.midY, moved.midY, accuracy: 1)

        // Pinning promotes the preview controller into coordinator.pinnedControllers.
        controller1.togglePin()
        XCTAssertTrue(controller1.isPinned)
        XCTAssertTrue(coordinator.hasPins)
        XCTAssertNil(coordinator.quickAccessPreviewWindowForTesting)
        XCTAssertTrue(controller1.contentWindowForTesting.isVisible)
        XCTAssertEqual(content.frame, zoomed)

        // Opening a second Quick Access preview must never close the promoted pin.
        card2.onPreview?()
        let secondPreview = try XCTUnwrap(coordinator.quickAccessPreviewWindowForTesting)
        let controller2 = try XCTUnwrap(secondPreview.floatingControllerForTesting)
        XCTAssertTrue(controller1.contentWindowForTesting.isVisible)
        XCTAssertTrue(controller2.contentWindowForTesting.isVisible)
        XCTAssertFalse(controller2.isPinned)

        // togglePinsVisibility hides/shows the promoted pin without hiding the unpinned preview.
        coordinator.togglePinsVisibility()
        XCTAssertTrue(controller1.isHidden)
        XCTAssertTrue(coordinator.arePinsHidden)
        XCTAssertFalse(controller2.isHidden)

        coordinator.togglePinsVisibility()
        XCTAssertFalse(controller1.isHidden)
        XCTAssertFalse(coordinator.arePinsHidden)
        XCTAssertEqual(content.frame, zoomed)
        XCTAssertEqual(controller1.chromeWindowForTesting.frame, zoomed)

        // Closing the promoted pin cleans up coordinator.pinnedControllers.
        controller1.close()
        XCTAssertFalse(coordinator.hasPins)
    }

    func testFloatingChromeButtonAdaptsToDarkMode() {
        let button = FloatingChromeButton(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        button.appearance = NSAppearance(named: .aqua)
        button.updateAppearanceColors()
        let lightBG = button.layer?.backgroundColor

        button.appearance = NSAppearance(named: .darkAqua)
        button.updateAppearanceColors()
        let darkBG = button.layer?.backgroundColor

        XCTAssertNotNil(lightBG)
        XCTAssertNotNil(darkBG)
        XCTAssertNotEqual(lightBG, darkBG, "Floating chrome must adapt between light and dark appearances")
    }

    func testActionBarAdaptsCompactModeOnNarrowImagesWithoutClipping() {
        // Pure width/height threshold checks.
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 260, height: 140), secondaryCount: 3),
            .full
        )
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 180, height: 140), secondaryCount: 3),
            .compact
        )
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 150, height: 140), secondaryCount: 3),
            .compact
        )
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 100, height: 140), secondaryCount: 3),
            .hidden
        )
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 260, height: 80), secondaryCount: 3),
            .hidden
        )
        XCTAssertEqual(
            PinnedScreenshotChromeView.preferredActionBarMode(boundsSize: CGSize(width: 150, height: 140), secondaryCount: 0),
            .full
        )

        // Live view check: narrow 180pt width switches to compact bar and never clips fitting width.
        let chromeView = PinnedScreenshotChromeView(frame: NSRect(x: 0, y: 0, width: 180, height: 140))
        chromeView.configureActions(
            onCopy: {},
            onSave: {},
            onAnnotate: {},
            onOCR: {},
            onTranslate: {}
        )
        chromeView.setHovered(true, animated: false)
        chromeView.layoutSubtreeIfNeeded()

        XCTAssertEqual(chromeView.actionBarMode, .compact)
        XCTAssertTrue(chromeView.isActionBarVisible)
        XCTAssertNil(chromeView.superview)
        XCTAssertTrue(chromeView.hitFromRoot(chromeView.pinButton) === chromeView.pinButton)
        XCTAssertNil(chromeView.hitFromRoot(chromeView.pinButton, mirrored: true))
        XCTAssertGreaterThanOrEqual(
            chromeView.actionBarFrameForTesting.width,
            chromeView.actionBarFittingSizeForTesting.width - 1,
            "Action bar frame must never clip its SwiftUI fitting width"
        )
        XCTAssertGreaterThanOrEqual(chromeView.actionBarFrameForTesting.minX, PinnedScreenshotChromeView.horizontalActionBarInset - 1)
        XCTAssertLessThanOrEqual(
            chromeView.actionBarFrameForTesting.maxX,
            chromeView.bounds.width - PinnedScreenshotChromeView.horizontalActionBarInset + 1
        )

        // Wide 280pt width promotes back to full 5-button bar without clipping.
        chromeView.frame = NSRect(x: 0, y: 0, width: 280, height: 140)
        chromeView.layoutSubtreeIfNeeded()
        XCTAssertEqual(chromeView.actionBarMode, .full)
        XCTAssertTrue(chromeView.isActionBarVisible)
        XCTAssertGreaterThanOrEqual(
            chromeView.actionBarFrameForTesting.width,
            chromeView.actionBarFittingSizeForTesting.width - 1
        )

        // Too narrow 100pt width hides bar cleanly instead of clipping outer buttons.
        chromeView.frame = NSRect(x: 0, y: 0, width: 100, height: 140)
        chromeView.layoutSubtreeIfNeeded()
        XCTAssertEqual(chromeView.actionBarMode, .hidden)
        XCTAssertFalse(chromeView.isActionBarVisible)
    }

    func testChromeWindowKeyViewLoopIncludesActionBarHost() {
        let chrome = PinnedScreenshotChromeWindow(
            frame: CGRect(x: 0, y: 0, width: 280, height: 180),
            activatesApp: false,
            initiallyPinned: true
        )
        defer { chrome.close() }

        XCTAssertFalse(chrome.chromeView.pinButton.isHidden)
        XCTAssertFalse(chrome.chromeView.lockButton.isHidden)
        XCTAssertTrue(chrome.chromeView.pinButton.nextKeyView === chrome.chromeView.lockButton)
        XCTAssertTrue(chrome.chromeView.lockButton.nextKeyView === chrome.chromeView.closeButton)
        XCTAssertTrue(chrome.chromeView.closeButton.nextKeyView === chrome.chromeView.actionBarHost)
        XCTAssertTrue(chrome.chromeView.actionBarHost.nextKeyView === chrome.chromeView.pinButton)

        // Keyboard focus reveals the action bar when the pin fits, and resignKey hides it.
        chrome.chromeView.configureActions(
            onCopy: {},
            onSave: {},
            onAnnotate: {},
            onOCR: {},
            onTranslate: {}
        )
        XCTAssertFalse(chrome.chromeView.isActionBarVisible)
        chrome.focusControls(backwards: false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertTrue(chrome.chromeView.isActionBarVisible)
        XCTAssertTrue(chrome.firstResponder === chrome.chromeView.pinButton)
        chrome.resignKey()
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertFalse(chrome.chromeView.isActionBarVisible)

        // Shift+Tab (backwards: true) while pinned focuses actionBarHost.
        chrome.focusControls(backwards: true)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        XCTAssertTrue(chrome.chromeView.isActionBarVisible)
        XCTAssertTrue(chrome.firstResponder === chrome.chromeView.actionBarHost)

        // When locked (action bar hidden while pinButton/lockButton remain visible), Shift+Tab falls back to closeButton.
        chrome.chromeView.isLocked = true
        chrome.focusControls(backwards: true)
        XCTAssertFalse(chrome.chromeView.isActionBarVisible)
        XCTAssertTrue(chrome.firstResponder === chrome.chromeView.closeButton)
    }

    func testFloatingPinSupportsSpaceCloseContextMenuLockAnd75PercentLockedOpacity() throws {
        var closes = 0
        let pin = PinnedScreenshotController(
            image: try makeImage(),
            anchorRect: NSRect(x: 10, y: 10, width: 200, height: 140),
            activatesApp: false,
            onCopy: {},
            onSave: {},
            onDidClose: { _ in closes += 1 }
        )
        pin.show()
        defer { if closes == 0 { pin.close() } }

        let content = pin.contentWindowForTesting
        let chrome = pin.chromeWindowForTesting
        let menu = try XCTUnwrap(content.contentView?.menu)

        // Lock via context menu caps resting opacity at 0.75 (or 0.08 if mouse happens to be inside frame).
        let lockItem = try XCTUnwrap(menu.item(withTitle: String(localized: "Lock")))
        XCTAssertFalse(lockItem.isHidden)
        let lockIndex = try XCTUnwrap(menu.items.firstIndex { $0 === lockItem })
        menu.performActionForItem(at: lockIndex)
        XCTAssertTrue(chrome.chromeView.isLocked)
        XCTAssertEqual(lockItem.title, String(localized: "Unlock"))
        if !content.frame.contains(NSEvent.mouseLocation) {
            XCTAssertEqual(content.alphaValue, 0.75, accuracy: 0.001)
        }
        menu.performActionForItem(at: lockIndex)
        XCTAssertFalse(chrome.chromeView.isLocked)
        XCTAssertEqual(lockItem.title, String(localized: "Lock"))

        // Held Space repeat does not close; fresh Space on chromeWindow when firstResponder is not NSButton closes.
        let repeatSpace = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: content.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: true,
            keyCode: 49
        ))
        content.keyDown(with: repeatSpace)
        XCTAssertEqual(closes, 0)

        chrome.makeFirstResponder(nil)
        let freshSpace = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: chrome.windowNumber,
            context: nil,
            characters: " ",
            charactersIgnoringModifiers: " ",
            isARepeat: false,
            keyCode: 49
        ))
        chrome.keyDown(with: freshSpace)
        XCTAssertEqual(closes, 1)
    }

    private func makeImage(width: Int = 12, height: Int = 8) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        return try XCTUnwrap(context.makeImage())
    }
}
