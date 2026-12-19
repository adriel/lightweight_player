import AppKit
import UniformTypeIdentifiers

@MainActor protocol PlayerViewDelegate: AnyObject {
    func playerViewDoubleClicked()
    func playerViewDropped(_ urls: [URL])
    func playerViewMouseActivity()
    func playerViewMouseExited()
    func playerViewMagnify(_ factor: CGFloat, ended: Bool)
    func playerViewCloseSidebar()
    func playerViewScrollVolume(_ delta: Double, lines: Bool)
}

/// Root content view: video (engine view), subtitle overlay, placeholder text and the floating control bar.
final class PlayerView: NSView {
    weak var delegate: PlayerViewDelegate?
    let controlBar = ControlBar()
    private let subtitleLabel = NSTextField(wrappingLabelWithString: "")
    private let placeholder = NSTextField(labelWithString: "Drop a video here\n⌘O open file  ·  ⇧⌘O open URL")
    private let osd = OSDView()
    private let bufferingHUD = BufferingHUD()
    let sidebar = SidebarContainer()
    private let thumbnail = ThumbnailPreview()
    private var sidebarTrailing: NSLayoutConstraint!
    private var sidebarDockedLeading: NSLayoutConstraint!
    private(set) var isSidebarShown = false
    /// Sidebar beside the picture (the window grew to make room) rather than over it.
    private(set) var isSidebarDocked = false
    /// The area the picture, controls, subtitles and OSD use: the whole view, or what's left of the docked sidebar.
    private let stage = NSLayoutGuide()
    private var stageTrailing: NSLayoutConstraint!
    private var stageFixedWidth: NSLayoutConstraint!
    private var videoView: NSView?
    private var tracking: NSTrackingArea?
    private var toastTimer: Timer?
    private var subtitleBottom: NSLayoutConstraint!
    var subtitleScale: Double = 1 { didSet { layoutSubtitleFont() } }
    private let bitmapLayer = CALayer()
    private var shownBitmaps: [SubtitleBitmap] = []
    private var bitmapVideoSize = CGSize.zero
    /// Current black-bar crop (normalized, top-left origin); image subtitles follow it.
    var crop: CGRect? { didSet { if crop != oldValue { layoutBitmaps() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL, .URL])

        placeholder.alignment = .center
        placeholder.textColor = NSColor.white.withAlphaComponent(0.45)
        placeholder.font = .systemFont(ofSize: 15, weight: .medium)
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        addSubview(placeholder)

        subtitleLabel.alignment = .center
        subtitleLabel.textColor = .white
        subtitleLabel.maximumNumberOfLines = 4
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        let shadow = NSShadow()
        shadow.shadowColor = .black
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        subtitleLabel.shadow = shadow
        subtitleLabel.isHidden = true
        addSubview(subtitleLabel)
        bitmapLayer.zPosition = 10
        layer?.addSublayer(bitmapLayer)

        osd.translatesAutoresizingMaskIntoConstraints = false
        osd.alphaValue = 0
        addSubview(osd)
        bufferingHUD.translatesAutoresizingMaskIntoConstraints = false
        bufferingHUD.isHidden = true
        addSubview(bufferingHUD)

        controlBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controlBar)
        barCenterX = controlBar.centerXAnchor.constraint(equalTo: stage.centerXAnchor)
        barBottom = controlBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Self.barDefaultBottom)
        controlBar.onDrag = { [weak self] phase, p in self?.dragBar(phase, p) }
        controlBar.onResetPosition = { [weak self] in
            Settings.shared.controlBarX = .nan; Settings.shared.controlBarY = .nan
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2; ctx.allowsImplicitAnimation = true
                self?.applySavedBarPosition(); self?.layoutSubtreeIfNeeded()
            }
        }
        addSubview(thumbnail)                       // frame-positioned in placeThumbnail
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.isHidden = true
        addSubview(sidebar)                         // above the control bar, like IINA
        sidebarTrailing = sidebar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: SidebarContainer.width)
        sidebarDockedLeading = sidebar.leadingAnchor.constraint(equalTo: stage.trailingAnchor)
        addLayoutGuide(stage)
        stageTrailing = stage.trailingAnchor.constraint(equalTo: trailingAnchor)
        stageFixedWidth = stage.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            stage.leadingAnchor.constraint(equalTo: leadingAnchor), stage.topAnchor.constraint(equalTo: topAnchor),
            stage.bottomAnchor.constraint(equalTo: bottomAnchor), stageTrailing,
            sidebarTrailing,
            sidebar.topAnchor.constraint(equalTo: topAnchor), sidebar.bottomAnchor.constraint(equalTo: bottomAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: SidebarContainer.width).withPriority(NSLayoutConstraint.Priority(490)),
            sidebar.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.8),
        ])

        centerGuide.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
        centerGuide.isHidden = true

        subtitleBottom = subtitleLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -28)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: centerYAnchor),

            subtitleLabel.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            subtitleLabel.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, multiplier: 0.9),
            subtitleBottom,

            bufferingHUD.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            bufferingHUD.centerYAnchor.constraint(equalTo: centerYAnchor),
            osd.topAnchor.constraint(equalTo: topAnchor, constant: 40),
            osd.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),

            barCenterX, barBottom,
            controlBar.heightAnchor.constraint(equalToConstant: ControlBar.preferredHeight),
            controlBar.widthAnchor.constraint(lessThanOrEqualToConstant: ControlBar.preferredWidth),
            controlBar.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -24),
            controlBar.widthAnchor.constraint(equalToConstant: ControlBar.preferredWidth).withPriority(NSLayoutConstraint.Priority(490)), // below windowSizeStayPut so the bar never resizes the window
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func setVideoView(_ v: NSView?) {
        videoView?.removeFromSuperview()
        videoView = v
        placeholder.isHidden = v != nil
        guard let v else { return }
        if let host = v as? LayerHostView { host.onZoomChange = { [weak self] z in self?.zoomChanged(z) } }
        v.frame = bounds
        v.autoresizingMask = [.width, .height]
        addSubview(v, positioned: .below, relativeTo: subtitleLabel)
    }

    // MARK: Draggable control bar (IINA-style), snapping to the horizontal centre with a guide line

    private var barCenterX: NSLayoutConstraint!
    private var barBottom: NSLayoutConstraint!
    private static let barDefaultBottom: CGFloat = 24
    private static let snapDistance: CGFloat = 10
    private let centerGuide = CALayer()
    private var dragStart: (mouse: NSPoint, x: CGFloat, bottom: CGFloat)?
    private var snapped = true

    private func dragBar(_ phase: NSEvent.EventType, _ windowPoint: NSPoint) {
        let p = convert(windowPoint, from: nil)
        if ProcessInfo.processInfo.environment["LP_DRAG_DEBUG"] != nil { NSLog("drag %@ p=%.0f,%.0f x=%.0f b=%.0f", String(describing: phase.rawValue), p.x, p.y, barCenterX.constant, barBottom.constant) }
        switch phase {
        case .leftMouseDown:
            dragStart = (p, barCenterX.constant, -barBottom.constant)
            snapped = abs(barCenterX.constant) < 0.5
        case .leftMouseDragged:
            guard let s = dragStart else { return }
            delegate?.playerViewMouseActivity()                    // keep the controls up while dragging
            var x = s.x + (p.x - s.mouse.x)
            let bottom = s.bottom + (p.y - s.mouse.y)
            let nowSnapped = abs(x) < Self.snapDistance
            if nowSnapped { x = 0 }
            if nowSnapped && !snapped { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
            snapped = nowSnapped
            CATransaction.begin(); CATransaction.setDisableActions(true)
            if centerGuide.superlayer == nil, let barLayer = controlBar.layer { layer?.insertSublayer(centerGuide, below: barLayer) }
            centerGuide.isHidden = !nowSnapped
            centerGuide.frame = CGRect(x: stage.frame.midX - 0.5, y: 0, width: 1, height: bounds.height)
            CATransaction.commit()
            placeBar(x: x, bottom: bottom)
        default:
            guard dragStart != nil else { return }
            dragStart = nil
            centerGuide.isHidden = true
            // Remember as fractions so the bar keeps its place when the window resizes or goes full screen.
            Settings.shared.controlBarX = stage.frame.width > 0 ? Double(barCenterX.constant / stage.frame.width) : .nan
            Settings.shared.controlBarY = bounds.height > 0 ? Double(-barBottom.constant / bounds.height) : .nan
        }
    }

    /// Clamp inside the view (and below the title bar) and apply.
    private func placeBar(x: CGFloat, bottom: CGFloat) {
        let w = controlBar.frame.width > 0 ? controlBar.frame.width : ControlBar.preferredWidth
        let h = ControlBar.preferredHeight
        let margin: CGFloat = 8, top: CGFloat = 34
        let maxX = max(0, stage.frame.width / 2 - w / 2 - margin)
        barCenterX.constant = min(max(x, -maxX), maxX)
        barBottom.constant = -min(max(bottom, margin), max(margin, bounds.height - h - top))
    }

    private func applySavedBarPosition() {
        guard dragStart == nil else { return }
        let fx = Settings.shared.controlBarX, fy = Settings.shared.controlBarY
        placeBar(x: fx.isNaN ? 0 : CGFloat(fx) * stage.frame.width, bottom: fy.isNaN ? Self.barDefaultBottom : CGFloat(fy) * bounds.height)
    }

    /// Black strip kept above the picture (full screen below the camera housing).
    var videoTopInset: CGFloat = 0 { didSet { if videoTopInset != oldValue { needsLayout = true } } }

    override func layout() {
        super.layout()
        videoView?.frame = NSRect(x: 0, y: 0, width: stage.frame.width, height: max(0, bounds.height - videoTopInset))
        zoomHost?.clipsOverflow = videoTopInset > 0 || isSidebarDocked
        applySavedBarPosition()
        layoutSubtitleFont()
        layoutBitmaps()
    }

    /// Image subtitles (PGS / VobSub), positioned over the aspect-fit video rect.
    func showBitmaps(_ items: [SubtitleBitmap], videoSize: CGSize) {
        guard items != shownBitmaps || videoSize != bitmapVideoSize else { return }
        shownBitmaps = items
        bitmapVideoSize = videoSize
        layoutBitmaps()
    }

    private func layoutBitmaps() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        bitmapLayer.frame = bounds
        let subs = bitmapLayer.sublayers ?? []
        guard !shownBitmaps.isEmpty, bitmapVideoSize.width > 0, bitmapVideoSize.height > 0 else { subs.forEach { $0.removeFromSuperlayer() }; return }
        let area = stage.frame
        let video = VideoGeometry.frameRect(bounds: area, videoSize: bitmapVideoSize, crop: crop)
        for (i, b) in shownBitmaps.enumerated() {
            let l = i < subs.count ? subs[i] : { let n = CALayer(); n.contentsGravity = .resize; bitmapLayer.addSublayer(n); return n }()
            l.contents = b.image
            var f = CGRect(x: video.minX + b.rect.minX * video.width, y: video.maxY - b.rect.maxY * video.height,
                           width: b.rect.width * video.width, height: b.rect.height * video.height)
            // Subtitles authored inside a (now cropped) bar: pull them back into view.
            if f.minY < 8 { f.origin.y = 8 }
            if f.maxY > bounds.height - 8 { f.origin.y = bounds.height - 8 - f.height }
            if f.minX < 0 { f.origin.x = 0 }
            if f.maxX > area.maxX { f.origin.x = area.maxX - f.width }
            l.frame = f
        }
        for l in subs.dropFirst(shownBitmaps.count) { l.removeFromSuperlayer() }
    }

    private func layoutSubtitleFont() {
        let size = max(14, bounds.height * 0.045 * CGFloat(subtitleScale))
        if subtitleLabel.font?.pointSize != size { subtitleLabel.font = .systemFont(ofSize: size, weight: .semibold) }
    }

    func showSubtitle(_ text: String?) {
        if let text, !text.isEmpty {
            if subtitleLabel.stringValue != text { subtitleLabel.stringValue = text }
            subtitleLabel.isHidden = false
        } else if !subtitleLabel.isHidden {
            subtitleLabel.isHidden = true
        }
    }

    // MARK: Seek-bar thumbnail

    private var thumbnailFraction = 0.0
    private var thumbnailPoints: CGFloat = 240

    /// Shows `image` above the control bar at seek-bar position `fraction` (longest side `points`).
    func showThumbnail(_ image: CGImage, at fraction: Double, points: CGFloat) {
        thumbnail.setImage(image)
        thumbnailPoints = points
        moveThumbnail(to: fraction)
    }

    /// Follows the pointer with the current image (until the next one is ready); no-op while none is shown.
    func moveThumbnail(to fraction: Double) {
        thumbnailFraction = fraction
        guard let img = thumbnail.image, controlBar.alphaValue > 0.01, !controlBar.isHidden else { thumbnail.isHidden = true; return }
        let aspect = CGFloat(img.height) / CGFloat(max(img.width, 1))
        var w = thumbnailPoints, h = thumbnailPoints * aspect
        if h > w { h = thumbnailPoints; w = thumbnailPoints / aspect }
        // Don't let it outgrow a small window.
        let fit = min(1, (stage.frame.width - 16) / max(w, 1), (bounds.height * 0.6) / max(h, 1))
        w = (w * fit).rounded(); h = (h * fit).rounded()
        let anchor = convert(controlBar.seekPoint(at: fraction), from: controlBar)
        let bar = controlBar.frame
        let x = min(max(anchor.x - w / 2, 8), stage.frame.width - w - 8)
        var y = bar.maxY + 8
        if y + h > bounds.height - videoTopInset - 4 { y = bar.minY - 8 - h }    // bar dragged to the top: show below it
        thumbnail.frame = NSRect(x: x, y: max(4, y), width: w, height: h)
        thumbnail.isHidden = false
    }

    func hideThumbnail() {
        thumbnail.isHidden = true
        thumbnail.setImage(nil)
    }

    /// Lift subtitles above the control bar while it's visible.
    func setControlsVisible(_ visible: Bool, animated: Bool) {
        if !visible { hideThumbnail() }
        let apply = {
            self.controlBar.animator().alphaValue = visible ? 1 : 0
            self.subtitleBottom.animator().constant = visible ? -(ControlBar.preferredHeight + 30) : -28
        }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in ctx.duration = 0.25; apply() }
        } else {
            controlBar.alphaValue = visible ? 1 : 0
            subtitleBottom.constant = visible ? -(ControlBar.preferredHeight + 30) : -28
        }
    }

    // MARK: Sidebar

    /// Slides the sidebar in from the right edge (or out).
    func setSidebarShown(_ show: Bool, animated: Bool = true) {
        guard show != isSidebarShown, !isSidebarDocked else { return }
        isSidebarShown = show
        if show { sidebar.isHidden = false; layoutSubtreeIfNeeded() }
        let w = max(sidebar.frame.width, SidebarContainer.width)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = animated ? 0.22 : 0
            ctx.timingFunction = CAMediaTimingFunction(name: show ? .easeOut : .easeIn)
            ctx.allowsImplicitAnimation = true
            sidebarTrailing.animator().constant = show ? 0 : w
            layoutSubtreeIfNeeded()
        }, completionHandler: { [weak self] in
            guard let self, !self.isSidebarShown else { return }
            self.sidebar.isHidden = true
        })
    }

    // Docked sidebar: the window grows/shrinks by the sidebar's width while the picture holds its width, so the
    // sidebar is revealed from (or tucked behind) the window's right edge.

    /// Puts the sidebar beside the picture, holding the picture at `stageWidth` until `releaseStage()`.
    func dockSidebar(holdingStageWidth stageWidth: CGFloat) {
        isSidebarShown = true; isSidebarDocked = true
        sidebar.isHidden = false
        sidebarTrailing.isActive = false
        sidebarDockedLeading.isActive = true
        holdStage(stageWidth)
    }

    /// Starts tucking the docked sidebar away; call `finishUndock()` once the window has shrunk.
    func beginUndock(holdingStageWidth stageWidth: CGFloat) {
        isSidebarShown = false
        holdStage(stageWidth)
    }

    func finishUndock() {
        guard isSidebarDocked else { return }
        isSidebarDocked = false
        sidebar.isHidden = true
        sidebarDockedLeading.isActive = false
        sidebarTrailing.constant = SidebarContainer.width
        sidebarTrailing.isActive = true
        releaseStage()
    }

    /// The picture fills whatever the sidebar leaves (follows window resizes again).
    func releaseStage() {
        stageFixedWidth.isActive = false
        stageTrailing.constant = isSidebarDocked ? -SidebarContainer.width : 0
        stageTrailing.isActive = true
        needsLayout = true
    }

    private func holdStage(_ width: CGFloat) {
        stageTrailing.isActive = false
        stageFixedWidth.constant = width
        stageFixedWidth.isActive = true
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    func flash(_ message: String) {
        osd.show(text: message)
        presentOSD()
    }

    /// Spinner + progress while a stream buffers (nil hides it).
    func setBuffering(_ b: (progress: Double, bytesPerSecond: Double)?) {
        guard let b else { if !bufferingHUD.isHidden { bufferingHUD.isHidden = true; bufferingHUD.stop() }; return }
        bufferingHUD.update(progress: b.progress, bytesPerSecond: b.bytesPerSecond)
        if bufferingHUD.isHidden { bufferingHUD.isHidden = false; bufferingHUD.start() }
    }

    /// IINA-style OSD: large value, dimmer secondary text, thin progress bar (seek position, volume).
    func flash(primary: String, secondary: String, progress: Double) {
        osd.show(primary: primary, secondary: secondary, progress: progress)
        presentOSD()
    }

    private func presentOSD() {
        osd.alphaValue = 1
        toastTimer?.invalidate()
        toastTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self] _ in
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; self?.osd.animator().alphaValue = 0 }
        }
    }

    // MARK: Mouse

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let t = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(t); tracking = t
    }
    override func mouseMoved(with e: NSEvent) { delegate?.playerViewMouseActivity() }
    override func mouseEntered(with e: NSEvent) { delegate?.playerViewMouseActivity() }
    override func mouseExited(with e: NSEvent) { delegate?.playerViewMouseExited() }
    // MARK: Zoom & pan
    // Pinch zooms the picture around the pointer (⌥-pinch resizes the window instead); two-finger scroll or a
    // drag pans while zoomed; a two-finger double-tap toggles 2× / fit.

    private var zoomHost: LayerHostView? { videoView as? LayerHostView }
    var zoom: CGFloat { zoomHost?.zoom ?? 1 }
    private var panLast: NSPoint?

    private func isOverSidebar(_ e: NSEvent) -> Bool {
        isSidebarShown && sidebar.frame.contains(convert(e.locationInWindow, from: nil))
    }

    private func hostPoint(_ e: NSEvent) -> CGPoint? { zoomHost.map { $0.convert(e.locationInWindow, from: nil) } }

    override func magnify(with e: NSEvent) {
        if e.modifierFlags.contains(.option) {
            delegate?.playerViewMagnify(1 + e.magnification, ended: e.phase == .ended || e.phase == .cancelled)
            return
        }
        guard let host = zoomHost, !isOverSidebar(e) else { return }
        host.setZoom(host.zoom * (1 + e.magnification), around: hostPoint(e))
    }

    override func smartMagnify(with e: NSEvent) {
        guard let host = zoomHost, !isOverSidebar(e) else { return }
        host.setZoom(host.zoom > 1 ? 1 : 2, around: hostPoint(e), animated: true)
    }

    override func scrollWheel(with e: NSEvent) {
        guard !isOverSidebar(e) else { super.scrollWheel(with: e); return }
        if let host = zoomHost, host.zoom > 1 {
            let k: CGFloat = e.hasPreciseScrollingDeltas ? 1 : 12          // mouse wheel: lines, not points
            host.panBy(dx: e.scrollingDeltaX * k, dy: -e.scrollingDeltaY * k)
            return
        }
        scrollVolume(e)
    }

    /// IINA-style: vertical scroll over the video changes the volume. The gesture's axis is fixed when it starts,
    /// so a sideways swipe never nudges it; momentum after the fingers lift is ignored.
    private var scrollAxisVertical: Bool?
    private func scrollVolume(_ e: NSEvent) {
        if e.phase == .began || e.phase == .mayBegin { scrollAxisVertical = nil }
        guard e.momentumPhase.isEmpty else { return }
        let dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        if e.hasPreciseScrollingDeltas {
            if scrollAxisVertical == nil, dx != 0 || dy != 0 { scrollAxisVertical = abs(dy) > abs(dx) }
            if e.phase == .ended || e.phase == .cancelled { scrollAxisVertical = nil }
            guard scrollAxisVertical == true else { return }
        } else if abs(dx) > abs(dy) { return }
        // Physical direction: fingers / wheel up = louder, whatever the natural-scrolling setting.
        let up = Double(e.isDirectionInvertedFromDevice ? -dy : dy)
        guard up != 0 else { return }
        delegate?.playerViewScrollVolume(e.hasPreciseScrollingDeltas ? up * 0.002 : up, lines: !e.hasPreciseScrollingDeltas)
    }

    /// Zoom in/out by a step around the centre (menu, keyboard); nil resets to fit.
    func stepZoom(_ factor: CGFloat?) {
        guard let host = zoomHost else { return }
        host.setZoom(factor.map { host.zoom * $0 } ?? 1, animated: true)
    }

    fileprivate func zoomChanged(_ z: CGFloat) {
        flash(z <= 1.001 ? "Zoom: fit" : String(format: z < 10 ? "Zoom %.1f×" : "Zoom %.0f×", z))
    }

    override func mouseDown(with e: NSEvent) {
        // A click on the video closes the sidebar (and does nothing else).
        if isSidebarShown { delegate?.playerViewCloseSidebar(); return }
        if e.clickCount == 2 { panLast = nil; delegate?.playerViewDoubleClicked() }
        else if zoom > 1 { panLast = e.locationInWindow; NSCursor.closedHand.push() }   // drag pans the zoomed picture
        else { window?.performDrag(with: e) }
    }
    override func mouseDragged(with e: NSEvent) {
        guard let last = panLast, let host = zoomHost else { return }
        let p = e.locationInWindow
        host.panBy(dx: p.x - last.x, dy: p.y - last.y)
        panLast = p
    }
    override func mouseUp(with e: NSEvent) {
        guard panLast != nil else { return }
        panLast = nil
        NSCursor.pop()
    }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: Drag & drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        guard !urls.isEmpty else { return false }
        delegate?.playerViewDropped(urls)
        return true
    }
}

extension NSLayoutConstraint {
    func withPriority(_ p: NSLayoutConstraint.Priority) -> NSLayoutConstraint { priority = p; return self }
}

/// On-screen display in IINA's style: dark HUD material, rounded, hairline border; text plus optional bar.
final class OSDView: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private let track = CALayer(), fill = CALayer()
    private let barHost = NSView()
    private var barHeight: NSLayoutConstraint!
    private var labelBottom: NSLayoutConstraint!
    private var progress = 0.0

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow
        blendingMode = .withinWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byClipping
        barHost.translatesAutoresizingMaskIntoConstraints = false
        barHost.wantsLayer = true
        track.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        fill.backgroundColor = NSColor.controlAccentColor.cgColor
        track.cornerRadius = 2; fill.cornerRadius = 2
        barHost.layer?.addSublayer(track); barHost.layer?.addSublayer(fill)
        addSubview(label); addSubview(barHost)
        barHeight = barHost.heightAnchor.constraint(equalToConstant: 4)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            barHost.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 6),
            barHost.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            barHost.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            barHost.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            barHeight,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(text: String) {
        label.attributedStringValue = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor.white])
        barHost.isHidden = true
        barHeight.constant = 0
    }

    func show(primary: String, secondary: String, progress: Double) {
        let s = NSMutableAttributedString(string: primary, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .regular), .foregroundColor: NSColor.white])
        if !secondary.isEmpty { s.append(NSAttributedString(string: " / " + secondary, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 24, weight: .regular), .foregroundColor: NSColor.white.withAlphaComponent(0.55)])) }
        label.attributedStringValue = s
        barHost.isHidden = false
        barHeight.constant = 4
        self.progress = min(max(progress, 0), 1)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = barHost.bounds
        track.frame = b
        fill.frame = CGRect(x: 0, y: 0, width: max(b.height, b.width * progress), height: b.height)
        CATransaction.commit()
    }
}

/// Centred "Buffering…" HUD: spinner, percentage of the resume threshold, download speed.
final class BufferingHUD: NSVisualEffectView {
    private let spinner = NSProgressIndicator()
    private let label = NSTextField(labelWithString: "Buffering…")
    private let detail = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .hudWindow; blendingMode = .withinWindow; state = .active
        appearance = NSAppearance(named: .vibrantDark)
        wantsLayer = true
        layer?.cornerRadius = 14; layer?.masksToBounds = true
        layer?.borderWidth = 0.5; layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        spinner.style = .spinning; spinner.controlSize = .regular; spinner.isDisplayedWhenStopped = false
        label.font = .systemFont(ofSize: 14, weight: .semibold); label.textColor = .white
        detail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); detail.textColor = NSColor.white.withAlphaComponent(0.65)
        let stack = NSStackView(views: [spinner, label, detail])
        stack.orientation = .vertical; stack.spacing = 6; stack.alignment = .centerX
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22), stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 16), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
            widthAnchor.constraint(greaterThanOrEqualToConstant: 150),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func start() { spinner.startAnimation(nil) }
    func stop() { spinner.stopAnimation(nil) }
    func update(progress: Double, bytesPerSecond: Double) {
        label.stringValue = String(format: "Buffering… %d%%", Int((progress * 100).rounded()))
        detail.stringValue = bytesPerSecond > 0 ? InfoFormat.bitrate(bytesPerSecond * 8) : "connecting…"
    }
}
