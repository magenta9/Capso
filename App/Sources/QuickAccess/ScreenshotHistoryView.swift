import AppKit
import CaptureKit

extension CaptureMode {
    var historyLabel: String {
        switch self {
        case .area: String(localized: "Area")
        case .window: String(localized: "Window")
        case .scrolling: String(localized: "Long Screenshot")
        case .fullscreen: String(localized: "Full Screen")
        case .subtitles: String(localized: "Subtitles")
        }
    }
}

@MainActor
final class ScreenshotHistoryView: NSView {
    private let allItems: [ScreenshotHistoryItem]
    private var items: [ScreenshotHistoryItem]
    private var index: Int
    private let filters: [(mode: CaptureMode?, button: HistoryButton)] =
        [nil, CaptureMode.area, .window, .scrolling].map { mode in
            (mode, HistoryButton(mode?.historyLabel ?? String(localized: "All")))
        }
    private let previous = circle("chevron.left", String(localized: "Previous Screenshot"))
    private let next = circle("chevron.right", String(localized: "Next Screenshot"))
    let closeButton = circle("xmark", String(localized: "Close"), size: 24)
    let restoreButton: NSButton = HistoryButton(String(localized: "Reopen in Quick Access"), primary: true)
    private let title = NSTextField(labelWithString: "")
    private let time = NSTextField(labelWithString: "")
    private let dateFormatter = DateFormatter()
    private let strip = NSView()
    private let track = NSView()
    private let fade = CAGradientLayer()
    private var previews: [HistoryThumbnail] = []
    private var settleTask: Task<Void, Never>?
    private var position: CGFloat = 0
    private var stride: CGFloat = 1
    var onAnnotate: ((UUID) -> Void)?
    override var isFlipped: Bool { true }
    var selectedID: UUID? { items.isEmpty ? nil : items[index].id }

    init(items: [ScreenshotHistoryItem], selectedID: UUID?) {
        self.allItems = items
        self.items = items
        index = items.firstIndex { $0.id == selectedID } ?? 0
        super.init(frame: NSRect(x: 0, y: 0, width: 964, height: 318))
        wantsLayer = true
        layer?.backgroundColor = CapsoPalette.nsDarkHUDControlFill.cgColor
        layer?.cornerRadius = 14
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = CapsoPalette.nsDarkHUDRim.cgColor
        for (mode, button) in filters {
            button.isEnabled = mode == nil || items.contains { $0.mode == mode }
            button.state = mode == nil ? .on : .off
            button.target = self
            button.action = #selector(filter(_:))
            addSubview(button)
        }
        for button in [previous, next] {
            button.target = self
            button.action = #selector(step(_:))
        }
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingTail
        title.usesSingleLineMode = true
        time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        time.textColor = .white.withAlphaComponent(0.68)
        time.usesSingleLineMode = true
        time.lineBreakMode = .byTruncatingTail
        dateFormatter.doesRelativeDateFormatting = true
        dateFormatter.dateStyle = .short
        dateFormatter.timeStyle = .short
        fade.colors = [NSColor.clear, .black, .black, .clear].map(\.cgColor)
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        strip.wantsLayer = true
        strip.layer?.mask = fade
        strip.clipsToBounds = true
        track.wantsLayer = true
        strip.addSubview(track)
        addSubview(strip)
        [closeButton, previous, next, title, time, restoreButton].forEach(addSubview)
        reload()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static func circle(_ symbol: String, _ label: String, size: CGFloat = 30) -> FloatingChromeButton {
        let button = FloatingChromeButton(frame: NSRect(x: 0, y: 0, width: size, height: size))
        button.chromeStyle = .darkHUD
        button.title = ""
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: size / 2, weight: .semibold))
        button.toolTip = label
        button.cell?.setAccessibilityLabel(label)
        return button
    }

    func fittedSize(in visible: NSSize) -> NSSize {
        let compact = visible.width < 660
        let width = min(964, visible.width - (compact ? 24 : 36))
        let shotWidth = compact ? min(240, 0.62 * visible.width) : min(256, 0.26 * visible.width)
        return NSSize(width: width, height: min(visible.height - 24, 152 + (shotWidth / 1.54).rounded()))
    }

    override func layout() {
        super.layout()
        let top = layoutFilters()
        strip.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(24, bounds.height - top - 81))
        let side: CGFloat = bounds.width < 376 ? 8 : 10
        previous.setFrameOrigin(NSPoint(x: side, y: strip.frame.midY - 15))
        next.setFrameOrigin(NSPoint(x: bounds.width - side - 30, y: strip.frame.midY - 15))
        layoutPreviews()
        layoutFooter()
    }

    private func layoutFilters() -> CGFloat {
        let compact = bounds.width < 376
        let gap: CGFloat = compact ? 6 : 8
        let available = bounds.width - (compact ? 52 : 84)
        let labels = filters.map { ceil($0.button.attributedTitle.size().width) }
        let wrap = labels.reduce(0, +) + gap * 3 + 40 > available
        let rows = wrap ? [0..<3, 3..<4] : [filters.indices]
        for (row, indices) in rows.enumerated() {
            let count = CGFloat(indices.count)
            let width = labels[indices].reduce(0, +) + (count - 1) * gap
            let padding = min(compact ? 22 : 28, floor((available - width) / count))
            var x = (bounds.midX - (width + count * padding) / 2 - (compact ? 14 : 0)).rounded()
            for i in indices {
                let button = filters[i].button
                button.frame = NSRect(x: x, y: 16 + CGFloat(row) * 33, width: labels[i] + padding, height: 27)
                x += button.frame.width + gap
            }
        }
        closeButton.setFrameOrigin(NSPoint(x: bounds.width - 36, y: compact ? 18 : 12))
        return wrap ? 86 : 53
    }

    private func layoutPreviews() {
        fade.frame = strip.bounds
        let edge = min(0.5, 37 / max(1, bounds.width))
        fade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        let shotHeight = min(strip.bounds.height - 18, max(1, (bounds.width - 96) / 1.54))
        let shotWidth = (shotHeight * 1.54).rounded()
        stride = shotWidth + min(22, max(14, (bounds.width * 0.023).rounded()))
        track.setFrameSize(NSSize(width: stride * CGFloat(items.count), height: strip.bounds.height))
        for (i, button) in previews.enumerated() {
            button.frame = NSRect(x: CGFloat(i) * stride, y: (strip.bounds.height - shotHeight - 6) / 2,
                                  width: shotWidth + 6, height: shotHeight + 6)
        }
        positionTrack()
    }

    private func layoutFooter() {
        let timeWidth = min(ceil(time.intrinsicContentSize.width) + 4, max(0, bounds.width - 94))
        let titleWidth = min(ceil(title.intrinsicContentSize.width) + 4, max(0, bounds.width - timeWidth - 42))
        let start = (bounds.midX - (titleWidth + timeWidth + 10) / 2).rounded()
        title.frame = NSRect(x: start, y: bounds.height - 77, width: titleWidth, height: 17)
        time.frame = NSRect(x: title.frame.maxX + 10, y: title.frame.minY + 1, width: timeWidth, height: 17)
        let actionWidth = min(ceil(restoreButton.attributedTitle.size().width) + 54, bounds.width - 24)
        restoreButton.frame = NSRect(x: bounds.midX - actionWidth / 2, y: bounds.height - 49, width: actionWidth, height: 32)
    }

    private func positionTrack(animated: Bool = false) {
        guard let first = previews.first else { return }
        let start = track.layer?.presentation()?.position.x ?? track.frame.minX
        track.setFrameOrigin(NSPoint(x: strip.bounds.midX - first.frame.midX - position * stride, y: 0))
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = start
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        animation.duration = 0.18
        track.layer?.add(animation, forKey: "position.x")
    }

    private func reload() {
        settleTask?.cancel()
        track.layer?.removeAnimation(forKey: "position.x")
        previews.forEach { $0.removeFromSuperview() }
        previews = items.map { item in
            let button = HistoryThumbnail(item, date: dateFormatter.string(from: item.timestamp))
            button.target = self
            button.action = #selector(choose(_:))
            button.annotate = { [weak self, id = item.id] in self?.onAnnotate?(id) }
            button.drag = { [weak self] delta in
                if let delta { self?.pan(by: delta) } else { self?.settle() }
            }
            track.addSubview(button)
            return button
        }
        position = CGFloat(index)
        updateSelection()
    }

    @objc private func choose(_ sender: HistoryThumbnail) {
        guard let target = previews.firstIndex(of: sender) else { return }
        index = target
        updateSelection()
        // Keep the same thumbnail under the pointer for the second click.
        settle(after: sender.isMouseClick ? NSEvent.doubleClickInterval : 0)
    }

    private func settle(after delay: TimeInterval = 0) {
        settleTask?.cancel()
        if delay > 0 {
            settleTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                self?.settle()
            }
            return
        }
        position = CGFloat(index)
        positionTrack(animated: true)
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
        let delta = abs(dx) > abs(dy) ? dx : dy
        guard delta.isFinite, delta != 0, items.count > 1 else { return }
        guard event.hasPreciseScrollingDeltas else {
            move(by: delta > 0 ? -1 : 1)
            return
        }
        pan(by: delta)
        settle(after: 0.11)
    }

    private func pan(by delta: CGFloat) {
        settleTask?.cancel()
        track.layer?.removeAnimation(forKey: "position.x")
        position = min(CGFloat(items.count - 1), max(0, position - delta / stride))
        positionTrack()
        let nearest = Int(position.rounded())
        if index != nearest {
            index = nearest
            updateSelection()
        }
    }

    func stop() {
        settleTask?.cancel()
        track.layer?.removeAnimation(forKey: "position.x")
        onAnnotate = nil
    }

    @objc private func filter(_ sender: NSButton) {
        guard let filter = filters.first(where: { $0.button === sender }), sender.isEnabled else { return }
        let selection = selectedID
        items = allItems.filter { filter.mode == nil || $0.mode == filter.mode }
        index = items.firstIndex { $0.id == selection } ?? 0
        for (_, button) in filters {
            button.state = button === sender ? .on : .off
        }
        reload()
    }

    @objc private func step(_ sender: NSButton) {
        move(by: sender === previous ? -1 : 1)
    }

    func move(by step: Int) {
        guard items.indices.contains(index + step) else { return }
        index += step
        updateSelection()
        settle()
    }

    private func updateSelection() {
        previous.isEnabled = index > 0
        next.isEnabled = index + 1 < items.count
        previous.alphaValue = previous.isEnabled ? 1 : 0.32
        next.alphaValue = next.isEnabled ? 1 : 0.32
        restoreButton.isEnabled = !items.isEmpty
        guard !items.isEmpty else { return }
        for (i, preview) in previews.enumerated() where preview.selected != (i == index) {
            preview.selected = i == index
        }
        if window?.firstResponder is HistoryThumbnail {
            window?.makeFirstResponder(previews[index])
        }
        title.stringValue = items[index].title
        title.toolTip = title.stringValue
        let date = dateFormatter.string(from: items[index].timestamp)
        time.stringValue = items[index].isAnnotated ? String(localized: "Annotated") + "  ·  " + date : date
        needsLayout = true
    }
}

private final class HistoryButton: NSButton {
    private var hovered = false
    private let primary: Bool
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var state: NSControl.StateValue { didSet { updateStyle() } }

    init(_ label: String, primary: Bool = false) {
        self.primary = primary
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = primary ? 7 : 13.5
        attributedTitle = NSAttributedString(string: label, attributes: [
            .font: NSFont.systemFont(ofSize: primary ? 13 : 12.5, weight: primary ? .semibold : .medium),
            .foregroundColor: NSColor.white
        ])
        if primary {
            image = NSImage(systemSymbolName: "rectangle.portrait.and.arrow.right", accessibilityDescription: nil)
            imagePosition = .imageLeading
            imageHugsTitle = true
            contentTintColor = .white
        }
        cell?.setAccessibilityLabel(label)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self))
        updateStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) {
        hovered = isEnabled
        updateStyle()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        updateStyle()
    }

    private func updateStyle() {
        let accent = CapsoPalette.nsDarkAccent
        if primary {
            layer?.backgroundColor = (hovered ? accent.highlight(withLevel: 0.12) : accent)?.cgColor
            return
        }
        let fill = state == .on ? accent.withAlphaComponent(0.45) : NSColor.white.withAlphaComponent(hovered ? 0.18 : 0.105)
        layer?.backgroundColor = fill.cgColor
        layer?.borderColor = accent.withAlphaComponent(0.75).cgColor
        layer?.borderWidth = state == .on ? 1 : 0
        alphaValue = isEnabled ? 1 : 0.4
        cell?.setAccessibilitySelected(state == .on)
    }
}

private final class HistoryThumbnail: NSButton {
    private static let longIcon = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(paletteColors: [.white]))
    private static let longLabel = NSAttributedString(string: CaptureMode.scrolling.historyLabel, attributes: [
        .font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: NSColor.white
    ])
    private let thumbnail: NSImage
    private let longCapture: Bool
    var annotate: (() -> Void)?
    var drag: ((CGFloat?) -> Void)?
    private var pointerX: CGFloat?
    private(set) var isMouseClick = false
    override var canBecomeKeyView: Bool { selected && !isHiddenOrHasHiddenAncestor }
    override var acceptsFirstResponder: Bool { selected }
    var selected = false {
        didSet {
            cell?.setAccessibilitySelected(selected)
            alphaValue = selected ? 1 : 0.9
            needsDisplay = true
        }
    }

    init(_ item: ScreenshotHistoryItem, date: String) {
        let source = item.thumbnail
        thumbnail = NSImage(cgImage: source, size: NSSize(width: source.width, height: source.height))
        longCapture = item.mode == .scrolling
        super.init(frame: .zero)
        isBordered = false
        title = ""
        alphaValue = 0.9
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeAlways], owner: self))
        var details = [item.title]
        if item.title != item.mode.historyLabel { details.append(item.mode.historyLabel) }
        if item.isAnnotated { details.append(String(localized: "Annotated")) }
        if let size = item.pixelSize { details.append("\(Int(size.width)) × \(Int(size.height)) px") }
        details.append(date)
        let label = details.joined(separator: " · ")
        let edit = String(localized: "Annotate")
        toolTip = label + " · " + String(localized: "Double-click to annotate")
        cell?.setAccessibilityLabel(label)
        cell?.setAccessibilityCustomActions([NSAccessibilityCustomAction(name: edit) { [weak self] in
            guard let annotate = self?.annotate else { return false }
            annotate()
            return true
        }])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with event: NSEvent) { alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { alphaValue = selected ? 1 : 0.9 }

    override func mouseDown(with event: NSEvent) {
        pointerX = event.locationInWindow.x
        isMouseClick = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let pointerX else { return }
        let delta = event.locationInWindow.x - pointerX
        guard !isMouseClick || abs(delta) >= 5 else { return }
        self.pointerX = event.locationInWindow.x
        isMouseClick = false
        drag?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        guard pointerX != nil else { return }
        pointerX = nil
        guard isMouseClick else {
            drag?(nil)
            return
        }
        defer { isMouseClick = false }
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        if event.clickCount == 2 {
            annotate?()
        } else {
            sendAction(action, to: target)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 3, dy: 3)
        if selected {
            CapsoPalette.nsDarkAccent.setStroke()
            let rim = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 12.5, yRadius: 12.5)
            rim.lineWidth = 3
            rim.stroke()
        }
        let clip = NSBezierPath(roundedRect: rect, xRadius: 11, yRadius: 11)
        clip.addClip()
        NSColor.black.withAlphaComponent(0.23).setFill()
        clip.fill()
        let size = thumbnail.size
        let scale = max(rect.width / size.width, rect.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        let top = longCapture || size.height > size.width ? rect.minY : rect.midY - height / 2
        thumbnail.draw(in: NSRect(x: rect.midX - width / 2, y: top, width: width, height: height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        CapsoPalette.nsDarkHUDRim.setStroke()
        clip.stroke()
        guard longCapture, rect.height >= 35 else { return }
        let textWidth = ceil(Self.longLabel.size().width)
        let showText = rect.width >= textWidth + 42
        let badgeWidth: CGFloat = showText ? textWidth + 28 : 24
        let badge = NSRect(x: rect.maxX - badgeWidth - 7, y: rect.maxY - 28, width: badgeWidth, height: 21)
        CapsoPalette.nsDarkHUDControlFill.setFill()
        NSBezierPath(roundedRect: badge, xRadius: 6, yRadius: 6).fill()
        Self.longIcon?.draw(in: NSRect(x: badge.minX + 6, y: badge.minY + 4, width: 12, height: 13))
        if showText {
            Self.longLabel.draw(at: NSPoint(x: badge.minX + 21, y: badge.minY + 4))
        }
    }
}
