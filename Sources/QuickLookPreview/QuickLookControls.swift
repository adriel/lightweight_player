import AppKit

/// Controls laid out like Quick Look's own movie preview (AVKit's inline style): a Liquid Glass capsule along the
/// bottom with skip back / play-pause / skip forward, elapsed time, the timeline and the duration, and a smaller
/// capsule at the top right with the volume slider.
final class QuickLookControls: NSView {
    var onTogglePlay: (() -> Void)?
    var onSkip: ((Double) -> Void)?
    /// Timeline: fraction 0…1; `final` on mouse up.
    var onSeek: ((Double, _ final: Bool) -> Void)?
    var onScrubBegan: (() -> Void)?
    var onVolume: ((Double) -> Void)?
    var onToggleMute: (() -> Void)?

    let timeline = GlassSlider(knob: CGSize(width: 18, height: 12))
    let volume = GlassSlider(knob: CGSize(width: 16, height: 11))
    private let bottom = NSGlassEffectView()
    private let top = NSGlassEffectView()
    private let back = QuickLookControls.button("gobackward.15", size: 13)
    private let play = QuickLookControls.button("pause.fill", size: 15)
    private let forward = QuickLookControls.button("goforward.15", size: 13)
    private let speaker = QuickLookControls.button("speaker.wave.3.fill", size: 11)
    private let elapsed = QuickLookControls.label()
    private let total = QuickLookControls.label()

    /// The capsules (for "is the pointer over the controls").
    var panels: [NSView] { [bottom, top] }

    override init(frame: NSRect) {
        super.init(frame: frame)
        back.target = self; back.action = #selector(skipBack)
        forward.target = self; forward.action = #selector(skipForward)
        play.target = self; play.action = #selector(togglePlay)
        speaker.target = self; speaker.action = #selector(toggleMute)
        back.toolTip = "Skip back 15 seconds"; forward.toolTip = "Skip forward 15 seconds"
        timeline.onChange = { [weak self] v, final in self?.onSeek?(v, final) }
        timeline.onBegan = { [weak self] in self?.onScrubBegan?() }
        volume.onChange = { [weak self] v, _ in self?.onVolume?(v); self?.setVolume(v, muted: false) }
        volume.value = 1

        for g in [bottom, top] {
            g.style = .regular
            g.translatesAutoresizingMaskIntoConstraints = false
            addSubview(g)
        }
        let bar = NSView(), vol = NSView()
        bottom.contentView = bar
        top.contentView = vol
        let barViews: [NSView] = [back, play, forward, elapsed, timeline, total]
        barViews.forEach { $0.translatesAutoresizingMaskIntoConstraints = false; bar.addSubview($0) }
        [volume, speaker].forEach { $0.translatesAutoresizingMaskIntoConstraints = false; vol.addSubview($0) }
        elapsed.alignment = .right

        let barHeight: CGFloat = 30, volHeight: CGFloat = 28
        bottom.cornerRadius = barHeight / 2
        top.cornerRadius = volHeight / 2
        // Below the window's own size (500): at .defaultHigh these widened a portrait preview's window to
        // 360 / 0.56 = 643 pt behind Quick Look's narrower panel, so the picture was drawn off-centre and cut off.
        // The 360 pt minimum outranks the 56 % preference, so a narrow (portrait) panel keeps room for the timeline.
        let soft = NSLayoutConstraint.Priority.dragThatCannotResizeWindow
        let preferredWidth = bottom.widthAnchor.constraint(equalTo: widthAnchor, multiplier: 0.56)
        preferredWidth.priority = soft - 10
        NSLayoutConstraint.activate([
            bottom.centerXAnchor.constraint(equalTo: centerXAnchor),
            bottom.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            bottom.heightAnchor.constraint(equalToConstant: barHeight),
            preferredWidth,
            bottom.widthAnchor.constraint(greaterThanOrEqualToConstant: min(360, frame.width)).withPriority(soft),
            bottom.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -16),

            back.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14),
            back.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            play.leadingAnchor.constraint(equalTo: back.trailingAnchor, constant: 14),
            play.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            play.widthAnchor.constraint(equalToConstant: 16),
            forward.leadingAnchor.constraint(equalTo: play.trailingAnchor, constant: 14),
            forward.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            elapsed.leadingAnchor.constraint(equalTo: forward.trailingAnchor, constant: 12),
            elapsed.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            timeline.leadingAnchor.constraint(equalTo: elapsed.trailingAnchor, constant: 10),
            timeline.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            timeline.heightAnchor.constraint(equalToConstant: 20),
            total.leadingAnchor.constraint(equalTo: timeline.trailingAnchor, constant: 10),
            total.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            total.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),

            top.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            top.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            top.heightAnchor.constraint(equalToConstant: volHeight),
            volume.leadingAnchor.constraint(equalTo: vol.leadingAnchor, constant: 14),
            volume.centerYAnchor.constraint(equalTo: vol.centerYAnchor),
            volume.widthAnchor.constraint(equalToConstant: 92),
            volume.heightAnchor.constraint(equalToConstant: 20),
            speaker.leadingAnchor.constraint(equalTo: volume.trailingAnchor, constant: 8),
            speaker.centerYAnchor.constraint(equalTo: vol.centerYAnchor),
            speaker.widthAnchor.constraint(equalToConstant: 18),
            speaker.trailingAnchor.constraint(equalTo: vol.trailingAnchor, constant: -12),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Clicks pass through to the video except on the capsules.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let v = super.hitTest(point)
        return v === self ? nil : v
    }

    func update(time: Double, duration: Double, playing: Bool) {
        if !timeline.isDragging { timeline.value = duration > 0 ? min(1, max(0, time / duration)) : 0 }
        elapsed.stringValue = Self.format(time, like: duration)
        total.stringValue = Self.format(duration, like: duration)
        play.image = Self.symbol(playing ? "pause.fill" : "play.fill", size: 15)
    }

    func setVolume(_ v: Double, muted: Bool) {
        if !volume.isDragging { volume.value = muted ? 0 : v }
        let level = muted ? 0 : v
        let name = level == 0 ? "speaker.slash.fill" : level < 0.34 ? "speaker.wave.1.fill" : level < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        speaker.image = Self.symbol(name, size: 11)
    }

    @objc private func skipBack() { onSkip?(-15) }
    @objc private func skipForward() { onSkip?(15) }
    @objc private func togglePlay() { onTogglePlay?() }
    @objc private func toggleMute() { onToggleMute?() }

    /// "00:03" / "12:32", or "1:02:03" once the video is an hour or longer (both labels use the same shape).
    static func format(_ t: Double, like duration: Double) -> String {
        let s = Int(max(0, t.isFinite ? t : 0))
        if duration >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    private static func symbol(_ name: String, size: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
    }

    private static func button(_ name: String, size: CGFloat) -> NSButton {
        let b = NSButton(image: symbol(name, size: size) ?? NSImage(), target: nil, action: nil)
        b.isBordered = false
        b.contentTintColor = .white
        b.imageScaling = .scaleNone
        return b
    }

    private static func label() -> NSTextField {
        let l = NSTextField(labelWithString: "00:00")
        l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        l.textColor = NSColor.white.withAlphaComponent(0.6)
        l.setContentHuggingPriority(.required, for: .horizontal)
        l.setContentCompressionResistancePriority(.required, for: .horizontal)
        return l
    }
}

/// AVKit-style slider: thin translucent track, white fill, white pill knob.
final class GlassSlider: NSView {
    var value: Double = 0 { didSet { needsDisplay = true } }
    var onChange: ((Double, _ final: Bool) -> Void)?
    var onBegan: (() -> Void)?
    private(set) var isDragging = false
    private let knob: CGSize

    init(knob: CGSize) {
        self.knob = knob
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var track: CGRect {
        CGRect(x: knob.width / 2, y: bounds.midY - 1.5, width: max(0, bounds.width - knob.width), height: 3)
    }

    override func draw(_ dirtyRect: NSRect) {
        let t = track
        NSColor.white.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: t, xRadius: 1.5, yRadius: 1.5).fill()
        let x = t.minX + t.width * value
        NSColor.white.withAlphaComponent(0.9).setFill()
        NSBezierPath(roundedRect: CGRect(x: t.minX, y: t.minY, width: x - t.minX, height: t.height), xRadius: 1.5, yRadius: 1.5).fill()
        let k = CGRect(x: x - knob.width / 2, y: bounds.midY - knob.height / 2, width: knob.width, height: knob.height)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(roundedRect: k, xRadius: knob.height / 2, yRadius: knob.height / 2).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func fraction(_ event: NSEvent) -> Double {
        let p = convert(event.locationInWindow, from: nil)
        let t = track
        return t.width > 0 ? min(1, max(0, (p.x - t.minX) / t.width)) : 0
    }

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        onBegan?()
        value = fraction(event)
        onChange?(value, false)
    }
    override func mouseDragged(with event: NSEvent) {
        value = fraction(event)
        onChange?(value, false)
    }
    override func mouseUp(with event: NSEvent) {
        value = fraction(event)
        isDragging = false
        onChange?(value, true)
    }
}
