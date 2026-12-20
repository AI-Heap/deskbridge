import AppKit

// Pure procedural edge colour: never samples, captures or blurs the user's screen.
// A narrow, click-through surface leaves the actual desktop fully usable.
@MainActor final class SessionEdgeView: NSView {
    var phase: Double = 0
    static let band: CGFloat = 60
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func draw(_ dirtyRect: NSRect) {
        let width = bounds.width, height = bounds.height
        guard width > 0, height > 0 else { return }
        let band = min(Self.band, min(width, height) / 4)
        // Gentle continuous fade under the pixelated fringe.
        let clear = NSColor.clear
        let tint = NSColor(calibratedRed: 0.40, green: 0.60, blue: 1, alpha: 0.16)
        let gradient = NSGradient(starting: tint, ending: clear)!
        gradient.draw(in: NSRect(x: 0, y: 0, width: width, height: band), angle: 90)
        gradient.draw(in: NSRect(x: 0, y: height-band, width: width, height: band), angle: -90)
        gradient.draw(in: NSRect(x: 0, y: 0, width: band, height: height), angle: 0)
        gradient.draw(in: NSRect(x: width-band, y: 0, width: band, height: height), angle: 180)
        let cell: CGFloat = 10
        func pixel(_ x: CGFloat, _ y: CGFloat) {
            let distance = min(x+cell/2, width-x-cell/2, y+cell/2, height-y-cell/2)
            let fade = max(0, 1-max(0, distance)/band)
            guard fade > 0 else { return }
            let seed = sin(Double(x*0.127+y*0.319)) * 43758.5453
            let noise = seed-floor(seed)
            let wave = 0.5+0.5*sin(Double(x)*0.014+Double(y)*0.018+phase)
            let alpha = fade*fade*(0.035+0.15*noise+0.06*wave)
            NSColor(calibratedRed: 0.40+0.27*noise, green: 0.63+0.20*wave, blue: 1, alpha: alpha).setFill()
            NSRect(x: x, y: y, width: cell-1, height: cell-1).fill()
        }
        for x in stride(from: CGFloat(0), to: width, by: cell) {
            for y in stride(from: CGFloat(0), to: band, by: cell) {
                pixel(x, y); pixel(x, height-y-cell)
            }
        }
        for y in stride(from: band, to: height-band, by: cell) {
            for x in stride(from: CGFloat(0), to: band, by: cell) {
                pixel(x, y); pixel(width-x-cell, y)
            }
        }
    }
}

@MainActor final class SessionStopButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 11, yRadius: 11)
        NSColor(calibratedWhite: 1, alpha: isHighlighted ? 0.24 : 0.12).setFill(); path.fill()
        NSColor.white.withAlphaComponent(0.16).setStroke(); path.lineWidth=0.5; path.stroke()
        let square = NSBezierPath(roundedRect: NSRect(x: 13, y: bounds.midY-3.5, width: 7, height: 7), xRadius: 1.5, yRadius: 1.5)
        NSColor.white.setFill(); square.fill()
        ("Остановить" as NSString).draw(at: NSPoint(x: 28, y: bounds.midY-8), withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white])
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    // Cancel on down, without waiting for mouse-up, network or model response.
    override func mouseDown(with event: NSEvent) { performClick(nil) }
}

@MainActor final class SessionControlBar: NSView {
    let stopButton = SessionStopButton(frame: .zero)
    var onStop: (() -> Void)?
    var activity = "жду" { didSet { needsDisplay=true } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        stopButton.title="Остановить"; stopButton.isBordered=false
        stopButton.target=self; stopButton.action=#selector(stopPressed)
        stopButton.setAccessibilityLabel("Остановить управление компьютером")
        stopButton.setAccessibilityHelp("Немедленно завершить управление интерфейсом этой кнопкой.")
        addSubview(stopButton)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func stopPressed() { onStop?() }
    // Outside the button, the rail swallows pointer input but never stops.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
    override func layout() {
        super.layout()
        stopButton.frame=NSRect(x: bounds.width-138, y: 17, width: 120, height: 38)
    }
    override func draw(_ dirtyRect: NSRect) {
        let body=NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 22, yRadius: 22)
        NSGradient(starting: NSColor(calibratedRed: 0.105, green: 0.12, blue: 0.16, alpha: 0.98), ending: NSColor(calibratedRed: 0.055, green: 0.065, blue: 0.09, alpha: 0.98))?.draw(in: body, angle: -90)
        NSColor.white.withAlphaComponent(0.16).setStroke(); body.lineWidth=0.75; body.stroke()
        ("@@short@@ управляет компьютером" as NSString).draw(at: NSPoint(x: 24, y: 38), withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: NSColor.white])
        let status: String
        switch activity {
        case "думаю": status="Обдумываю следующий шаг"
        case "жду": status="Жду ответа приложения"
        case "смотрю", "читаю интерфейс": status="Изучаю интерфейс"
        case "печатаю": status="Ввожу текст"
        default: status="Выполняю действие"
        }
        (status as NSString).draw(at: NSPoint(x: 24, y: 20), withAttributes: [.font: NSFont.systemFont(ofSize: 10.5), .foregroundColor: NSColor.white.withAlphaComponent(0.58)])
    }
}

// An opaque rail covers the *whole* Dock region, not only the narrow status pill.
// It consumes pointer events without stopping or launching a hidden Dock icon.
@MainActor final class SessionDockCoverView: NSView {
    override var isOpaque: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let solidHeight=max(0, bounds.height-24)
        let top=NSColor(calibratedRed: 0.075, green: 0.09, blue: 0.125, alpha: 1)
        NSGradient(starting: NSColor(calibratedRed: 0.045, green: 0.055, blue: 0.08, alpha: 1), ending: top)?.draw(in: NSRect(x: 0, y: 0, width: bounds.width, height: solidHeight), angle: 90)
        // Only the region *above* the reserved Dock fades into the desktop.
        // The Dock itself stays behind a fully opaque surface, including its wings.
        NSGradient(starting: top, ending: top.withAlphaComponent(0))?.draw(in: NSRect(x: 0, y: solidHeight, width: bounds.width, height: 24), angle: 90)
    }
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func otherMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}
}

// Neither surface activates @@stem@@ nor changes the app receiving addressed input.
@MainActor final class SessionChromePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class ControlSessionChrome {
    private(set) var edgePanels: [NSPanel] = []
    private(set) var barPanels: [NSPanel] = []
    private(set) var dockPanels: [NSPanel] = []
    private var timer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var onStop: (() -> Void)?
    private var started: TimeInterval = 0
    private var activity = "жду"
    var isVisible: Bool { !barPanels.isEmpty }
    static func barFrame(in frame: NSRect) -> NSRect {
        let width=min(530, frame.width-24)
        return NSRect(x: frame.midX-width/2, y: frame.minY+18, width: width, height: 72)
    }
    static func dockCoverFrame(in frame: NSRect, visibleFrame: NSRect) -> NSRect {
        let reserved=max(0, visibleFrame.minY-frame.minY)
        let height=min(frame.height*0.30, max(104, reserved+16))
        return NSRect(x: frame.minX, y: frame.minY, width: frame.width, height: height+24)
    }
    private func panel(_ frame: NSRect, interactive: Bool) -> NSPanel {
        let result=SessionChromePanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        result.isOpaque=false; result.backgroundColor = .clear
        result.hasShadow=interactive; result.ignoresMouseEvents = !interactive
        result.hidesOnDeactivate=false
        result.collectionBehavior=[.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        result.isReleasedWhenClosed=false; result.sharingType = .none
        result.isFloatingPanel=true; result.becomesKeyOnlyIfNeeded=true
        result.isMovable=false
        // AppKit resets level to .floating (3) when isFloatingPanel changes.
        // Apply the final level LAST, or the real Dock (20) covers the stop UI.
        result.level = .screenSaver
        return result
    }
    func show(onStop: @escaping () -> Void) {
        guard !isVisible else { return }
        self.onStop=onStop; started=Date.timeIntervalSinceReferenceDate
        rebuild()
        screenObserver=NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.rebuild() }
        }
        // Only fringe pixels are drawn, not a captured/filtered desktop image.
        timer=Timer(timeInterval: 1.0/15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let reduced=NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                for panel in self.edgePanels {
                    if let view=panel.contentView as? SessionEdgeView {
                        view.phase=reduced ? 0 : (Date.timeIntervalSinceReferenceDate-self.started)*0.8
                        if !reduced { view.needsDisplay=true }
                    }
                }
            }
        }
        RunLoop.main.add(timer!, forMode: .common)
    }
    private func rebuild() {
        guard onStop != nil else { return }
        closePanels()
        for screen in NSScreen.screens {
            let edge=panel(screen.frame, interactive: false)
            edge.contentView=SessionEdgeView(frame: NSRect(origin: .zero, size: screen.frame.size))
            edgePanels.append(edge); edge.orderFrontRegardless()
            let dock=panel(Self.dockCoverFrame(in: screen.frame, visibleFrame: screen.visibleFrame), interactive: true)
            dock.hasShadow=false
            let cover=SessionDockCoverView(frame: NSRect(origin: .zero, size: dock.frame.size))
            dock.contentView=cover; dockPanels.append(dock); dock.orderFrontRegardless()
            let bar=panel(Self.barFrame(in: screen.frame), interactive: true)
            let view=SessionControlBar(frame: NSRect(origin: .zero, size: bar.frame.size))
            view.activity=activity; view.onStop = { [weak self] in self?.onStop?() }
            bar.contentView=view; barPanels.append(bar); bar.orderFrontRegardless()
            // Fade in the decoration only. The stop control is available immediately.
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                edge.alphaValue=0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration=0.35; edge.animator().alphaValue=1
                }
            }
        }
    }
    func update(activity: String) {
        guard self.activity != activity else { return }
        self.activity=activity
        for panel in barPanels { (panel.contentView as? SessionControlBar)?.activity=activity }
    }
    private func closePanels() {
        (edgePanels+dockPanels+barPanels).forEach { $0.close() }
        edgePanels.removeAll(); dockPanels.removeAll(); barPanels.removeAll()
    }
    func hide() {
        timer?.invalidate(); timer=nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver=nil; onStop=nil; activity="жду"
        // Cancellation removes all UI immediately, never after an exit animation.
        closePanels()
    }
}
