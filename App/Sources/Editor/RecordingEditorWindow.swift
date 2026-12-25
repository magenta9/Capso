import AppKit
import Carbon.HIToolbox
import EditorKit
import SwiftUI
import UniformTypeIdentifiers

final class RecordingEditorWindow: NSWindow, NSWindowDelegate {

    private static let hostWindows = NSMapTable<EditorCoordinator, RecordingEditorWindow>.weakToWeakObjects()

    private let coordinator: EditorCoordinator
    private let titlebarAccessoryController: NSTitlebarAccessoryViewController
    var saveProjectPanelPresentation: SavePanelPresentation = .live

    static func hostWindow(for coordinator: EditorCoordinator) -> RecordingEditorWindow? {
        if let registered = hostWindows.object(forKey: coordinator) {
            return registered
        }
        return NSApp.windows
            .compactMap { $0 as? RecordingEditorWindow }
            .first { $0.coordinator === coordinator }
    }

    init(coordinator: EditorCoordinator) {
        self.coordinator = coordinator
        self.titlebarAccessoryController = NSTitlebarAccessoryViewController()

        let contentRect = NSRect(x: 0, y: 0, width: 1080, height: 720)
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )

        applyCapsoTier(.darkStudio)
        backgroundColor = CapsoPalette.nsStudioChrome
        identifier = DockPresenceController.windowIdentifier
        title = String(localized: "Recording Editor")
        minSize = NSSize(width: 880, height: 600)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        titlebarAppearsTransparent = false
        delegate = self

        let accessoryHostingView = NSHostingView(rootView: EditorTitlebarAccessoryView(coordinator: coordinator))
        accessoryHostingView.sizingOptions = [.intrinsicContentSize]
        titlebarAccessoryController.layoutAttribute = .trailing
        titlebarAccessoryController.view = accessoryHostingView
        addTitlebarAccessoryViewController(titlebarAccessoryController)

        let backingView = StudioChromeBackingView()
        contentView = backingView

        let editorView = RecordingEditorView(coordinator: coordinator) { [weak self] edited in
            self?.isDocumentEdited = edited
        }
        let hostingView = NSHostingView(rootView: editorView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        backingView.addSubview(hostingView)
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: backingView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: backingView.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: backingView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: backingView.trailingAnchor),
        ])

        Self.hostWindows.setObject(self, forKey: coordinator)
        updateTitle()
        coordinator.onProjectBundleChange = { [weak self] in self?.updateTitle() }
        coordinator.onRestoreFocus = { [weak self] in
            NSApp.activate(ignoringOtherApps: true)
            self?.makeKeyAndOrderFront(nil)
        }
        // Quitting doesn't close windows first.
        NotificationCenter.default.addObserver(
            self, selector: #selector(applicationWillTerminate),
            name: NSApplication.willTerminateNotification, object: nil
        )
    }

    private func updateTitle() {
        title = coordinator.projectBundleURL?.lastPathComponent ?? String(localized: "Recording Editor")
    }

    override func close() {
        if Self.hostWindows.object(forKey: coordinator) === self {
            Self.hostWindows.removeObject(forKey: coordinator)
        }
        coordinator.flushPendingProjectSave()
        super.close()
    }

    @objc private func applicationWillTerminate() {
        coordinator.flushPendingProjectSave()
    }

    // MARK: - Keyboard Shortcuts (Save, Undo/Redo, Delete, Frame Step, 1s Jump)

    private var isEditingTextInput: Bool {
        (firstResponder as? NSTextView)?.isEditable == true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let chars = event.charactersIgnoringModifiers?.lowercased()

        if !coordinator.isExporting, chars == "s" {
            switch flags {
            case .command:
                if coordinator.saveCurrentProjectInPlace() {
                    return true
                }
                if !event.isARepeat, attachedSheet == nil {
                    coordinator.presentSaveProjectPanel(using: saveProjectPanelPresentation)
                }
                return true
            case [.command, .shift]:
                if !event.isARepeat, attachedSheet == nil {
                    coordinator.presentSaveProjectPanel(using: saveProjectPanelPresentation)
                }
                return true
            default:
                break
            }
        }

        let isEditingText = isEditingTextInput
        if !coordinator.isExporting, !isEditingText, chars == "z" {
            switch flags {
            case .command:
                coordinator.undo()
                return true
            case [.command, .shift]:
                coordinator.redo()
                return true
            default:
                break
            }
        }
        // The playback shortcut would otherwise take the spaces typed in a caption.
        if isEditingText, event.charactersIgnoringModifiers == " ",
           event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            return false
        }
        let deleteKeys: Set<String> = ["\u{7F}", "\u{F728}"]
        if !coordinator.isExporting, !isEditingText,
           flags.isEmpty,
           let key = event.charactersIgnoringModifiers, deleteKeys.contains(key),
           coordinator.removeSelectedSegment() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !isEditingTextInput else {
            super.keyDown(with: event)
            return
        }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let relevantFlags = flags.subtracting([.numericPad, .function])
        let keyCode = Int(event.keyCode)

        // ← / → frame step, ⇧← / ⇧→ 1s jump
        if keyCode == kVK_LeftArrow {
            if relevantFlags == .shift {
                coordinator.jumpSeconds(-1.0)
            } else if relevantFlags.isEmpty {
                coordinator.stepFrame(forward: false)
            } else {
                super.keyDown(with: event)
            }
            return
        }

        if keyCode == kVK_RightArrow {
            if relevantFlags == .shift {
                coordinator.jumpSeconds(1.0)
            } else if relevantFlags.isEmpty {
                coordinator.stepFrame(forward: true)
            } else {
                super.keyDown(with: event)
            }
            return
        }

        super.keyDown(with: event)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !coordinator.isExporting else { return false }
        guard coordinator.needsRecordingSave else { return true }
        guard attachedSheet == nil, !SavePanelPresentation.isPresenting else { return false }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Save this recording before closing?")
        alert.informativeText = String(localized: "Discarding will delete the original recording and any unsaved edits.")
        alert.addButton(withTitle: String(localized: "Keep Editing")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: String(localized: "Save…"))
        alert.addButton(withTitle: String(localized: "Discard")).hasDestructiveAction = true
        alert.beginSheetModal(for: self) { [weak self] response in
            guard let self, !coordinator.isExporting else { return }
            switch response {
            case .alertSecondButtonReturn:
                // Audio-only export cannot preserve an unsaved video.
                coordinator.saveExport(format: coordinator.videoSaveFormat) { [weak self] in
                    guard let self, !coordinator.needsRecordingSave else { return }
                    close()
                }
            case .alertThirdButtonReturn:
                close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if Self.hostWindows.object(forKey: coordinator) === self {
            Self.hostWindows.removeObject(forKey: coordinator)
        }
        coordinator.closeEditor()
    }

    /// - Parameter preferredScreen: The screen to open on; `nil` means the one with keyboard focus.
    func showCentered(on preferredScreen: NSScreen? = nil) {
        guard let screen = preferredScreen ?? NSScreen.main else { return }
        setFrameOrigin(Self.centeredOrigin(for: frame.size, in: screen.visibleFrame))
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        // The first caption's text field gets the focus by default, and with it the playback shortcut.
        makeFirstResponder(nil)
    }
}

private final class StudioChromeBackingView: NSView {
    override var wantsUpdateLayer: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = CapsoPalette.nsStudioChrome.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        layer?.backgroundColor = CapsoPalette.nsStudioChrome.cgColor
    }
}

private struct EditorTitlebarAccessoryView: View {
    @Bindable var coordinator: EditorCoordinator

    var body: some View {
        HStack(spacing: 8) {
            if let status = coordinator.projectSaveStatusText {
                Text(verbatim: status)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(CapsoPalette.studioMutedText)
                    .lineLimit(1)
            }

            Button {
                coordinator.presentSaveProjectPanel()
            } label: {
                Label("Save Project…", systemImage: "square.and.arrow.down")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(coordinator.isExporting)
            .help("Save Project…")
        }
        .padding(.trailing, 8)
        .frame(height: 28)
        .tint(CapsoPalette.darkAccent)
        .environment(\.colorScheme, .dark)
    }
}

extension RecordingEditorWindow {
    nonisolated static func centeredOrigin(for size: NSSize, in visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.midY - size.height / 2)
    }
}

extension UTType {
    static let capsoProject = UTType(exportedAs: CapsoProjectBundle.utiIdentifier)
}

extension EditorCoordinator {
    func presentSaveProjectPanel(using presentation: SavePanelPresentation = .live) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.capsoProject]
        panel.nameFieldStringValue = projectBundleURL?.lastPathComponent
            ?? "Recording.\(CapsoProjectBundle.fileExtension)"
        panel.canCreateDirectories = true

        presentation.present(panel) { [weak self] url in
            guard let self else { return }
            onRestoreFocus?()
            guard let url else { return }
            do {
                try saveProjectBundle(to: url)
            } catch {
                Self.showProjectAlert(
                    String(localized: "Failed to Save Project"),
                    error: error,
                    in: RecordingEditorWindow.hostWindow(for: self)
                )
            }
        }
    }

    func presentImportSubtitlesPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = false

        SavePanelPresentation.presentOpenPanel(panel) { [weak self] urls in
            guard let self else { return }
            defer { onRestoreFocus?() }
            guard let url = urls.first else { return }
            // A failure is shown next to the button.
            _ = try? importSubtitles(from: url)
        }
    }

    func presentExportSubtitlesPanel(using presentation: SavePanelPresentation = .live) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "srt")].compactMap { $0 }
        let name = projectBundleURL?.deletingPathExtension().lastPathComponent ?? "Recording"
        panel.nameFieldStringValue = "\(name).srt"
        panel.canCreateDirectories = true

        presentation.present(panel) { [weak self] url in
            guard let self else { return }
            defer { onRestoreFocus?() }
            guard let url else { return }
            try? exportSubtitles(to: url, format: .srt)
        }
    }

    static func showProjectAlert(
        _ title: String,
        error: Error,
        in window: NSWindow? = nil,
        toastPresenter: ToastPresenter = .shared
    ) {
        let message: String = switch error as? CapsoProjectError {
        case .unsupportedSchemaVersion:
            String(localized: "This project was made with a newer version of Capso. Update Capso to open it.")
        case .missingMedia:
            String(localized: "The project's video file is missing.")
        case .missingManifest, .invalidBundle:
            String(localized: "The file is damaged or isn't a Capso project.")
        case nil:
            error.localizedDescription
        }

        if let window, window.isVisible, window.attachedSheet == nil {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = title
            alert.informativeText = message
            alert.addButton(withTitle: String(localized: "OK"))
            alert.beginSheetModal(for: window)
        } else {
            let toastMessage = message.isEmpty ? title : "\(title): \(message)"
            toastPresenter.show(
                message: toastMessage,
                icon: "exclamationmark.triangle.fill",
                iconColor: .recoveryWarning,
                surface: .darkHUD,
                autoDismissAfter: 4.0
            )
        }
    }
}
