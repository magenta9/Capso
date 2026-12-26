import Foundation
import SharedKit

// Item and group raw values are persisted independently of the localized titles.
enum MenuBarItem: String {
    case allInOne, translateText, captureText, scrollingCapture, selfTimer
    case recordArea, cameraPiP
    case togglePins
    case saveAllQuickAccess, closeAllQuickAccess, reopenQuickAccess, screenshotHistory
    case editClipboardImage, openImageFile, stitchVideoSubtitles
    case hideDesktopIcons

    var localizedTitle: String {
        switch self {
        case .allInOne: String(localized: "Smart Screenshot")
        case .translateText: String(localized: "Translate Text…")
        case .captureText: String(localized: "Capture Text (OCR)")
        case .scrollingCapture: String(localized: "Scrolling Capture")
        case .selfTimer: String(localized: "Self-Timer")
        case .recordArea: String(localized: "Smart Recording")
        case .cameraPiP: String(localized: "Toggle Camera Overlay")
        case .togglePins: String(localized: "Hide All Pins")
        case .saveAllQuickAccess: String(localized: "Save All Screenshots in Quick Access")
        case .closeAllQuickAccess: String(localized: "Close All Screenshot Previews")
        case .reopenQuickAccess: String(localized: "Reopen Last Closed Screenshot")
        case .screenshotHistory: String(localized: "Screenshot History...")
        case .editClipboardImage: String(localized: "Edit Clipboard Image")
        case .openImageFile: String(localized: "Open Image…")
        case .stitchVideoSubtitles: String(localized: "Stitch Video Subtitles…")
        case .hideDesktopIcons: String(localized: "Hide Desktop Icons")
        }
    }
}

enum MenuBarGroup: String, CaseIterable {
    case allInOne, recording, screenshots, other

    /// Optional capture commands hidden by default so the menu preserves its
    /// compact 11-item flat default until the user explicitly opts in.
    static let defaultHiddenOptionalItems: Set<MenuBarItem> = [
        .captureText, .scrollingCapture, .selfTimer,
    ]

    private var keyPrefix: String {
        "menuBar\(rawValue.prefix(1).uppercased())\(rawValue.dropFirst())"
    }

    var orderKey: String { "\(keyPrefix)Order" }
    var hiddenKey: String { "\(keyPrefix)Hidden" }

    var layout: ToolbarItemLayout<MenuBarItem> {
        switch self {
        case .allInOne:
            return ToolbarItemLayout(
                defaultOrder: [.allInOne, .translateText, .captureText, .scrollingCapture, .selfTimer],
                defaultHidden: Self.defaultHiddenOptionalItems
            )
        case .recording:
            return ToolbarItemLayout(defaultOrder: [.recordArea, .cameraPiP])
        case .screenshots:
            return ToolbarItemLayout(defaultOrder: [
                .togglePins,
                .saveAllQuickAccess, .closeAllQuickAccess, .reopenQuickAccess, .screenshotHistory,
                .editClipboardImage, .openImageFile, .stitchVideoSubtitles,
            ])
        case .other:
            return ToolbarItemLayout(defaultOrder: [.hideDesktopIcons])
        }
    }

    func order(from raw: String) -> [MenuBarItem] {
        // ToolbarItemLayout accepts any valid raw value, including items from other groups.
        let layout = layout
        return layout.order(from: raw).filter { layout.defaultOrder.contains($0) }
    }

    /// One-time migration that unions optional capture items into `menuBarAllInOneHidden`
    /// so fresh installs and upgraded users with custom hidden lists do not unexpectedly
    /// expose `OCR / Scroll / Self-Timer`, while explicit show-all round-trips cleanly.
    static func migrateOptionalItemsIfNeeded(in defaults: UserDefaults) {
        guard !defaults.bool(forKey: AppSettings.menuBarOptionalItemsMigratedV1Key) else { return }
        let group = MenuBarGroup.allInOne
        let existing = group.layout.hidden(from: defaults.string(forKey: group.hiddenKey) ?? "")
        let merged = existing.union(group.layout.defaultHidden)
        defaults.set(group.layout.rawHidden(merged), forKey: group.hiddenKey)
        defaults.set(true, forKey: AppSettings.menuBarOptionalItemsMigratedV1Key)
    }

    static func resetAll(in defaults: UserDefaults) {
        for group in allCases {
            defaults.removeObject(forKey: group.orderKey)
            let defaultHiddenRaw = group.layout.defaultHiddenRaw
            if defaultHiddenRaw.isEmpty {
                defaults.removeObject(forKey: group.hiddenKey)
            } else {
                defaults.set(defaultHiddenRaw, forKey: group.hiddenKey)
            }
        }
        defaults.set(true, forKey: AppSettings.menuBarOptionalItemsMigratedV1Key)
    }
}
