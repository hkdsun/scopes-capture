import MetalKit
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var showOptions = false

    var body: some View {
        let docked = model.dockMode
        Group {
            if docked {
                // Picture (and scopes), extending under the (transparent) title bar.
                dockedLayout.ignoresSafeArea()
            } else {
                HSplitView {
                    imageColumn
                        .frame(minWidth: 420, maxWidth: .infinity)
                    if model.showScopes {
                        ScopeStack()
                            .frame(minWidth: 260, idealWidth: 380, maxWidth: 900)
                    }
                }
            }
        }
        .frame(minWidth: docked ? 120 : 640, minHeight: docked ? 68 : 400)
        .background(Color.black)
        .ignoresSafeArea(edges: docked ? .top : [])
        .overlay(alignment: .top) { toast }
        .onChange(of: model.showShortcuts) { _, show in
            ShortcutsPanel.shared.setVisible(show) { model.showShortcuts = false }
        }
        .toolbar { toolbar }
        .toolbar(docked ? .hidden : .visible, for: .windowToolbar)
        .background(WindowChrome(docked: docked, aspect: model.sourceSize,
                                 scopeColumn: docked ? model.dockScopeColumn : 0,
                                 scopesFit: model.dockScopesFit, scopesMinHeight: model.dockScopesMinHeight,
                                 onScopesFit: { model.dockScopesFit = $0 }))
        .task {
            // Test hooks: `--image <path>` opens a still without touching screen capture
            // (so no permission prompt); `--dock` starts in dock mode; `--dock-cycle` docks and
            // undocks again after 1.5 s (title bar layout check); `--no-scopes` starts with the
            // scope column hidden; `--shortcuts` opens the shortcut guide.
            if CommandLine.arguments.contains("--dock") { model.dockMode = true }
            if CommandLine.arguments.contains("--no-scopes") { model.showScopes = false }
            if CommandLine.arguments.contains("--shortcuts") { model.showShortcuts = true }
            if CommandLine.arguments.contains("--dock-cycle") {
                Task {
                    model.dockMode = true
                    try? await Task.sleep(for: .seconds(1.5))
                    model.dockMode = false
                }
            }
            if let i = CommandLine.arguments.firstIndex(of: "--image"), i + 1 < CommandLine.arguments.count {
                model.loadImage(url: URL(fileURLWithPath: CommandLine.arguments[i + 1]))
                return
            }
            await model.capture.captureMainDisplay()
            await model.capture.keepSourcesFresh()
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { Task { @MainActor in model.loadImage(url: url) } }
            }
            return true
        }
    }

    private var scopeView: some View {
        ZStack {
            MetalScopeView(delegate: model.imageScope, frames: model.frames,
                           zoomTarget: model.imageScope,
                           onRightClick: { model.dockMode.toggle() },
                           onMiddleClick: { backwards in model.cycleView(by: backwards ? -1 : 1) }) {
                model.imageScope.view = $0
            }
            if model.sourceSize == nil { placeholder.allowsHitTesting(false) }
        }
    }

    /// Dock mode: the picture at its own aspect ratio, with the scope column beside it sized
    /// from the window height (WindowChrome locks the window to the sum of the two).
    private var dockedLayout: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                scopeView
                if model.dockShowsScopes {
                    Rectangle().fill(Color(white: 0.16)).frame(width: 1)
                    ScopeStack(compact: true)
                        .frame(width: min(geo.size.width * 0.75, (geo.size.height * model.dockScopeColumn).rounded()))
                }
            }
        }
    }

    private var imageColumn: some View {
        VStack(spacing: 0) {
            scopeView
            chrome
        }
    }

    /// Brief name of the mode/preset just picked from the keyboard (useful in dock mode).
    @ViewBuilder
    private var toast: some View {
        if let text = model.toast {
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.black.opacity(0.65), in: Capsule())
                .foregroundStyle(.white)
                .padding(.top, model.dockMode ? 10 : 8)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }

    /// Legend + status bar under the image (hidden in dock mode).
    @ViewBuilder
    private var chrome: some View {
        Group {
            Divider()
            Group {
                switch model.settings.imageMode {
                case .falseColor:
                    if model.settings.preset.channel == .rgbClipping {
                        ChannelClippingLegend()
                    } else {
                        FalseColorLegend(preset: model.settings.preset)
                    }
                case .skintone: SkintoneLegend(settings: model.settings)
                case .tint, .neutrals: WhiteBalanceLegend(settings: model.settings, stats: model.wbStats)
                }
            }
            .frame(height: 34)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            statusBar
        }
    }

    private var placeholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "rectangle.dashed.badge.record").font(.system(size: 36))
            Text("Choose a display or window from **Source**, or drop an image here.")
            Text("Press ? for keyboard shortcuts · right-click the picture for dock mode").font(.caption)
        }
        .foregroundStyle(.secondary)
    }

    private var statusBar: some View {
        HStack {
            Text(model.sourceDescription)
            if let size = model.sourceSize {
                Text("\(Int(size.width))×\(Int(size.height))").foregroundStyle(.secondary)
            }
            Spacer()
            if let err = model.capture.lastError ?? model.capture.sourcesError ?? model.message {
                Text(err).foregroundStyle(.red).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        @Bindable var model = model
        ToolbarItem(placement: .navigation) { sourceMenu }
        ToolbarItem {
            Picker("Scope", selection: $model.settings.imageMode) {
                ForEach(ImageScopeMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("Scope mode (keys 1–4, ←/→ to cycle)")
        }
        ToolbarItem {
            switch model.settings.imageMode {
            case .falseColor:
                presetMenu
            case .skintone:
                Picker("Skintone mode", selection: $model.settings.skintoneMode) {
                    ForEach(SkintoneMode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            case .tint, .neutrals:
                EmptyView()
            }
        }
        ToolbarItem {
            HStack(spacing: 6) {
                Image(systemName: "circle.lefthalf.filled").foregroundStyle(.secondary)
                Slider(value: $model.settings.opacity, in: 0...1).frame(width: 80)
            }
            .help("Overlay opacity")
        }
        ToolbarItem {
            Button { showOptions.toggle() } label: { Label("Options", systemImage: "slider.horizontal.3") }
                .popover(isPresented: $showOptions, arrowEdge: .bottom) { OptionsPanel() }
        }
        ToolbarItem {
            Toggle(isOn: $model.showScopes) { Label("Scopes", systemImage: "waveform.path.ecg.rectangle") }
                .help("Show / hide scopes (S or ↩)")
        }
    }

    private var sourceMenu: some View {
        Menu {
            Section("Displays") {
                ForEach(model.capture.displays, id: \.displayID) { display in
                    Button(ScreenCaptureController.name(for: display)) {
                        model.startCapture { await $0.capture(display: display) }
                    }
                }
            }
            Section("Windows") {
                ForEach(model.capture.windows, id: \.windowID) { window in
                    Button(ScreenCaptureController.title(for: window)) {
                        model.startCapture { await $0.capture(window: window) }
                    }
                }
            }
            Divider()
            Button("Select Capture Region…  (R)") { model.editRegion() }
            Divider()
            Button("Open Image…") { model.openImage() }
            Button("Stop Capture") { Task { await model.capture.stop() } }
                .disabled(model.capture.activeSourceName == nil)
        } label: {
            Label("Source", systemImage: "rectangle.on.rectangle")
        }
    }

    private var presetMenu: some View {
        Menu {
            Section("Exposure") { presetItems(FalseColorPreset.exposure) }
            Section("Retouching") { presetItems(FalseColorPreset.retouching) }
            if !model.userPresets.isEmpty {
                Section("Custom") { presetItems(model.userPresets) }
            }
            Divider()
            Button("Load Preset…") { model.loadPreset() }
            Button("Save Preset…") { model.savePreset() }
        } label: {
            Text(model.settings.preset.name)
        }
        .fixedSize()
        .help("False color preset (↑/↓ to cycle)")
    }

    private func presetItems(_ presets: [FalseColorPreset]) -> some View {
        ForEach(presets) { preset in
            Toggle(preset.name, isOn: Binding(
                get: { model.settings.preset == preset },
                set: { if $0 { model.settings.preset = preset } }))
        }
    }
}

struct OptionsPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Signal") {
                Toggle("Legal range (16–235)", isOn: $model.settings.legalRange)
            }
            Section("False Color") {
                Toggle("Original color between bands", isOn: $model.settings.colorInGaps)
            }
            Section("Skintone") {
                LabeledContent("Hue tolerance") {
                    HStack {
                        Slider(value: $model.settings.skinTolerance, in: 3...40)
                        Text("±\(Int(model.settings.skinTolerance))°").monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
                LabeledContent("Min saturation") {
                    HStack {
                        Slider(value: $model.settings.skinMinSaturation, in: 0...0.5)
                        Text("\(Int(model.settings.skinMinSaturation * 100))%").monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
                Toggle("Dim non-skin areas", isOn: $model.settings.dimNonSkin)
            }
            Section("Tint & Neutrals (L*a*b*)") {
                LabeledContent("Full color at") {
                    HStack {
                        Slider(value: $model.settings.wbRange, in: 2...30)
                        Text("±\(Int(model.settings.wbRange))").monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
                LabeledContent("Neutral if C* <") {
                    HStack {
                        Slider(value: $model.settings.neutralChroma, in: 3...30)
                        Text("\(Int(model.settings.neutralChroma))").monospacedDigit().frame(width: 36, alignment: .trailing)
                    }
                }
                Toggle("Tint: only near-neutral pixels", isOn: $model.settings.tintNeutralsOnly)
            }
        }
        .formStyle(.grouped)
        .frame(width: 340)
    }
}

/// MTKView that redraws only when a new frame or setting arrives.
struct MetalScopeView: NSViewRepresentable {
    let delegate: MTKViewDelegate
    let frames: FrameSource
    var zoomTarget: ImageScopeRenderer? = nil
    var onRightClick: (() -> Void)? = nil
    /// Middle click; the argument is true when ⇧ is held (step backwards).
    var onMiddleClick: ((Bool) -> Void)? = nil
    var onMouseDown: (() -> Void)? = nil
    let onCreate: (MTKView) -> Void

    func makeNSView(context: Context) -> ScopeMTKView {
        let view = ScopeMTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        view.colorPixelFormat = scopePixelFormat
        view.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        view.clearColor = MTLClearColor(red: 0.05, green: 0.05, blue: 0.05, alpha: 1)
        view.framebufferOnly = true
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.delegate = delegate
        view.needsDisplay = true
        frames.attach(view)
        onCreate(view)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ScopeMTKView, context: Context) {
        view.onRightClick = onRightClick
        view.onMiddleClick = onMiddleClick
        view.zoomTarget = zoomTarget
        view.onMouseDown = onMouseDown
    }
}

/// MTKView that reports right-clicks (or control-clicks) and acts as a window drag handle:
/// left-click and drag on the picture moves the window, in dock mode and full mode alike.
final class ScopeMTKView: MTKView {
    var onRightClick: (() -> Void)?
    var onMiddleClick: ((Bool) -> Void)?
    var onMouseDown: (() -> Void)?
    /// When set, scroll/pinch zooms and pans this renderer's picture.
    weak var zoomTarget: ImageScopeRenderer?

    /// Event location in normalized device coordinates (−1…1, y up).
    private func ndc(_ event: NSEvent) -> SIMD2<Float> {
        let p = convert(event.locationInWindow, from: nil)
        guard bounds.width > 0, bounds.height > 0 else { return .zero }
        return [Float(p.x / bounds.width * 2 - 1), Float(p.y / bounds.height * 2 - 1)]
    }

    /// Mouse wheel zooms (toward the cursor). Trackpad / Magic Mouse two-finger scroll pans
    /// when zoomed in; hold ⌘ to zoom with it instead.
    override func scrollWheel(with event: NSEvent) {
        guard let target = zoomTarget else { return super.scrollWheel(with: event) }
        if event.hasPreciseScrollingDeltas && !event.modifierFlags.contains(.command) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            target.pan(by: [Float(event.scrollingDeltaX / bounds.width * 2),
                            Float(-event.scrollingDeltaY / bounds.height * 2)])
            return
        }
        // Device-native direction: rolling the wheel away from you zooms in, whatever the
        // natural-scrolling setting.
        var dy = Float(event.scrollingDeltaY)
        if event.isDirectionInvertedFromDevice { dy = -dy }
        if event.hasPreciseScrollingDeltas { dy /= 40 }
        guard dy != 0 else { return }
        target.zoom(by: pow(1.15, dy), anchor: ndc(event))
    }

    /// Trackpad pinch.
    override func magnify(with event: NSEvent) {
        guard let target = zoomTarget else { return super.magnify(with: event) }
        target.zoom(by: Float(1 + event.magnification), anchor: ndc(event))
    }

    /// Trackpad two-finger double-tap: toggle between fit and 2×.
    override func smartMagnify(with event: NSEvent) {
        guard let target = zoomTarget else { return super.smartMagnify(with: event) }
        if target.zoom > 1 { target.resetZoom() } else { target.zoom(by: 2, anchor: ndc(event)) }
    }

    override var mouseDownCanMoveWindow: Bool { true }

    // Let the first click on an inactive window start the drag straight away.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func rightMouseDown(with event: NSEvent) {
        guard let onRightClick else { return super.rightMouseDown(with: event) }
        onRightClick()
    }

    override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == 2, let onMiddleClick else { return super.otherMouseDown(with: event) }
        onMouseDown?()
        onMiddleClick(event.modifierFlags.contains(.shift))
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control), let onRightClick { return onRightClick() }
        onMouseDown?()
        if event.clickCount == 2, let zoomTarget { return zoomTarget.resetZoom() }
        window?.performDrag(with: event)
    }
}

/// Strips the window down to just the picture in dock mode (no title bar, traffic lights or
/// toolbar; floats above other windows; aspect-locked) and restores it afterwards.
/// (Window dragging is done by ScopeMTKView. Don't toggle `isMovableByWindowBackground` here:
/// SwiftUI's hosting view observes it and can crash if it changes during a graph update.)
struct WindowChrome: NSViewRepresentable {
    let docked: Bool
    /// Source size; in dock mode the picture keeps this aspect ratio (no letterboxing).
    let aspect: CGSize?
    /// Width of the dock-mode scope column as a fraction of the window height (0 when hidden).
    let scopeColumn: CGFloat
    /// Whether the dock window is currently tall enough for the scope column, the height it
    /// needs, and where to report a change (checked when a resize ends).
    let scopesFit: Bool
    let scopesMinHeight: CGFloat
    let onScopesFit: (Bool) -> Void

    func makeNSView(context: Context) -> ChromeView { ChromeView() }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.aspect = aspect
        view.docked = docked // before scopeColumn: undocking mustn't reshape the window first
        view.scopeColumn = scopeColumn
        view.scopesFit = scopesFit
        view.scopesMinHeight = scopesMinHeight
        view.onScopesFit = onScopesFit
    }

    final class ChromeView: NSView {
        private struct Saved {
            let styleMask: NSWindow.StyleMask
            let titlebarTransparent: Bool
            let separator: NSTitlebarSeparatorStyle
            let level: NSWindow.Level
            let collectionBehavior: NSWindow.CollectionBehavior
        }

        private var saved: Saved?
        /// Full-window size from before docking, restored on undock.
        private var undockedSize: NSSize?

        var docked = false {
            didSet {
                guard docked != oldValue else { return }
                // Show the traffic lights again before SwiftUI brings the toolbar back: a toolbar
                // laid out while they're hidden puts its first item on top of them.
                if !docked { setWindowButtonsHidden(false) }
                scheduleApply()
            }
        }

        var aspect: CGSize? {
            didSet {
                guard aspect != oldValue, docked else { return }
                // New source while docked: reshape, keeping roughly the same window area.
                DispatchQueue.main.async { [weak self] in self?.fitToAspect(.keepArea) }
            }
        }

        var scopeColumn: CGFloat = 0 {
            didSet {
                guard scopeColumn != oldValue, docked else { return }
                // Scopes shown/hidden (or panes added) while docked: grow or shrink sideways,
                // leaving the picture as it is.
                DispatchQueue.main.async { [weak self] in self?.fitToAspect(.keepHeight) }
            }
        }

        var scopesFit = true
        var scopesMinHeight: CGFloat = 0 {
            didSet { if scopesMinHeight != oldValue { DispatchQueue.main.async { [weak self] in self?.checkScopesFit() } } }
        }
        var onScopesFit: ((Bool) -> Void)?
        private var resizeObserver: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
            resizeObserver = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didEndLiveResizeNotification, object: window,
                                                       queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.checkScopesFit() }
                }
            }
            scheduleApply()
        }

        /// Hides the dock-mode scope column once the window is too short for it, and brings it
        /// back once it's tall enough. Only height decides (with a little hysteresis), and showing
        /// or hiding the column keeps the height, so the two can't chase each other. Runs when a
        /// live resize ends, not during it, so the window doesn't change shape under the pointer.
        private func checkScopesFit() {
            guard let window, docked, !window.inLiveResize else { return }
            let height = window.contentRect(forFrameRect: window.frame).height
            let fits = scopesFit ? height >= scopesMinHeight - 16 : height >= scopesMinHeight
            if fits != scopesFit {
                scopesFit = fits
                onScopesFit?(fits)
            }
        }

        /// Runs after SwiftUI's own window updates (e.g. hiding the toolbar), which would
        /// otherwise reset the title bar settings.
        private func scheduleApply() {
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        private func apply() {
            guard let window else { return }
            if saved == nil {
                saved = Saved(styleMask: window.styleMask,
                              titlebarTransparent: window.titlebarAppearsTransparent,
                              separator: window.titlebarSeparatorStyle,
                              level: window.level,
                              collectionBehavior: window.collectionBehavior)
            }
            guard let saved else { return }
            if docked {
                window.styleMask.insert(.fullSizeContentView)
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
                // Stay above other apps' windows, on every Space, including over full-screen apps.
                window.level = .floating
                window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
                if undockedSize == nil { undockedSize = window.frame.size }
                fitToAspect(.inside)
            } else {
                window.styleMask = saved.styleMask
                window.titlebarAppearsTransparent = saved.titlebarTransparent
                window.titlebarSeparatorStyle = saved.separator
                window.level = saved.level
                window.collectionBehavior = saved.collectionBehavior
                window.contentResizeIncrements = NSSize(width: 1, height: 1) // clears the aspect lock
                if let size = undockedSize {
                    undockedSize = nil
                    setFrameSize(size, of: window)
                }
            }
            setWindowButtonsHidden(docked)
        }

        private func setWindowButtonsHidden(_ hidden: Bool) {
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window?.standardWindowButton(button)?.isHidden = hidden
            }
        }

        private enum Fit {
            /// Fit inside the current window (entering dock mode trims the bars).
            case inside
            /// About the same window area (new source while docked).
            case keepArea
            /// Same height (scope column shown or hidden while docked).
            case keepHeight
        }

        /// Locks the window to the picture's aspect ratio plus the scope column, and reshapes
        /// it to match.
        private func fitToAspect(_ fit: Fit) {
            guard let window, docked, let a = aspect, a.width > 0, a.height > 0 else { return }
            // Content width per point of height.
            let ratio = a.width / a.height + scopeColumn
            window.contentAspectRatio = NSSize(width: ratio, height: 1)
            let content = window.contentRect(forFrameRect: window.frame).size
            var size: NSSize
            switch fit {
            case .inside:
                let h = min(content.width / ratio, content.height)
                size = NSSize(width: h * ratio, height: h)
            case .keepArea:
                let h = (content.width * content.height / ratio).squareRoot()
                size = NSSize(width: h * ratio, height: h)
            case .keepHeight:
                size = NSSize(width: content.height * ratio, height: content.height)
            }
            if let visible = window.screen?.visibleFrame.size {
                let k = min(1, visible.width / size.width, visible.height / size.height)
                size = NSSize(width: size.width * k, height: size.height * k)
            }
            setFrameSize(window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size, of: window)
        }

        /// Resizes keeping the top-left corner fixed, nudged back onto the screen if needed.
        private func setFrameSize(_ size: NSSize, of window: NSWindow) {
            var frame = window.frame
            frame.origin.y = frame.maxY - size.height
            frame.size = size
            if let visible = window.screen?.visibleFrame {
                frame.origin.x = min(max(frame.origin.x, visible.minX), max(visible.minX, visible.maxX - frame.width))
                frame.origin.y = min(max(frame.origin.y, visible.minY), max(visible.minY, visible.maxY - frame.height))
            }
            window.setFrame(frame, display: true, animate: false)
            // SwiftUI re-applies its own title bar styling after a resize; re-assert ours.
            DispatchQueue.main.async { [weak self] in
                self?.assertDockedTitlebar()
                self?.checkScopesFit()
            }
        }

        private func assertDockedTitlebar() {
            guard let window, docked else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
        }
    }
}

// MARK: - Keyboard shortcuts guide

struct ShortcutsGuide: View {
    static let rows: [(keys: String, action: String)] = [
        ("1 – 4", "False Color · Skintone · Tint · Neutrals"),
        ("←  →", "Previous / next view"),
        ("↑  ↓", "Previous / next false color preset"),
        ("↩  ·  S", "Show / hide scopes"),
        ("⇧1 – ⇧5", "Focused scope: Waveform · Vectorscope · Sat/Lum · Histogram · Twin Peaks"),
        ("⇧↑  ⇧↓", "Focused scope: previous / next mode"),
        ("R", "Capture region (↩ apply · F whole screen · esc cancel)"),
        ("0", "Fit picture"),
        ("?", "This guide"),
        ("Q", "Quit"),
        ("Right-click", "Dock mode on / off"),
        ("Middle-click", "Next view, or next scope mode (⇧ back)"),
        ("Double-click", "Fit picture"),
        ("Scroll · pinch", "Zoom"),
        ("Two-finger scroll", "Pan"),
        ("Drag", "Move window"),
    ]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 7) {
            ForEach(Self.rows, id: \.keys) { row in
                GridRow {
                    Text(row.keys)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                        .gridColumnAlignment(.trailing)
                    Text(row.action)
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(16)
        .fixedSize()
    }
}

/// The shortcut guide in its own floating panel, so it never has to fit inside a small
/// (docked) window. The panel doesn't take keyboard focus: keys, including ? and esc to close
/// it, keep going to the scope window.
@MainActor
final class ShortcutsPanel: NSObject, NSWindowDelegate {
    static let shared = ShortcutsPanel()

    private var panel: NSPanel?
    private var onClose: (() -> Void)?

    func setVisible(_ visible: Bool, onClose: @escaping () -> Void) {
        self.onClose = onClose
        guard visible else {
            panel?.orderOut(nil)
            return
        }
        let panel = self.panel ?? makePanel()
        self.panel = panel
        if !panel.isVisible { place(panel) }
        panel.orderFront(nil)
    }

    private func makePanel() -> NSPanel {
        // Sized to the whole guide, scrolling only if the screen is shorter than that.
        let fitting = NSHostingView(rootView: ShortcutsGuide()).fittingSize
        let maxHeight = ((NSApp.mainWindow?.screen ?? NSScreen.main)?.visibleFrame.height ?? 900) - 60
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: fitting.width, height: min(fitting.height, maxHeight)),
                            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        panel.contentView = NSHostingView(rootView: ScrollView { ShortcutsGuide() })
        panel.title = "Keyboard Shortcuts"
        panel.becomesKeyOnlyIfNeeded = true
        panel.isFloatingPanel = true
        panel.level = .floating // above the dock-mode window, which floats too
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        return panel
    }

    /// Beside the main window (right side if there's room, else left), else centered.
    private func place(_ panel: NSPanel) {
        panel.layoutIfNeeded()
        let size = panel.frame.size
        guard let main = NSApp.mainWindow, let visible = (main.screen ?? NSScreen.main)?.visibleFrame else {
            panel.center()
            return
        }
        let gap: CGFloat = 12
        var x = main.frame.maxX + gap
        if x + size.width > visible.maxX { x = main.frame.minX - gap - size.width }
        if x < visible.minX { x = visible.midX - size.width / 2 }
        let y = min(max(main.frame.maxY - size.height, visible.minY), visible.maxY - size.height)
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    func windowWillClose(_ notification: Notification) { onClose?() }
}

// MARK: - Twin Peaks


// MARK: - Legends

/// Horizontal 0–100% key showing which ranges map to which color.
struct FalseColorLegend: View {
    let preset: FalseColorPreset

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let barHeight = geo.size.height * 0.55
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [.black, .white], startPoint: .leading, endPoint: .trailing)
                    .frame(height: barHeight)
                ForEach(Array(preset.bands.enumerated()), id: \.offset) { _, band in
                    let x0 = CGFloat(band.lower) / 100 * w
                    let x1 = CGFloat(min(band.upper, 100)) / 100 * w
                    bandFill(band)
                        .frame(width: max(1, x1 - x0), height: barHeight)
                        .offset(x: x0)
                        .help("\(band.label): \(format(band.lower))–\(format(min(band.upper, 100)))%")
                }
                ForEach(Array(stride(from: 0, through: 100, by: 10)), id: \.self) { pct in
                    Text("\(pct)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .position(x: min(max(CGFloat(pct) / 100 * w, 8), w - 10), y: barHeight + 8)
                }
                if preset.channel != .luma {
                    Text(preset.channel.axisLabel)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .position(x: w - 12, y: barHeight + 8)
                        .offset(x: -24)
                }
            }
        }
    }

    @ViewBuilder
    private func bandFill(_ band: FalseColorPreset.Band) -> some View {
        let c0 = Color(rgb: FalseColorPreset.rgb(hex: band.color))
        if let end = band.endColor {
            LinearGradient(colors: [c0, Color(rgb: FalseColorPreset.rgb(hex: end))], startPoint: .leading, endPoint: .trailing)
        } else {
            Rectangle().fill(c0)
        }
    }

    private func format(_ v: Float) -> String {
        v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
    }
}

struct SkintoneLegend: View {
    let settings: ScopeSettings

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                LinearGradient(colors: [Color(red: 0.15, green: 0.95, blue: 0.15),
                                        Color(red: 1, green: 0.92, blue: 0),
                                        Color(red: 1, green: 0.12, blue: 0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(height: 18)
                HStack {
                    Text("On skin line")
                    Spacer()
                    Text("±\(Int(settings.skinTolerance / 2))°")
                    Spacer()
                    Text("±\(Int(settings.skinTolerance))°")
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            Text(settings.skintoneMode == .ycbcr
                 ? "YCbCr · skin line \(Int(settings.skintoneMode.centerDegrees))°"
                 : "HSL · hue \(Int(settings.skintoneMode.centerDegrees))°")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
        }
    }
}

struct ChannelClippingLegend: View {
    private let items: [(String, Color)] = [
        ("R", .red), ("G", .green), ("B", .blue), ("R+G", .yellow), ("All", .white),
        ("R=0", .cyan), ("G=0", Color(red: 1, green: 0, blue: 1)), ("B=0", .yellow), ("All=0", Color(red: 0.15, green: 0.35, blue: 1)),
    ]

    var body: some View {
        HStack(spacing: 10) {
            Text("Highlights").foregroundStyle(.secondary)
            ForEach(items.prefix(5), id: \.0) { swatch($0.0, $0.1) }
            Divider().frame(height: 16)
            Text("Shadows").foregroundStyle(.secondary)
            ForEach(items.suffix(4), id: \.0) { swatch($0.0, $0.1) }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10, design: .monospaced))
    }

    private func swatch(_ label: String, _ color: Color) -> some View {
        HStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 12, height: 12)
            Text(label)
        }
    }
}

/// Diverging key (green↔magenta or blue↔yellow) plus the GPU-measured average cast.
struct WhiteBalanceLegend: View {
    let settings: ScopeSettings
    let stats: WhiteBalanceStats?

    private var isTint: Bool { settings.imageMode == .tint }

    var body: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                LinearGradient(colors: isTint
                               ? [Color(red: 0.1, green: 0.95, blue: 0.25), .gray, Color(red: 1, green: 0.15, blue: 0.85)]
                               : [Color(red: 0.15, green: 0.45, blue: 1), .gray, Color(red: 1, green: 0.85, blue: 0)],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(height: 18)
                HStack {
                    Text(isTint ? "Green −\(Int(settings.wbRange))" : "Blue −\(Int(settings.wbRange))")
                    Spacer()
                    Text(isTint ? "a* 0" : "b* 0")
                    Spacer()
                    Text(isTint ? "+\(Int(settings.wbRange)) Magenta" : "+\(Int(settings.wbRange)) Yellow")
                }
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            readout.fixedSize()
        }
    }

    @ViewBuilder
    private var readout: some View {
        if let s = stats, s.sampleCount > 0 {
            // Neutrals are the meaningful reference for white balance; fall back to all pixels.
            let useNeutral = (!isTint || settings.tintNeutralsOnly) && s.neutralFraction > 0.001
            let a = useNeutral ? s.neutralMeanA : s.meanA
            let b = useNeutral ? s.neutralMeanB : s.meanB
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    castText(a, neg: "green", pos: "magenta", axis: "a*", emphasized: isTint)
                    castText(b, neg: "blue", pos: "yellow", axis: "b*", emphasized: !isTint)
                }
                Text(useNeutral ? "avg of neutrals · \(Int((s.neutralFraction * 100).rounded()))% of image"
                                : "avg of all pixels")
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 11, design: .monospaced))
        } else {
            Text("No signal").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func castText(_ v: Float, neg: String, pos: String, axis: String, emphasized: Bool) -> some View {
        let word = abs(v) < 0.5 ? "neutral" : (v < 0 ? neg : pos)
        return Text("\(axis) \(String(format: "%+.1f", v)) \(word)")
            .fontWeight(emphasized ? .semibold : .regular)
            .foregroundStyle(emphasized ? .primary : .secondary)
    }
}

extension Color {
    init(rgb: SIMD3<Float>) {
        self.init(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))
    }
}
