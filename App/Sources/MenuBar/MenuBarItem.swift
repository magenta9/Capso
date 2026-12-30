import Foundation
import SharedKit

// Item and group raw values are persisted independently of the localized titles.
enum MenuBarItem: String {
    case allInOne
    case captureArea, captureFullscreen, captureWindow, pinFromClipboard, togglePins
    case saveAllQuickAccess, closeAllQuickAccess, reopenQuickAccess
    case editClipboardImage, openImageFile, openProject
    case captureText, captureAndTranslate, translateSelectedText, translateTypedText
    case scrollingCapture, captureSubtitles, stitchVideoSubtitles, selfTimer
    case recordArea, recordFullscreen, cameraPiP
    case screenshotHistory, hideDesktopIcons

    fileprivate var isInMoreByDefault: Bool {
        switch self {
        case .allInOne, .captureSubtitles, .stitchVideoSubtitles, .reopenQuickAccess,
             .openImageFile, .openProject, .captureText, .captureAndTranslate, .recordArea, .screenshotHistory:
            false
        case .captureArea, .captureFullscreen, .captureWindow, .scrollingCapture, .pinFromClipboard,
             .togglePins, .saveAllQuickAccess, .closeAllQuickAccess, .editClipboardImage,
             .translateSelectedText, .translateTypedText, .selfTimer, .recordFullscreen, .cameraPiP, .hideDesktopIcons:
            true
        }
    }

    var localizedTitle: String {
        switch self {
        case .allInOne: String(localized: "Smart Screenshot")
        case .captureArea: String(localized: "Capture Area")
        case .captureFullscreen: String(localized: "Capture Fullscreen")
        case .captureWindow: String(localized: "Capture Window")
        case .pinFromClipboard: String(localized: "Pin from Clipboard")
        case .togglePins: String(localized: "Hide All Pins")
        case .saveAllQuickAccess: String(localized: "Save All in Quick Access")
        case .closeAllQuickAccess: String(localized: "Close Quick Access")
        case .reopenQuickAccess: String(localized: "Reopen Last Closed Screenshot")
        case .editClipboardImage: String(localized: "Edit Clipboard Image")
        case .openImageFile: String(localized: "Open Image...")
        case .openProject: String(localized: "Open Project...")
        case .captureText: String(localized: "Capture Text (OCR)")
        case .captureAndTranslate: String(localized: "Capture & Translate")
        case .translateSelectedText: String(localized: "Translate Selected Text")
        case .translateTypedText: String(localized: "Translate Typed Text")
        case .scrollingCapture: String(localized: "Scrolling Capture")
        case .captureSubtitles: String(localized: "Subtitle Capture")
        case .stitchVideoSubtitles: String(localized: "Stitch Video Subtitles…")
        case .selfTimer: String(localized: "Self-Timer")
        case .recordArea: String(localized: "Smart Recording")
        case .recordFullscreen: String(localized: "Record Full Screen")
        case .cameraPiP: String(localized: "Camera PiP")
        case .screenshotHistory: String(localized: "Screenshot History...")
        case .hideDesktopIcons: String(localized: "Hide Desktop Icons")
        }
    }
}

enum MenuBarGroup: String, CaseIterable {
    case allInOne, screenshots, tools, recording, other

    private var keyPrefix: String {
        "menuBar\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())"
    }

    var orderKey: String { "\(keyPrefix)Order" }
    var hiddenKey: String { "\(keyPrefix)Hidden" }

    var layout: ToolbarItemLayout<MenuBarItem> {
        let items: [MenuBarItem] = switch self {
        case .allInOne: [.allInOne]
        case .screenshots: [
            .captureArea, .captureFullscreen, .captureWindow, .scrollingCapture, .captureSubtitles,
            .pinFromClipboard, .togglePins,
            .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess,
            .editClipboardImage, .openImageFile, .stitchVideoSubtitles, .openProject,
        ]
        case .tools: [
            .captureText, .captureAndTranslate, .translateSelectedText, .translateTypedText,
            .selfTimer,
        ]
        case .recording: [.recordArea, .recordFullscreen, .cameraPiP]
        case .other: [.screenshotHistory, .hideDesktopIcons]
        }
        return ToolbarItemLayout(defaultOrder: items)
    }

    func order(from raw: String) -> [MenuBarItem] {
        // ToolbarItemLayout accepts any valid raw value, including items from other groups.
        let layout = layout
        return layout.order(from: raw).filter { layout.defaultOrder.contains($0) }
    }

    /// An explicitly reordered group stays together at the top level. Visibility
    /// changes alone filter both menus without moving the other commands.
    func itemsInMore(for order: [MenuBarItem]) -> Set<MenuBarItem> {
        guard order == layout.defaultOrder else { return [] }
        return Set(order.filter(\.isInMoreByDefault))
    }

    static func resetAll(in defaults: UserDefaults) {
        for group in allCases {
            defaults.removeObject(forKey: group.orderKey)
            defaults.removeObject(forKey: group.hiddenKey)
        }
    }
}
