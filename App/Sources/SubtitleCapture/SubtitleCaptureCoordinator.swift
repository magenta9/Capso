import AppKit
import CaptureKit
import Observation
import SharedKit
import SubtitleKit
import UniformTypeIdentifiers

/// One session owns either the floating player controls or the movie editor.
@MainActor
@Observable
final class SubtitleCaptureCoordinator {
    private weak var owner: CaptureCoordinator?
    private let settings: AppSettings
    private(set) var controller: SubtitleCaptureController?
    private(set) var window: SubtitleCaptureWindow?
    private(set) var overlay: ScreenSubtitleOverlay?
    private(set) var opening: Task<Void, Never>?
    private var choosingMovie = false
    @ObservationIgnored var pasteboard = NSPasteboard.general
    @ObservationIgnored var clipboardDirectory = QuickAccessDragFileStore().directory.appendingPathComponent("Subtitles")
    @ObservationIgnored var makeScreenSource = SubtitleSource.screen(displayID:selection:)

    init(owner: CaptureCoordinator, settings: AppSettings) {
        self.owner = owner
        self.settings = settings
    }

    var isActive: Bool { controller != nil || opening != nil || choosingMovie }
    var isCapturingScreen: Bool { overlay != nil || opening != nil || choosingMovie }

    func canBegin() -> Bool {
        if let window, let screen = NSScreen.main {
            window.show(on: screen)
        }
        return !isActive && !SavePanelPresentation.isPresenting
    }

    func chooseMovie(using provider: (() -> [URL])?) {
        guard canBegin() else { return }
        choosingMovie = true
        let open: @MainActor ([URL]) -> Void = { [weak self] urls in
            guard let self else { return }
            choosingMovie = false
            guard let url = urls.first, let screen = NSScreen.main else { return }
            openMovie(url, on: screen)
        }
        if let provider {
            open(provider())
        } else {
            let panel = NSOpenPanel()
            panel.allowedContentTypes = [.movie]
            panel.allowsMultipleSelection = false
            panel.canChooseDirectories = false
            SavePanelPresentation.presentOpenPanel(panel, completion: open)
        }
    }

    func openMovie(_ url: URL, on screen: NSScreen) {
        guard !isActive else { return }
        let origin = SubtitleOrigin(displayID: screen.displayID, appName: url.deletingPathExtension().lastPathComponent)
        begin(on: screen, origin: origin) {
            try await Self.validateMovie(url)
            return try await SubtitleSession(source: .video(url: url))
        }
    }

    nonisolated private static func validateMovie(_ url: URL) async throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isReadableKey, .contentTypeKey])
        guard values.isRegularFile == true, values.isReadable == true,
              values.contentType?.conforms(to: .movie) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func openScreen(
        rect: CGRect, screen: NSScreen, frozenImage: CGImage?,
        appName: String? = nil, appBundleIdentifier: String? = nil
    ) {
        guard !isActive else { return }
        let rect = rect.intersection(CGRect(origin: .zero, size: screen.frame.size))
        let size = screen.frame.size
        let origin = SubtitleOrigin(
            displayID: screen.displayID, appName: appName, appBundleIdentifier: appBundleIdentifier,
            selection: rect, screenHeight: size.height
        )
        begin(on: screen, origin: origin) { [makeScreenSource] in
            let selection = try SubtitleScreenSelection(rect: rect, screenSize: size, frozenImage: frozenImage)
            return try await SubtitleSession(
                source: makeScreenSource(origin.displayID, selection),
                firstFrame: selection.firstFrame
            )
        }
    }

    private func begin(
        on screen: NSScreen, origin: SubtitleOrigin,
        load: @escaping @MainActor () async throws -> SubtitleSession
    ) {
        opening = Task { [weak self] in
            defer { self?.opening = nil }
            do {
                let session = try await load()
                try Task.checkCancellation()
                guard let self, owner != nil else { return }
                present(session, on: screen, origin: origin)
            } catch is CancellationError {
                return
            } catch {
                self?.owner?.showToast(
                    error.localizedDescription, icon: "exclamationmark.triangle", iconColor: .systemOrange, screen: screen
                )
            }
        }
    }

    private func present(_ session: SubtitleSession, on screen: NSScreen, origin: SubtitleOrigin) {
        let controller = SubtitleCaptureController(session: session)
        self.controller = controller
        controller.onClose = { [weak self, weak controller] in
            guard let self, self.controller === controller else { return }
            overlay?.close()
            overlay = nil
            window = nil
            self.controller = nil
        }
        controller.prepareOutput = { [weak self, weak controller] output in
            guard let self, let controller else { return { _ in throw CancellationError() } }
            let plan = SubtitleDelivery(
                output, origin: origin, settings: settings, pasteboard: pasteboard, clipboardDirectory: clipboardDirectory
            )
            let revision = session.stack.revisionID
            return { [weak self, weak controller] export in
                guard let self, let owner, let controller, self.controller === controller else {
                    throw CancellationError()
                }
                try await plan.deliver(export, to: owner, session: controller.session, revision: revision)
            }
        }
        if let selection = origin.selection {
            let overlay = ScreenSubtitleOverlay(controller: controller, selection: selection, screen: screen)
            self.overlay = overlay
            overlay.show()
        } else {
            let window = SubtitleCaptureWindow(controller: controller)
            self.window = window
            window.show(on: screen)
        }
    }
}
