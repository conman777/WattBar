import Cocoa

/// A stationary, nonactivating window, independent of the status item's width.
final class ReadingsPanel: NSPanel {
    let readings: LiveMenuPanel
    var onDismiss: (() -> Void)?
    private var anchor = NSRect.zero
    private var dismissing = false
    private var outsideClick: Any?
    override var canBecomeKey: Bool { true }

    init(readings: LiveMenuPanel) {
        self.readings = readings
        let dashboard = readings.dashboard
        let network = readings.network
        let frame = NSRect(x: 0, y: 0, width: PanelMetrics.width,
                           height: dashboard.frame.height + network.frame.height + 24)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "WattBar Readings"
        isReleasedWhenClosed = false
        level = .popUpMenu
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none

        let backdrop = NSVisualEffectView(frame: frame)
        backdrop.material = .popover
        backdrop.state = .active
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 14
        backdrop.layer?.cornerCurve = .continuous
        backdrop.layer?.masksToBounds = true
        contentView = backdrop
        network.setFrameOrigin(NSPoint(x: 0, y: 8))
        dashboard.setFrameOrigin(NSPoint(x: 0, y: network.frame.maxY + 8))
        let line = NSBox(frame: NSRect(x: PanelMetrics.inset, y: network.frame.maxY + 4,
                                       width: PanelMetrics.contentWidth, height: 1))
        line.boxType = .separator
        for view in [dashboard, line, network] { backdrop.addSubview(view) }
    }

    static func origin(size: NSSize, anchor: NSRect, screen: NSRect) -> NSPoint {
        let x = min(max(anchor.midX - size.width / 2, screen.minX + 6), screen.maxX - size.width - 6)
        return NSPoint(x: x.rounded(), y: (anchor.minY - size.height - 6).rounded())
    }

    func present(below button: NSStatusBarButton) {
        guard let window = button.window, let screen = window.screen ?? NSScreen.main else { return }
        anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        setFrameOrigin(Self.origin(size: frame.size, anchor: anchor, screen: screen.frame))
        let fade = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        alphaValue = fade ? 0 : 1
        makeKeyAndOrderFront(nil)
        // Some clicks (e.g. another menu extra) don't change the key window.
        // Listen only while shown, and let the dial handle its own second click.
        outsideClick = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            guard let self, !self.anchor.contains(NSEvent.mouseLocation) else { return }
            self.dismiss()
        }
        if fade {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        }
    }

    override func cancelOperation(_ sender: Any?) { dismiss() }

    deinit {
        if let outsideClick { NSEvent.removeMonitor(outsideClick) }
    }

    override func resignKey() {
        super.resignKey()
        // Clicking the original button is handled by its action on mouse-up.
        if !anchor.contains(NSEvent.mouseLocation) { dismiss() }
    }

    func dismiss(animated: Bool = true) {
        guard !dismissing else { return }
        dismissing = true
        if let outsideClick {
            NSEvent.removeMonitor(outsideClick)
            self.outsideClick = nil
        }
        onDismiss?()
        ignoresMouseEvents = true
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            orderOut(nil)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        } completionHandler: {
            self.orderOut(nil)
        }
    }
}
