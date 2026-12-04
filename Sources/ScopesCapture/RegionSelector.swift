import AppKit

/// Full-screen overlay for picking the capture region on one display.
///
/// Drag to draw a new region, drag inside it to move it, drag an edge or corner to resize,
/// ⌥- or ⇧-drag anywhere to draw a fresh region. Return applies, Esc cancels, F selects the
/// whole screen. Rectangles are exchanged in the display's points with a top-left origin
/// (ScreenCaptureKit's `sourceRect` space).
///
/// While it is up the selector holds on to keyboard focus: other displays are covered by
/// click-absorbing shields, the Dock, ⌘-Tab and Mission Control / hot corners are disabled,
/// and the overlay takes focus back if something else grabs it.
@MainActor
final class RegionSelector {
    private static var active: RegionSelector?

    private let window: OverlayWindow
    private var shields: [OverlayWindow] = []
    private let onCommit: (CGRect?) -> Void
    private var observers: [NSObjectProtocol] = []
    private var savedPresentation: NSApplication.PresentationOptions?
    private var closed = false

    static var isActive: Bool { active != nil }

    /// - Parameters:
    ///   - initial: current region (top-left origin points), or nil for the whole screen.
    ///   - onCommit: called with the chosen region, or nil for the whole screen. Not called on cancel.
    static func present(on screen: NSScreen, initial: CGRect?, onCommit: @escaping (CGRect?) -> Void) {
        active?.close()
        let selector = RegionSelector(screen: screen, initial: initial, onCommit: onCommit)
        active = selector
        selector.show()
    }

    private init(screen: NSScreen, initial: CGRect?, onCommit: @escaping (CGRect?) -> Void) {
        self.onCommit = onCommit
        window = Self.makeWindow(on: screen, canBecomeKey: true)

        let size = screen.frame.size
        // Top-left-origin display points -> bottom-left-origin view points.
        let viewRect = initial.map { CGRect(x: $0.minX, y: size.height - $0.maxY, width: $0.width, height: $0.height) }
            ?? CGRect(origin: .zero, size: size)
        let view = RegionEditorView(frame: CGRect(origin: .zero, size: size), rect: viewRect,
                                    pixelScale: screen.backingScaleFactor)
        window.contentView = view
        window.initialFirstResponder = view

        // Dim the other displays and swallow clicks there, so a stray click can't hand focus to
        // another app (which left the overlay up but deaf to Return/Esc).
        for other in NSScreen.screens where other != screen {
            let shield = Self.makeWindow(on: other, canBecomeKey: false)
            let shieldView = ShieldView(frame: CGRect(origin: .zero, size: other.frame.size),
                                        message: "Selecting the region on \(screen.localizedName)  ·  esc cancels")
            shieldView.onClick = { [weak self] in self?.reclaimFocus() }
            shield.contentView = shieldView
            shields.append(shield)
        }

        view.onFinish = { [weak self] result in
            guard let self else { return }
            switch result {
            case .cancel:
                break
            case .fullScreen:
                self.onCommit(nil)
            case .region(let r):
                let full = CGRect(origin: .zero, size: size)
                if r.insetBy(dx: -1, dy: -1).contains(full) {
                    self.onCommit(nil)
                } else {
                    self.onCommit(CGRect(x: r.minX, y: size.height - r.maxY, width: r.width, height: r.height).integral)
                }
            }
            self.close()
        }
    }

    private static func makeWindow(on screen: NSScreen, canBecomeKey: Bool) -> OverlayWindow {
        let w = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.allowsKey = canBecomeKey
        w.setFrame(screen.frame, display: false)
        w.level = .screenSaver
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isReleasedWhenClosed = false
        w.acceptsMouseMovedEvents = true
        // A clear window lets clicks on its fully transparent pixels (the inside of the region)
        // fall through to whatever app is underneath. Claim the whole window explicitly.
        w.ignoresMouseEvents = false
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return w
    }

    private func show() {
        for shield in shields { shield.orderFrontRegardless() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        lockDownPresentation()

        let center = NotificationCenter.default
        // If focus is taken anyway (a system dialog, a click that slipped through), take it back.
        observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReclaim() }
        })
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleReclaim() }
        })
    }

    private func scheduleReclaim() {
        DispatchQueue.main.async { [weak self] in self?.reclaimFocus() }
    }

    private func reclaimFocus() {
        guard !closed else { return }
        if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        if let view = window.contentView, window.firstResponder !== view { window.makeFirstResponder(view) }
    }

    /// Hides the Dock and disables ⌘-Tab, Mission Control and hot corners while selecting:
    /// dragging a handle into a screen corner otherwise fires a hot corner and loses focus.
    private func lockDownPresentation() {
        let current = NSApp.presentationOptions
        // Leave a full-screen app window's options alone: changing them there can throw.
        guard !current.contains(.fullScreen) else { return }
        var options = current
        options.remove(.autoHideDock) // mutually exclusive with .hideDock
        options.formUnion([.hideDock, .disableProcessSwitching, .disableHideApplication])
        savedPresentation = current
        NSApp.presentationOptions = options
    }

    private func close() {
        guard !closed else { return }
        closed = true
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        if let savedPresentation { NSApp.presentationOptions = savedPresentation }
        for w in shields + [window] {
            w.orderOut(nil)
            w.close()
        }
        if RegionSelector.active === self { RegionSelector.active = nil }
    }
}

/// Borderless windows can't become key by default; the editor must, to receive Return/Esc.
private final class OverlayWindow: NSWindow {
    var allowsKey = true
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
}

/// Dims a display that isn't being edited and absorbs clicks on it.
private final class ShieldView: NSView {
    var onClick: (() -> Void)?
    private let message: String

    init(frame: CGRect, message: String) {
        self.message = message
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }
    override func rightMouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.6).setFill()
        bounds.fill()
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 15, weight: .medium),
                                                    .foregroundColor: NSColor.white.withAlphaComponent(0.85)]
        let size = (message as NSString).size(withAttributes: attrs)
        (message as NSString).draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
                                   withAttributes: attrs)
    }
}

private final class RegionEditorView: NSView {
    enum Result { case region(CGRect), fullScreen, cancel }

    private struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2)
        static let bottom = Edges(rawValue: 4), top = Edges(rawValue: 8)
    }

    private enum Drag {
        case create(anchor: CGPoint, previous: CGRect)
        case move(start: CGPoint, original: CGRect)
        case resize(edges: Edges, start: CGPoint, original: CGRect)
    }

    var onFinish: ((Result) -> Void)?
    private var rect: CGRect
    private var drag: Drag?
    private let pixelScale: CGFloat
    private let handleSize: CGFloat = 9
    private let minSize: CGFloat = 16
    /// How far from the border (either side) an edge can be grabbed.
    private let edgeGrab: CGFloat = 8
    /// How far from a corner it can be grabbed (larger than edges: corners are the usual target).
    private let cornerGrab: CGFloat = 16

    init(frame: CGRect, rect: CGRect, pixelScale: CGFloat) {
        self.rect = rect
        self.pixelScale = pixelScale
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The region spans the whole display, so there's nowhere to move it: a plain drag draws instead.
    private var coversScreen: Bool { rect.insetBy(dx: -1, dy: -1).contains(bounds) }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        // Dim everything outside the region.
        let shade = NSBezierPath(rect: bounds)
        shade.append(NSBezierPath(rect: rect))
        shade.windingRule = .evenOdd
        NSColor.black.withAlphaComponent(0.5).setFill()
        shade.fill()
        // Not quite transparent inside the region either, so the window server always routes
        // clicks there to us (invisible, and our windows are excluded from capture).
        NSColor.black.withAlphaComponent(0.02).setFill()
        rect.fill()

        let border = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
        border.lineWidth = 2
        NSColor.systemYellow.setStroke()
        border.stroke()

        for handle in handles() {
            NSColor.white.setFill()
            NSBezierPath(rect: handle).fill()
            NSColor.black.withAlphaComponent(0.6).setStroke()
            NSBezierPath(rect: handle).stroke()
        }

        // Size of the capture in pixels, next to the region's top-left corner.
        let size = "\(Int((rect.width * pixelScale).rounded()))×\(Int((rect.height * pixelScale).rounded())) px"
        let labelY = rect.maxY + 6 + 20 < bounds.maxY ? rect.maxY + 6 : rect.maxY - 26
        drawLabel(size, at: CGPoint(x: max(rect.minX, bounds.minX + 4), y: labelY),
                  font: .monospacedDigitSystemFont(ofSize: 12, weight: .semibold))

        let help = "Drag to select  ·  ⌥/⇧-drag to redraw  ·  drag inside to move  ·  drag edges or corners to resize  ·  ↩ apply  ·  F whole screen  ·  esc cancel"
        let helpSize = (help as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: .medium)])
        drawLabel(help, at: CGPoint(x: bounds.midX - helpSize.width / 2 - 10, y: bounds.maxY - 80),
                  font: .systemFont(ofSize: 13, weight: .medium))
    }

    private func drawLabel(_ text: String, at origin: CGPoint, font: NSFont) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
        let size = (text as NSString).size(withAttributes: attrs)
        let box = CGRect(x: origin.x, y: origin.y, width: size.width + 20, height: size.height + 8)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        (text as NSString).draw(at: CGPoint(x: box.minX + 10, y: box.minY + 4), withAttributes: attrs)
    }

    /// Handle squares at the corners and edge midpoints, nudged inside the display so they stay
    /// fully visible when the region touches a screen edge.
    private func handles() -> [CGRect] {
        let r = rect, s = handleSize
        let points = [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                      CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY),
                      CGPoint(x: r.minX, y: r.midY), CGPoint(x: r.maxX, y: r.midY),
                      CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.midX, y: r.maxY)]
        return points.map { p in
            CGRect(x: min(max(p.x - s / 2, bounds.minX), bounds.maxX - s),
                   y: min(max(p.y - s / 2, bounds.minY), bounds.maxY - s), width: s, height: s)
        }
    }

    // MARK: Hit testing

    /// Which edges a press at `p` grabs: anywhere along the border (not just on the handles),
    /// with a larger zone around the corners. Empty when `p` isn't near the border.
    private func edges(at p: CGPoint) -> Edges {
        let r = rect
        guard r.insetBy(dx: -cornerGrab, dy: -cornerGrab).contains(p) else { return [] }
        // Keep a movable middle on small regions: the grab zones shrink inward, not outward.
        func reach(_ d: CGFloat, inside: Bool, span: CGFloat, zone: CGFloat) -> Bool {
            d <= (inside ? min(zone, span / 4) : zone)
        }
        let dl = abs(p.x - r.minX), dr = abs(p.x - r.maxX), db = abs(p.y - r.minY), dt = abs(p.y - r.maxY)
        let (hd, h, hInside): (CGFloat, Edges, Bool) = dl <= dr ? (dl, .left, p.x >= r.minX) : (dr, .right, p.x <= r.maxX)
        let (vd, v, vInside): (CGFloat, Edges, Bool) = db <= dt ? (db, .bottom, p.y >= r.minY) : (dt, .top, p.y <= r.maxY)
        let nearH = reach(hd, inside: hInside, span: r.width, zone: edgeGrab)
        let nearV = reach(vd, inside: vInside, span: r.height, zone: edgeGrab)
        let corner = reach(hd, inside: hInside, span: r.width, zone: cornerGrab)
            && reach(vd, inside: vInside, span: r.height, zone: cornerGrab)
        var e: Edges = []
        // Outside the region only the near side counts (e.g. just left of it grabs the left edge).
        if corner || (nearH && r.minY - edgeGrab <= p.y && p.y <= r.maxY + edgeGrab) { e.insert(h) }
        if corner || (nearV && r.minX - edgeGrab <= p.x && p.x <= r.maxX + edgeGrab) { e.insert(v) }
        return e
    }

    private func redrawRequested(_ flags: NSEvent.ModifierFlags) -> Bool {
        !flags.intersection([.option, .shift]).isEmpty
    }

    private func dragKind(at p: CGPoint, flags: NSEvent.ModifierFlags) -> Drag {
        if redrawRequested(flags) { return .create(anchor: p, previous: rect) }
        let e = edges(at: p)
        if !e.isEmpty { return .resize(edges: e, start: p, original: rect) }
        if rect.contains(p), !coversScreen { return .move(start: p, original: rect) }
        return .create(anchor: p, previous: rect)
    }

    // MARK: Cursor

    private func cursor(for drag: Drag) -> NSCursor {
        switch drag {
        case .create: return .crosshair
        case .move: return .openHand
        case .resize(let e, _, _):
            if e == [.left] || e == [.right] { return .resizeLeftRight }
            if e == [.top] || e == [.bottom] { return .resizeUpDown }
            if #available(macOS 15.0, *) {
                let position: NSCursor.FrameResizePosition =
                    e == [.left, .top] ? .topLeft : e == [.right, .top] ? .topRight
                    : e == [.left, .bottom] ? .bottomLeft : .bottomRight
                return .frameResize(position: position, directions: .all)
            }
            return .crosshair
        }
    }

    private func updateCursor(flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        guard drag == nil, let window else { return }
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        cursor(for: dragKind(at: p, flags: flags)).set()
    }

    override func mouseMoved(with event: NSEvent) { updateCursor(flags: event.modifierFlags) }
    override func cursorUpdate(with event: NSEvent) { updateCursor(flags: event.modifierFlags) }
    override func flagsChanged(with event: NSEvent) { updateCursor(flags: event.modifierFlags) }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        let p = convert(event.locationInWindow, from: nil)
        let kind = dragKind(at: p, flags: event.modifierFlags)
        drag = kind
        switch kind {
        case .create: rect = CGRect(origin: p, size: .zero)
        case .move: NSCursor.closedHand.set()
        case .resize: cursor(for: kind).set()
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        switch drag {
        case .create(let anchor, _):
            rect = CGRect(x: min(anchor.x, p.x), y: min(anchor.y, p.y),
                          width: abs(p.x - anchor.x), height: abs(p.y - anchor.y))
        case .move(let start, let original):
            var r = original.offsetBy(dx: p.x - start.x, dy: p.y - start.y)
            r.origin.x = min(max(r.minX, bounds.minX), bounds.maxX - r.width)
            r.origin.y = min(max(r.minY, bounds.minY), bounds.maxY - r.height)
            rect = r
        case .resize(let edges, let start, let original):
            var minX = original.minX, maxX = original.maxX, minY = original.minY, maxY = original.maxY
            let dx = p.x - start.x, dy = p.y - start.y
            if edges.contains(.left) { minX = min(original.minX + dx, maxX - minSize) }
            if edges.contains(.right) { maxX = max(original.maxX + dx, minX + minSize) }
            if edges.contains(.bottom) { minY = min(original.minY + dy, maxY - minSize) }
            if edges.contains(.top) { maxY = max(original.maxY + dy, minY + minSize) }
            rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).intersection(bounds)
        case nil:
            break
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if case .create(_, let previous) = drag, rect.width < minSize || rect.height < minSize {
            // A click (or a sliver) instead of a real drag: keep the region we had.
            rect = previous
        }
        drag = nil
        needsDisplay = true
        updateCursor(flags: event.modifierFlags)
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: onFinish?(.region(rect.integral)) // return / enter
        case 53: onFinish?(.cancel)                    // esc
        default:
            if event.charactersIgnoringModifiers?.lowercased() == "f" { onFinish?(.fullScreen) }
            else { super.keyDown(with: event) }
        }
    }
}
