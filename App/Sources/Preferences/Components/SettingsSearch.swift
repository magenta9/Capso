import Foundation
import KeyboardShortcuts
import SharedKit

enum SettingsSearch {
    enum Target: Hashable {
        case item(SettingsItem)
        case permission(PermissionKind)
        case shortcut(String)
        case contextual(String)
        case builtinPreset(String)
        case customPreset(Int, CapturePreset)
        case systemShortcuts

        var requiresAdvancedShortcuts: Bool {
            switch self {
            case .shortcut(let name):
                name != "captureAllInOne" && name != "recordScreen"
            case .systemShortcuts:
                true
            default:
                false
            }
        }
    }

    struct Entry: Identifiable, Equatable {
        let id: Target
        let tab: PreferencesTab
        let group: String
        let label: String
        let sublabel: String?
        var keywords: [String]
        let verbatim: Bool

        init(_ id: Target, _ tab: PreferencesTab, _ group: String, _ label: String,
             _ sublabel: String? = nil, keywords: [String] = [], verbatim: Bool = false) {
            self.id = id
            self.tab = tab
            self.group = group
            self.label = label
            self.sublabel = sublabel
            self.keywords = keywords
            self.verbatim = verbatim
        }
    }

    @MainActor
    final class MatchCache {
        fileprivate var last: (phrase: String, locale: Locale, language: String?, entries: [Entry], matches: [Entry])?
    }

    @MainActor
    static func matches(
        _ query: String,
        viewModel: PreferencesViewModel,
        updateManager: UpdateManager?,
        cache: MatchCache? = nil,
        locale: Locale = .current,
        localize: (String) -> String = { NSLocalizedString($0, comment: "") }
    ) -> [Entry] {
        let phrase = normalize(query)
        guard !phrase.isEmpty else { return [] }
        // Read the current rows even on a hit so SwiftUI keeps observing their
        // availability and a key press cannot open a control that just disappeared.
        let entries = entries(viewModel: viewModel, updateManager: updateManager)
        let language = viewModel.interfaceLanguage.selection
        if let last = cache?.last, last.phrase == phrase, last.locale == locale,
           last.language == language, last.entries == entries {
            return last.matches
        }
        let matches = matches(phrase, in: entries, localize: localize)
        cache?.last = (phrase, locale, language, entries, matches)
        return matches
    }

    private static func matches(_ phrase: String, in entries: [Entry], localize: (String) -> String) -> [Entry] {
        let words = phrase.split(separator: " ")
        var cache = [String: [String]]()
        func fields(_ key: String) -> [String] {
            if let cached = cache[key] { return cached }
            let translation = localize(key)
            let values = translation == key ? [normalize(key)] : [normalize(key), normalize(translation)]
            cache[key] = values
            return values
        }

        var exact = [Entry](), aliases = [Entry](), prefixes = [Entry]()
        var substrings = [Entry](), reordered = [Entry](), other = [Entry]()
        for entry in entries {
            let labels = entry.verbatim ? [normalize(entry.label)] : fields(entry.label)
            let keywords = entry.keywords.flatMap(fields)
            if labels.contains(phrase) {
                exact.append(entry)
            } else if keywords.contains(phrase) {
                // "长截图" is also a substring of the localized Subtitle Capture label.
                aliases.append(entry)
            } else if labels.contains(where: { $0.hasPrefix(phrase) }) {
                prefixes.append(entry)
            } else if labels.contains(where: { $0.contains(phrase) }) {
                substrings.append(entry)
            } else if words.allSatisfy({ word in labels.contains { $0.contains(word) } }) {
                reordered.append(entry)
            } else {
                let keys = [entry.tab.titleKey, entry.group, entry.sublabel].compactMap { $0 }
                let allFields = labels + keywords + keys.flatMap(fields)
                if words.allSatisfy({ word in allFields.contains { $0.contains(word) } }) {
                    other.append(entry)
                }
            }
        }
        return exact + aliases + prefixes + substrings + reordered + other
    }

    private static func normalize(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: { $0.isWhitespace || "-–—_…".contains($0) })
            .joined(separator: " ")
    }

    @MainActor
    static func entries(viewModel: PreferencesViewModel, updateManager: UpdateManager?) -> [Entry] {
        var items = SettingsItem.allCases.compactMap { item -> Entry? in
            guard item.isAvailable(in: viewModel, updates: updateManager) else { return nil }
            var entry = item.entry
            switch item {
            case .interfaceLanguage:
                entry.keywords += InterfaceLanguage.options.map(\.name)
            case .menuBarLeftClickAction, .menuBarRightClickAction:
                entry.keywords += ["Show Menu", "All-in-One", "Capture Area", "Capture Fullscreen",
                                   "Capture Window", "Scrolling Capture", "Self-Timer", "Preferences"]
            case .screenshotTimestampFormat:
                entry.keywords += ScreenshotTimestampFormat.allCases.map(\.displayName)
            case .screenshotTimestampPosition:
                entry.keywords += ScreenshotTimestampPosition.allCases.map(\.displayName)
            case .screenshotClipboardContent:
                entry.keywords.append(viewModel.screenshotClipboardContent == .image
                    ? "Copy image data to the clipboard"
                    : "Copy the saved path, or keep a temporary file for 24 hours")
            case .screenshotFilename:
                entry.keywords += ScreenshotSettingsView.filenameTokens.map(\.token)
            case .recordingVideoCodec:
                entry.keywords += VideoCodec.availableCases.map(\.displayName)
            case .translationProvider:
                entry.keywords += TranslationProviderKind.allCases.map(\.captureDisplayNameKey)
                entry.keywords.append(viewModel.translationConnectionSummary)
            default:
                break
            }
            return entry
        }
        for kind in PermissionSettingsView.canonicalOrder {
            let keywords = viewModel.knownPermissionStatus(for: kind).map { status in
                [status.isGranted ? "Allowed" : "Needs Access",
                 kind.primaryAction(for: status) == .request ? "Request" : "Open Settings"]
            } ?? []
            items.append(Entry(
                .permission(kind), .permissions, "Privacy & Security", PermissionSettingsView.rowTitle(for: kind),
                PermissionSettingsView.rowSubtitle(for: kind), keywords: keywords
            ))
        }
        if viewModel.capturePresetsEnabled {
            let builtins = CapturePreset.builtinAspectRatios.filter { $0 != .freeform } + CapturePreset.builtinFixedSizes
            for preset in builtins {
                items.append(Entry(
                    .builtinPreset(preset.id), .screenshots, "Capture Presets",
                    preset.localizedDisplayName(isBuiltIn: true), keywords: [preset.displayName], verbatim: true
                ))
            }
            for (index, preset) in viewModel.customCapturePresets.enumerated() {
                items.append(Entry(
                    .customPreset(index, preset), .screenshots, "Capture Presets",
                    preset.localizedDisplayName(isBuiltIn: false), keywords: ["Delete Custom Preset"], verbatim: true
                ))
            }
        }
        for var shortcut in shortcutEntries {
            if shortcut.id == .shortcut("captureAllInOne"), viewModel.shortcutAvailability.canSwap {
                shortcut.keywords += [
                    "Swap Smart Screenshot and Capture Area shortcuts",
                    "Swap Smart Screenshot with Capture Area (under Advanced Shortcuts)",
                ]
            }
            items.append(shortcut)
        }
        if let action = viewModel.shortcutAvailability.systemAction {
            items.append(Entry(.systemShortcuts, .shortcuts, "Advanced Shortcuts", action.rawValue,
                               keywords: ["⇧⌘3", "⇧⌘4", "⇧⌘5"]))
        }
        for shortcut in ShortcutSettingsView.contextualShortcuts {
            items.append(Entry(.contextual(shortcut.id), .shortcuts, "Contextual Shortcuts", shortcut.action,
                               shortcut.scope, keywords: shortcut.shortcuts))
        }
        return items
    }

    // Looking up a recorder by its storage key avoids registering its initial binding during search.
    static let shortcutNames = shortcutEntries.compactMap { entry -> KeyboardShortcuts.Name? in
        guard case .shortcut(let name) = entry.id else { return nil }
        return KeyboardShortcuts.Name(rawValue: name)
    }

    private static let shortcutEntries: [Entry] = [
        .init(.shortcut("captureAllInOne"), .shortcuts, "Capture Shortcuts", "Smart Screenshot"),
        .init(.shortcut("recordScreen"), .shortcuts, "Capture Shortcuts", "Smart Recording"),
        .init(.shortcut("captureArea"), .shortcuts, "Advanced Shortcuts", "Capture Area"),
        .init(.shortcut("captureFullscreen"), .shortcuts, "Advanced Shortcuts", "Capture Fullscreen"),
        .init(.shortcut("captureWindow"), .shortcuts, "Advanced Shortcuts", "Capture Window"),
        .init(.shortcut("captureText"), .shortcuts, "Advanced Shortcuts", "Capture Text (OCR)"),
        .init(.shortcut("captureScrolling"), .shortcuts, "Advanced Shortcuts", "Scrolling Capture",
              keywords: ["滚动", "滚动截图", "长截图", "长截屏", "长图", "滾動截圖", "長截圖", "長截屏", "長圖",
                         "gundong", "Long Screenshot", "Long Capture", "Scroll", "full page", "Customizable Shortcuts"]),
        .init(.shortcut("captureSubtitles"), .shortcuts, "Advanced Shortcuts", "Subtitle Capture"),
        .init(.shortcut("appendSubtitle"), .shortcuts, "Advanced Shortcuts", "Append Subtitle",
              keywords: ["Available during manual subtitle capture from the screen."]),
        .init(.shortcut("selfTimerCapture"), .shortcuts, "Advanced Shortcuts", "Self-Timer"),
        .init(.shortcut("captureAreaToClipboard"), .shortcuts, "Advanced Shortcuts", "Capture Area to Clipboard"),
        .init(.shortcut("captureAreaAndAnnotate"), .shortcuts, "Advanced Shortcuts", "Capture Area & Annotate"),
        .init(.shortcut("captureAreaAndPin"), .shortcuts, "Advanced Shortcuts", "Capture Area & Pin"),
        .init(.shortcut("pinFromClipboard"), .shortcuts, "Advanced Shortcuts", "Pin from Clipboard",
              keywords: ["Float copied images, text, colors, or files above other windows"]),
        .init(.shortcut("editClipboardImage"), .shortcuts, "Advanced Shortcuts", "Edit Clipboard Image",
              keywords: ["Open the image currently copied to the clipboard in Annotate"]),
        .init(.shortcut("togglePins"), .shortcuts, "Advanced Shortcuts", "Hide / Show All Pins"),
        .init(.shortcut("captureAndTranslate"), .shortcuts, "Advanced Shortcuts", "Capture & Translate"),
        .init(.shortcut("translateSelectedText"), .shortcuts, "Advanced Shortcuts", "Translate Selected Text"),
        .init(.shortcut("translateTypedText"), .shortcuts, "Advanced Shortcuts", "Translate Typed Text"),
        .init(.shortcut("captureLastArea"), .shortcuts, "Advanced Shortcuts", "Capture Previous Area"),
        .init(.shortcut("recordFullscreen"), .shortcuts, "Advanced Shortcuts", "Record Full Screen"),
    ]
}

private extension SettingsItem {
    @MainActor
    func isAvailable(in model: PreferencesViewModel, updates: UpdateManager?) -> Bool {
        switch self {
        case .menuBarLeftClickAction, .menuBarRightClickAction, .menuBarItems:
            return model.showMenuBarIcon
        case .offlineMode:
            return !model.isOfflineModeManaged
        case .offlineRelaunch:
            return model.offlineModeRequiresRelaunch
        case .checkAutomatically, .updateFrequency, .installAutomatically, .checkForUpdates:
            guard let updates, !model.isOfflineModeActive, !updates.isOffline else { return false }
            if self == .checkForUpdates { return updates.canCheckForUpdates }
            return self == .checkAutomatically || updates.automaticallyChecksForUpdates
        case .screenshotClipboardFormat:
            return model.screenshotClipboardContent == .image
        case .screenshotOutputQualityPercent:
            return model.screenshotOutputFormat.isLossy
        case .screenshotTimestampPosition, .screenshotTimestampFormat, .screenshotTimestampColorHex, .screenshotTimestampFontSize:
            return model.screenshotTimestampEnabled
        case .addCapturePreset:
            return model.capturePresetsEnabled
        case .quickAccessAutoCloseInterval:
            return model.quickAccessAutoClose
        case .translationProvider:
            return !model.isOfflineModeActive
        case .translationAPIKey, .translationProviderModel, .translationProviderEndpoint, .testProviderConnection:
            let provider = model.translationProvider
            guard !model.isOfflineModeActive, provider.requiresAPIKey else { return false }
            if self == .translationProviderModel { return provider.supportsModel }
            if self == .translationProviderEndpoint { return provider.supportsEndpoint }
            return true
        default:
            return true
        }
    }
}
