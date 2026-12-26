// App/Sources/Preferences/PreferencesWindow.swift
import AppKit
import SwiftUI
import SharedKit

@MainActor
final class PreferencesWindow {
    private var presentation: (window: NSWindow, navigation: PreferencesNavigation)?
    private let viewModel: PreferencesViewModel
    private let updateManager: UpdateManager?

    init(
        settings: AppSettings,
        permissionManager: PermissionManager,
        updateManager: UpdateManager? = nil,
        networkPolicy: NetworkPolicy = .process
    ) {
        viewModel = PreferencesViewModel(
            settings: settings,
            permissionManager: permissionManager,
            networkPolicy: networkPolicy
        )
        self.updateManager = updateManager
    }

    func show(tab: PreferencesTab? = nil) {
        if let presentation {
            presentation.navigation.show(tab ?? presentation.navigation.selectedTab)
            presentation.window.makeKeyAndOrderFront(nil)
        } else {
            let content = PreferencesView(viewModel: viewModel, updateManager: updateManager, initialTab: tab)
            let window = Self.makeWindow(content: content)
            presentation = (window, content.navigation)
            window.makeKeyAndOrderFront(nil)
            Self.applySizeLimits(to: window)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    private static let minimumSize = NSSize(width: 680, height: 480)
    private static let maximumSize = NSSize(width: 780, height: 860)

    static func applySizeLimits(to window: NSWindow) {
        // AppKit includes the toolbar in both size limits once SwiftUI attaches it.
        let extraHeight = window.minSize.height - minimumSize.height
        guard extraHeight > 0 else { return }
        window.minSize = NSSize(width: minimumSize.width, height: minimumSize.height - extraHeight)
        window.maxSize = NSSize(width: maximumSize.width, height: maximumSize.height - extraHeight)
    }

    static func makeWindow(content: PreferencesView) -> NSWindow {
        var style: NSWindow.StyleMask = [.titled, .closable, .resizable]
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            style.insert(.fullSizeContentView)
        }
#endif
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        window.identifier = DockPresenceController.windowIdentifier
        window.title = String(localized: "Capso Settings")
        window.minSize = minimumSize
        window.maxSize = maximumSize
        window.isReleasedWhenClosed = false
        window.center()

        // Liquid Glass-inspired background
        let visualEffect = NSVisualEffectView()
        visualEffect.blendingMode = .behindWindow
        visualEffect.material = .sidebar
        visualEffect.state = .active
        window.contentView = visualEffect

        let hostingView = NSHostingView(rootView: content)
        hostingView.sizingOptions = []
#if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            // This nested host must bridge the toolbar for the sidebar to surround the traffic lights.
            hostingView.sceneBridgingOptions = [.toolbars, .title]
        }
#endif
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        visualEffect.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: visualEffect.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: visualEffect.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: visualEffect.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: visualEffect.trailingAnchor),
            hostingView.widthAnchor.constraint(greaterThanOrEqualToConstant: minimumSize.width),
            hostingView.widthAnchor.constraint(lessThanOrEqualToConstant: maximumSize.width),
            hostingView.heightAnchor.constraint(greaterThanOrEqualToConstant: minimumSize.height),
            hostingView.heightAnchor.constraint(lessThanOrEqualToConstant: maximumSize.height),
        ])

        return window
    }
}
