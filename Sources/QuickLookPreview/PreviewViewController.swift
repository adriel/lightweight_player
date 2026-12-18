import AppKit
import Quartz

/// Quick Look preview (Finder's space bar, Get Info, Open/Save panels) for formats macOS can't open itself: WebM
/// plays with the app's engine C (libavformat demux → VideoToolbox / AVSampleBuffer renderers), Magic Lantern raw
/// (.mlv) with the app's MLV engine (in-app decode + Metal develop), so it costs the same as playing it in
/// LightPlayer, with controls styled like Quick Look's own movie preview.
final class PreviewViewController: NSViewController, QLPreviewingController {
    private var engine: PlayerEngine?
    private let controls = QuickLookControls(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
    private var uiTimer: Timer?
    private var hideWork: DispatchWorkItem?
    private var ended = false
    private var muted = false
    private var volume = 1.0
    private var stopped = false

    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        let root = PreviewRootView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        root.onMouseMoved = { [weak self] in self?.showControls() }
        root.onMouseExited = { [weak self] in self?.hideControls(after: 0) }
        root.onClick = { [weak self] in self?.togglePlay() }
        // Quick Look takes the view out of its window as soon as the panel starts closing, well before
        // viewDidDisappear (after the close animation): silence the audio right then.
        root.onLeftWindow = { [weak self] in self?.stopSound() }
        view = root
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let e: PlayerEngine = url.pathExtension.lowercased() == "mlv" ? MLVEngine() : SampleBufferEngine()
        engine = e
        let video = e.view
        video.translatesAutoresizingMaskIntoConstraints = false
        controls.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(video)
        view.addSubview(controls)
        for v in [video, controls] {
            NSLayoutConstraint.activate([
                v.leadingAnchor.constraint(equalTo: view.leadingAnchor), v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                v.topAnchor.constraint(equalTo: view.topAnchor), v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
        }
        controls.onTogglePlay = { [weak self] in self?.togglePlay() }
        controls.onSkip = { [weak self] s in self?.skip(s) }
        controls.onSeek = { [weak self] f, final in self?.seek(fraction: f, final: final) }
        controls.onVolume = { [weak self] v in self?.setVolume(v) }
        controls.onToggleMute = { [weak self] in self?.toggleMute() }
        controls.setVolume(volume, muted: false)
        controls.alphaValue = 0

        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            var pending: CheckedContinuation<Void, Error>? = c
            e.onEvent = { [weak self] ev in
                switch ev {
                case .ready:
                    self?.ready()
                    pending?.resume(); pending = nil
                case .failed(let msg):
                    pending?.resume(throwing: NSError(domain: "LightPlayerPreview", code: 1,
                                                      userInfo: [NSLocalizedDescriptionKey: msg]))
                    pending = nil
                case .videoSizeChanged:
                    (e.view as? LayerHostView)?.videoSize = e.naturalSize
                case .ended:
                    self?.ended = true
                    self?.updateControls()
                    self?.showControls()
                default: break
                }
            }
            e.open(url)
        }
    }

    private func ready() {
        guard let e = engine, !stopped else { return }
        let size = e.naturalSize
        (e.view as? LayerHostView)?.videoSize = size
        if size.width > 0, size.height > 0 { preferredContentSize = Self.panelSize(for: size) }
        e.volume = Float(volume)
        e.play()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateControls() }
        }
        updateControls()
        showControls()
    }

    /// Quick Look caps the panel's width and height separately, not in proportion: a 1600×900 clip asked for at
    /// full size came out about 990×590 pt and a 1080×1920 portrait clip about 1000×725, both with black bars.
    /// Asking for a size already scaled to fit below those caps keeps the panel at the video's shape.
    private static func panelSize(for video: CGSize) -> CGSize {
        let screen = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let maxW = screen.width * 0.65
        let maxH = (screen.height - 60) * 0.8   // room for the panel's title bar
        let scale = min(1, maxW / video.width, maxH / video.height)
        return CGSize(width: (video.width * scale).rounded(), height: (video.height * scale).rounded())
    }

    private func updateControls() {
        guard let e = engine else { return }
        controls.update(time: ended ? e.duration : e.currentTime, duration: e.duration, playing: e.isPlaying && !ended)
    }

    // MARK: Showing / hiding (like AVKit: visible while the pointer moves, gone after a moment of playing)

    private func showControls() {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; controls.animator().alphaValue = 1 }
        hideControls(after: 2.5)
    }

    private func hideControls(after delay: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let e = self.engine, e.isPlaying, !self.ended,
                  !self.controls.timeline.isDragging, !self.controls.volume.isDragging, !self.pointerOverControls else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; self.controls.animator().alphaValue = 0 }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private var pointerOverControls: Bool {
        guard let w = view.window else { return false }
        let p = w.mouseLocationOutsideOfEventStream
        return controls.panels.contains { $0.bounds.contains($0.convert(p, from: nil)) }
    }

    // MARK: Playback

    private func togglePlay() {
        guard let e = engine else { return }
        if ended {
            ended = false
            e.seek(to: 0, accurate: false)
            e.play()
        } else if e.isPlaying {
            e.pause()
        } else {
            e.play()
        }
        updateControls()
        showControls()
    }

    /// Frame-accurate seeks decode from the keyframe before the target to the target. With hardware decoding
    /// that is quick; in software (AV1 without an AV1 media engine, VP8…) it can take seconds at 4K, so those
    /// land on the nearest keyframe instead.
    private var accurateSeeks: Bool { engine is MLVEngine || (engine?.videoDecoding?.hardware ?? true) }   // MLV: every frame intra

    private func skip(_ seconds: Double) {
        guard let e = engine, e.duration > 0 else { return }
        ended = false
        let t = min(max(0, e.currentTime + seconds), e.duration - 0.5)
        if accurateSeeks { e.seek(to: t, accurate: true) } else { e.scrub(to: t, forward: seconds > 0) }
        updateControls()
        showControls()
    }

    /// While dragging: keyframe scrubbing, each landed frame shown before the next jump starts (requests in between
    /// collapse to the newest), so the picture follows the pointer. On release: the exact frame when that's quick.
    private func seek(fraction: Double, final: Bool) {
        guard let e = engine, e.duration > 0 else { return }
        ended = false
        let t = fraction * e.duration
        if final && accurateSeeks { e.seek(to: t, accurate: true) }
        else { e.scrub(to: t, forward: t > e.currentTime) }
        showControls()
    }

    private func setVolume(_ v: Double) {
        volume = v
        muted = false
        engine?.volume = Float(v)
        showControls()
    }

    private func toggleMute() {
        muted.toggle()
        if !muted && volume == 0 { volume = 1 }
        engine?.volume = muted ? 0 : Float(volume)
        controls.setVolume(volume, muted: muted)
        showControls()
    }

    // MARK: Closing

    /// Silence and stop the clock immediately. The engine's close() waits for its feed queue (which may be busy
    /// decoding a 4K frame in software) while already-queued audio keeps playing; the renderer's volume doesn't.
    private func stopSound() {
        guard let e = engine else { return }
        e.volume = 0
        e.pause()
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stopSound()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        shutDown()
    }

    deinit { MainActor.assumeIsolated { shutDown() } }

    private func shutDown() {
        stopped = true
        uiTimer?.invalidate(); uiTimer = nil
        hideWork?.cancel()
        engine?.onEvent = nil
        engine?.close()
        engine = nil
    }
}

/// Shows the controls when the pointer moves over the preview; a click on the picture plays / pauses.
private final class PreviewRootView: NSView {
    var onMouseMoved: (() -> Void)?
    var onMouseExited: (() -> Void)?
    var onClick: (() -> Void)?
    var onLeftWindow: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, window != nil { onLeftWindow?() }
    }
    override func mouseMoved(with event: NSEvent) { onMouseMoved?() }
    override func mouseEntered(with event: NSEvent) { onMouseMoved?() }
    override func mouseExited(with event: NSEvent) { onMouseExited?() }
    override func mouseUp(with event: NSEvent) { if event.clickCount == 1 { onClick?() } }
}
