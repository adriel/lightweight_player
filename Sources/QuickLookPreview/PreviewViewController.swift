import AppKit
import Quartz

/// Quick Look preview (Finder's space bar, Get Info, Open/Save panels) for formats macOS can't open itself, e.g.
/// WebM: plays the file with the app's engine C (libavformat demux → VideoToolbox / AVSampleBuffer renderers),
/// so it costs the same as playing it in LightPlayer, with the app's floating control bar.
final class PreviewViewController: NSViewController, QLPreviewingController, ControlBarDelegate {
    private var engine: SampleBufferEngine?
    private let bar = ControlBar()
    private var uiTimer: Timer?
    private var hideWork: DispatchWorkItem?
    private var ended = false
    private var lastScrub = Date.distantPast

    override var nibName: NSNib.Name? { nil }

    override func loadView() {
        let root = PreviewRootView(frame: NSRect(x: 0, y: 0, width: 800, height: 450))
        root.wantsLayer = true
        root.layer?.backgroundColor = NSColor.black.cgColor
        root.onMouseMoved = { [weak self] in self?.showControls() }
        root.onMouseExited = { [weak self] in self?.hideControls(after: 0) }
        root.onClick = { [weak self] in self?.togglePlay() }
        view = root
    }

    func preparePreviewOfFile(at url: URL) async throws {
        let e = SampleBufferEngine()
        engine = e
        let video = e.view
        video.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(video)
        bar.delegate = self
        bar.hideTools()
        bar.setVolume(Double(e.volume), muted: false)
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            video.leadingAnchor.constraint(equalTo: view.leadingAnchor), video.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            video.topAnchor.constraint(equalTo: view.topAnchor), video.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
            bar.heightAnchor.constraint(equalToConstant: ControlBar.preferredHeight),
            bar.widthAnchor.constraint(equalToConstant: ControlBar.preferredWidth).withPriority(.defaultHigh),
            bar.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -24),
        ])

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
                    self?.showControls()
                default: break
                }
            }
            e.open(url)
        }
    }

    private func ready() {
        guard let e = engine else { return }
        let size = e.naturalSize
        (e.view as? LayerHostView)?.videoSize = size
        if size.width > 0, size.height > 0 { preferredContentSize = size }   // Quick Look fits it to the screen
        e.play()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.updateBar() }
        updateBar()
        showControls()
    }

    private func updateBar() {
        guard let e = engine else { return }
        bar.update(time: e.currentTime, duration: e.duration, playing: e.isPlaying && !ended, buffered: [])
    }

    private func showControls() {
        bar.animator().alphaValue = 1
        hideControls(after: 2)
    }

    private func hideControls(after delay: Double) {
        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self, let e = self.engine, e.isPlaying, !self.ended, !self.bar.seek.isDragging else { return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; self.bar.animator().alphaValue = 0 }
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    private func togglePlay() {
        guard let e = engine else { return }
        if ended {
            ended = false
            e.seek(to: 0, accurate: true)
            e.play()
        } else if e.isPlaying {
            e.pause()
        } else {
            e.play()
        }
        updateBar()
        showControls()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        shutDown()
    }

    deinit { MainActor.assumeIsolated { shutDown() } }

    private func shutDown() {
        uiTimer?.invalidate(); uiTimer = nil
        hideWork?.cancel()
        engine?.onEvent = nil
        engine?.close()
        engine = nil
    }

    // MARK: ControlBarDelegate

    func controlBarTogglePlay() { togglePlay() }
    func controlBarSkip(_ seconds: Double) {
        guard let e = engine, e.duration > 0 else { return }
        ended = false
        e.seek(to: min(max(0, e.currentTime + seconds), e.duration - 0.5), accurate: true)
        showControls()
    }
    func controlBarSeek(fraction: Double, final: Bool) {
        guard let e = engine, e.duration > 0 else { return }
        ended = false
        let t = fraction * e.duration
        if final { e.seek(to: t, accurate: true) }
        else if Date().timeIntervalSince(lastScrub) > 0.12 { lastScrub = Date(); e.seek(to: t, accurate: false) }
        showControls()
    }
    func controlBarVolume(_ v: Double) { engine?.volume = Float(v) }
    func controlBarToggleMute() {
        guard let e = engine else { return }
        let muted = e.volume > 0
        e.volume = muted ? 0 : Float(bar.volume.value)
        bar.setVolume(bar.volume.value, muted: muted)
    }
    func controlBarShowSubtitleMenu(from: NSView) {}
    func controlBarShowVideoAdjust(from: NSView) {}
    func controlBarTogglePiP() {}
    func controlBarTimeString(at fraction: Double) -> String { formatTime(fraction * (engine?.duration ?? 0)) }
    func controlBarHover(fraction: Double?) {}
}

/// Shows the controls when the pointer moves over the preview; a click on the picture plays / pauses.
private final class PreviewRootView: NSView {
    var onMouseMoved: (() -> Void)?
    var onMouseExited: (() -> Void)?
    var onClick: (() -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseMoved(with event: NSEvent) { onMouseMoved?() }
    override func mouseEntered(with event: NSEvent) { onMouseMoved?() }
    override func mouseExited(with event: NSEvent) { onMouseExited?() }
    override func mouseUp(with event: NSEvent) { if event.clickCount == 1 { onClick?() } }
}
