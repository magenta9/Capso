import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

public struct WindowInfo: Identifiable, Sendable {
    public let id: CGWindowID
    public let title: String
    public let appName: String
    public let appBundleIdentifier: String?
    public let ownerPID: pid_t?
    public let frame: CGRect
    public let isOnScreen: Bool
    public let windowLayer: Int

    public init(
        id: CGWindowID, title: String, appName: String, appBundleIdentifier: String? = nil,
        ownerPID: pid_t? = nil, frame: CGRect, isOnScreen: Bool = true, windowLayer: Int = 0
    ) {
        self.id = id
        self.title = title
        self.appName = appName
        self.appBundleIdentifier = appBundleIdentifier
        self.ownerPID = ownerPID
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.windowLayer = windowLayer
    }

    public init(from scWindow: SCWindow) {
        let trimmedTitle = scWindow.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallbackTitle = scWindow.owningApplication?.applicationName ?? "Untitled Window"
        self.init(
            id: scWindow.windowID, title: trimmedTitle.isEmpty ? fallbackTitle : trimmedTitle,
            appName: scWindow.owningApplication?.applicationName ?? "",
            appBundleIdentifier: scWindow.owningApplication?.bundleIdentifier,
            ownerPID: scWindow.owningApplication?.processID, frame: scWindow.frame,
            isOnScreen: scWindow.isOnScreen, windowLayer: scWindow.windowLayer
        )
    }
}

public struct DisplayInfo: Identifiable, Sendable {
    public let id: CGDirectDisplayID
    public let width: Int
    public let height: Int
    public let frame: CGRect

    public init(from scDisplay: SCDisplay) {
        self.id = scDisplay.displayID
        self.width = scDisplay.width
        self.height = scDisplay.height
        self.frame = scDisplay.frame
    }
}

public enum ContentEnumerator {
    public static func windows() async throws -> [WindowInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let candidates = content.windows
            .filter { isCaptureCandidate($0) }
            .map { WindowInfo(from: $0) }
        return orderedFrontToBack(candidates, id: \.id, zOrder: currentZOrder())
    }

    static func isCaptureCandidate(_ window: SCWindow) -> Bool {
        let myBundleID = Bundle.main.bundleIdentifier
        let trimmedTitle = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let appName = window.owningApplication?.applicationName ?? ""

        return isCaptureCandidate(
            frame: window.frame,
            isOnScreen: window.isOnScreen,
            title: trimmedTitle,
            appName: appName,
            appBundleIdentifier: window.owningApplication?.bundleIdentifier,
            hasOwningApplication: window.owningApplication != nil,
            windowLayer: window.windowLayer,
            isOwnAppWindow: window.owningApplication?.bundleIdentifier == myBundleID
        )
    }

    /// `SCShareableContent.windows` is not guaranteed to be in z-order, so
    /// hit testing against it can pick a window hidden behind the frontmost
    /// one. `CGWindowListCopyWindowInfo` returns on-screen windows
    /// front-to-back; use it as the authoritative stacking order.
    private static func currentZOrder() -> [CGWindowID] {
        onScreenWindows().compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
    }

    private static func onScreenWindows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] ?? []
    }

    /// Resolve the first click against the same desktop the user sees, before presenting any overlays.
    @MainActor
    public static func windowsSnapshot() -> [WindowInfo] {
        let rows = onScreenWindows()
        let apps = Dictionary(NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
                              uniquingKeysWith: { first, _ in first })
        return rows.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  (row[kCGWindowAlpha as String] as? CGFloat ?? 1) > 0,
                  row[kCGWindowSharingState as String] as? UInt32 != CGWindowSharingType.none.rawValue else {
                return nil
            }
            let pid = row[kCGWindowOwnerPID as String] as? pid_t
            let app = pid.flatMap { apps[$0] }
            let owner = row[kCGWindowOwnerName as String] as? String
            let name = app?.localizedName ?? owner ?? ""
            let title = (row[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let layer = row[kCGWindowLayer as String] as? Int ?? 0
            guard isCaptureCandidate(
                frame: frame, isOnScreen: true, title: title, appName: app == nil ? "" : name,
                appBundleIdentifier: app?.bundleIdentifier, hasOwningApplication: app != nil,
                windowLayer: layer, isOwnAppWindow: pid == ProcessInfo.processInfo.processIdentifier
            ) else { return nil }
            return WindowInfo(
                id: id, title: title.isEmpty ? name : title, appName: name,
                appBundleIdentifier: app?.bundleIdentifier, ownerPID: pid, frame: frame, windowLayer: layer
            )
        }
    }

    /// Sorts windows to match `zOrder` (front-to-back). Windows missing from
    /// `zOrder` keep their relative order and go after the known ones.
    static func orderedFrontToBack<Window>(
        _ windows: [Window],
        id: (Window) -> CGWindowID,
        zOrder: [CGWindowID]
    ) -> [Window] {
        guard !zOrder.isEmpty else { return windows }
        let rank = Dictionary(zOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return windows.enumerated()
            .sorted { lhs, rhs in
                let l = rank[id(lhs.element)] ?? Int.max
                let r = rank[id(rhs.element)] ?? Int.max
                return l != r ? l < r : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    /// System overlays that sit above app windows and steal hit testing.
    /// `com.apple.dock` owns a transparent display-sized window at layer 20.
    private static let excludedSystemOverlayBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
        "com.apple.wallpaper",
    ]

    static func isCaptureCandidate(
        frame: CGRect,
        isOnScreen: Bool,
        title: String,
        appName: String,
        appBundleIdentifier: String?,
        hasOwningApplication: Bool,
        windowLayer: Int,
        isOwnAppWindow: Bool
    ) -> Bool {
        if let bundleID = appBundleIdentifier,
           excludedSystemOverlayBundleIDs.contains(bundleID) {
            return false
        }

        let hasUsableLabel = !title.isEmpty || !appName.isEmpty
        let hasIdentifiedOwningApplication = !appName.isEmpty
            || !(appBundleIdentifier?.isEmpty ?? true)
        let isSystemMenuBar = !hasIdentifiedOwningApplication
            && windowLayer == Int(CGWindowLevelForKey(.mainMenuWindow))
        let isElevatedApplicationWindow = hasOwningApplication
            && windowLayer > 0
            && windowLayer < Int(CGWindowLevelForKey(.screenSaverWindow))
        let hasUsableSize = frame.width > 100
            && (frame.height > 50 || (isSystemMenuBar && frame.height >= 20))

        return hasUsableSize
            && isOnScreen
            && (hasOwningApplication || isSystemMenuBar)
            && (hasUsableLabel || isSystemMenuBar)
            && (windowLayer == 0
                || isOwnAppWindow
                || isElevatedApplicationWindow
                || isSystemMenuBar)
    }

    public static func displays() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.map { DisplayInfo(from: $0) }
    }

    public static func scWindow(for windowID: CGWindowID) async throws -> SCWindow? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.windows.first { $0.windowID == windowID }
    }

    public static func scDisplay(for displayID: CGDirectDisplayID) async throws -> SCDisplay? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.first { $0.displayID == displayID }
    }

    public static func mainDisplay() async throws -> SCDisplay? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.displays.first { $0.displayID == CGMainDisplayID() }
    }
}
