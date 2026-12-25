// App/Sources/Support/WindowDrag.swift
import AppKit
import SwiftUI

/// Drags its window with the native window drag once the pointer moves; a press that never moves is a tap.
struct WindowDragHandle: NSViewRepresentable {
    var onTap: (() -> Void)?
    /// Receives the window's new origin in screen coordinates.
    var onDragEnded: ((NSPoint) -> Void)?

    final class HandleView: NSView {
        var onTap: (() -> Void)?
        var onDragEnded: ((NSPoint) -> Void)?
        /// Seam for unit tests to exercise drag completion without entering
        /// AppKit's live window-drag tracking loop.
        var performWindowDrag: (NSWindow, NSEvent) -> Void = { window, event in
            window.performDrag(with: event)
        }
        /// Seam for unit tests to observe or simulate primary mouse button state
        /// during asynchronous `performDrag(with:)` tracking.
        var isPrimaryMouseButtonPressed: () -> Bool = {
            (NSEvent.pressedMouseButtons & 1) != 0
        }
        /// Poll interval for the cancellable button-release fallback when AppKit
        /// completes `performDrag(with:)` without delivering `.leftMouseUp`.
        var buttonReleasePollInterval: TimeInterval = 0.05
        /// Exposed for unit tests to verify observers and event monitors are
        /// torn down once a drag finishes or the view/window tears down.
        private(set) var hasActiveDragTracking = false

        private var mouseDownEvent: NSEvent?
        private var isDragging = false
        private var didWindowMoveDuringDrag = false
        private var dragStartOrigin: NSPoint?
        private var dragTrackingGeneration: UInt64 = 0
        nonisolated(unsafe) private var didMoveObserver: NSObjectProtocol?
        nonisolated(unsafe) private var willCloseObserver: NSObjectProtocol?
        nonisolated(unsafe) private var mouseUpMonitor: Any?
        nonisolated(unsafe) private var buttonReleaseWorkItem: DispatchWorkItem?

        deinit {
            buttonReleaseWorkItem?.cancel()
            if let didMoveObserver {
                NotificationCenter.default.removeObserver(didMoveObserver)
            }
            if let willCloseObserver {
                NotificationCenter.default.removeObserver(willCloseObserver)
            }
            if let mouseUpMonitor {
                NSEvent.removeMonitor(mouseUpMonitor)
            }
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            if newWindow !== window {
                cancelActiveDragTracking()
            }
        }

        override func mouseDown(with event: NSEvent) {
            if isDragging {
                finishDrag(reportOrigin: didWindowMoveDuringDrag)
            }
            mouseDownEvent = event
            isDragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard !isDragging, let mouseDownEvent, let window else { return }
            let start = mouseDownEvent.locationInWindow
            let current = event.locationInWindow
            guard hypot(current.x - start.x, current.y - start.y) >= 4 else { return }

            isDragging = true
            let originBeforeDrag = window.frame.origin
            dragStartOrigin = originBeforeDrag
            didWindowMoveDuringDrag = false
            installDragTracking(for: window)

            // `NSWindow.performDrag(with:)` returns immediately while WindowServer
            // tracks the drag asynchronously, posting `didMoveNotification` as the
            // window moves and optionally omitting `.leftMouseUp` once the drag ends.
            performWindowDrag(window, mouseDownEvent)

            // If `performWindowDrag` completed synchronously (e.g. a unit-test seam
            // that repositions the window inside the closure without synthesizing
            // `leftMouseUp`, or a synchronous drag after mouse release), finalize
            // now instead of waiting for a `mouseUp` that will not arrive.
            let movedSynchronously = didWindowMoveDuringDrag || window.frame.origin != originBeforeDrag
            if isDragging, movedSynchronously, !isPrimaryMouseButtonPressed() {
                finishDrag(reportOrigin: true)
            } else if isDragging {
                scheduleButtonReleaseFallback()
            }
        }

        override func mouseUp(with event: NSEvent) {
            if isDragging {
                finishDrag(reportOrigin: true)
                return
            }
            defer {
                mouseDownEvent = nil
                isDragging = false
            }
            guard mouseDownEvent != nil, let window, window.isVisible else { return }
            onTap?()
        }

        private func installDragTracking(for window: NSWindow) {
            removeDragTrackingObservers()
            hasActiveDragTracking = true

            didMoveObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification,
                object: window,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        guard let self, self.isDragging else { return }
                        self.didWindowMoveDuringDrag = true
                        self.scheduleButtonReleaseFallback()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        guard let self, self.isDragging else { return }
                        self.didWindowMoveDuringDrag = true
                        self.scheduleButtonReleaseFallback()
                    }
                }
            }

            willCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: nil
            ) { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.cancelActiveDragTracking()
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.cancelActiveDragTracking()
                    }
                }
            }

            mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, self.isDragging else { return }
                    self.finishDrag(reportOrigin: true)
                }
                return event
            }
        }

        private func scheduleButtonReleaseFallback() {
            buttonReleaseWorkItem?.cancel()
            dragTrackingGeneration &+= 1
            let generation = dragTrackingGeneration
            let interval = max(buttonReleasePollInterval, 0.005)
            let workItem = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self,
                          self.isDragging,
                          self.dragTrackingGeneration == generation else { return }
                    if self.isPrimaryMouseButtonPressed() {
                        self.scheduleButtonReleaseFallback()
                        return
                    }
                    let moved = self.didWindowMoveDuringDrag
                        || self.window.map { $0.frame.origin != self.dragStartOrigin } == true
                    self.finishDrag(reportOrigin: moved)
                }
            }
            buttonReleaseWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
        }

        private func finishDrag(reportOrigin: Bool) {
            let targetWindow = window
            removeDragTrackingObservers()
            isDragging = false
            mouseDownEvent = nil
            didWindowMoveDuringDrag = false
            dragStartOrigin = nil
            guard reportOrigin, let targetWindow, targetWindow.isVisible else { return }
            onDragEnded?(targetWindow.frame.origin)
        }

        private func cancelActiveDragTracking() {
            removeDragTrackingObservers()
            isDragging = false
            mouseDownEvent = nil
            didWindowMoveDuringDrag = false
            dragStartOrigin = nil
        }

        private func removeDragTrackingObservers() {
            dragTrackingGeneration &+= 1
            buttonReleaseWorkItem?.cancel()
            buttonReleaseWorkItem = nil
            if let didMoveObserver {
                NotificationCenter.default.removeObserver(didMoveObserver)
                self.didMoveObserver = nil
            }
            if let willCloseObserver {
                NotificationCenter.default.removeObserver(willCloseObserver)
                self.willCloseObserver = nil
            }
            if let mouseUpMonitor {
                NSEvent.removeMonitor(mouseUpMonitor)
                self.mouseUpMonitor = nil
            }
            hasActiveDragTracking = false
        }
    }

    func makeNSView(context: Context) -> HandleView {
        let view = HandleView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ nsView: HandleView, context: Context) {
        nsView.onTap = onTap
        nsView.onDragEnded = onDragEnded
    }
}

extension View {
    /// Lets the empty space of this view drag its window; controls on top keep their clicks.
    func dragsWindow() -> some View {
        background(WindowDragHandle())
    }
}
