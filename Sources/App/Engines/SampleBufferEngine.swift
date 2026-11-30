import AppKit
import AVFoundation
import AVKit

/// Engine C: libavformat demuxes; compressed samples go straight to AVSampleBufferDisplayLayer /
/// AVSampleBufferAudioRenderer, which decode with VideoToolbox / AudioToolbox. A/V sync by
/// AVSampleBufferRenderSynchronizer. The app never touches decoded pixels.
final class SampleBufferEngine: PlayerEngine {
    let kind = EngineKind.sampleBuffer
    let view: NSView
    var onEvent: ((EngineEvent) -> Void)?
    private(set) var warnings: [EngineWarning] = []
    private(set) var notices: [String] = []

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "engine.c.feed", qos: .userInitiated)
    // Samples go in through receivers (one per renderer, from the synchronizer it's attached to). Each renderer is
    // fed by its own detached Task: it asks the feed queue for one sample at a time and suspends in enqueue(_:)
    // until the renderer wants more, so decoding stays pull-driven and nothing piles up in RAM.
    private let audioReceiver: AVSampleBufferAudioRenderer.Receiver
    private var videoReceiver: AVSampleBufferVideoRenderer.Receiver?    // set on main in open(), before feeding
    private var videoTask: Task<Void, Never>?, audioTask: Task<Void, Never>?   // feed queue
    /// Feed queue: the audio task while it waits out audioMayWait (see wakeAudio).
    private var audioWake: CheckedContinuation<Void, Never>?
    private var videoFailed = false                                      // main
    /// Feed queue: bumped by an audio-only refill (separate audio input), so the replaced audio task stops.
    private var audioGeneration = 0
    /// Feed queue: listeners for renderingEventsAfterFinishedEnqueuing, started once a feed has enqueued its last
    /// sample (end of stream); stopped with the feed.
    private var videoEvents: Task<Void, Never>?, audioEvents: Task<Void, Never>?
    private var audioRefillPending = false                               // main

    private var demuxer: FFDemuxer?
    // Packets demuxed for one renderer while feeding the other. Bounded by the renderers' own lead.
    private var videoPending: [CMSampleBuffer] = []
    private var audioPending: [CMSampleBuffer] = []
    private var audioThrottled = false
    private var lastAudioPTS = 0.0, lastVideoPTS = 0.0
    /// Audio before an accurate-seek target is dropped (video uses DoNotDisplay instead).
    private var audioCutoff: Double?
    private var eof = false
    private var seekTarget: Double?       // accurate seek: hide frames / drop audio before this
    private var generation = 0
    private var wantsPlay = false
    private var _duration: Double = 0
    private var firstFrameSignaled = false
    private var observers: [NSObjectProtocol] = []
    private static let maxPending = 600

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
        view = LayerHostView(hosted: displayLayer)
        // The video layer joins the synchronizer in open(), or gets its own clock when display sync applies.
        audioReceiver = synchronizer.sampleBufferReceiver(adding: audioRenderer)
        // The video clock (display sync) is set explicitly from the audio clock; it must never wait for data.
        videoSync.delaysRateChangeUntilHasSufficientMediaData = false
        // Display sync may run the clock at ×1.001; plain resampling is cheapest and inaudible at that ratio.
        audioRenderer.audioTimePitchAlgorithm = .varispeed
    }

    var currentTime: Double { synchronizer.currentTime().seconds.finiteOrZero }
    var duration: Double { _duration }
    var isPlaying: Bool { wantsPlay }
    var volume: Float {
        get { audioRenderer.volume }
        set { audioRenderer.volume = newValue }
    }

    let cues = CueStore()
    private var _mediaInfo = MediaInfo()
    var mediaInfo: MediaInfo { _mediaInfo }

    func snapshotFrame(_ completion: @escaping (CVPixelBuffer?) -> Void) {
        completion(videoRenderer.displayedPixelBuffer())
    }

    /// Renderer's own counters (frames shown, dropped for missing their deadline, accumulated lateness).
    private var lastMetrics = "—"
    private func refreshMetrics(log: Bool = false) {
        videoRenderer.loadVideoPerformanceMetrics { [weak self] m in
            guard let m else { return }
            let avgDelay = m.totalNumberOfFrames > 0 ? m.totalAccumulatedFrameDelay / Double(m.totalNumberOfFrames) * 1000 : 0
            let str = String(format: "%d frames · %d dropped · %d corrupted · avg delay %.1f ms · optimized %d",
                             m.totalNumberOfFrames, m.numberOfDroppedFrames, m.numberOfCorruptedFrames, avgDelay, m.numberOfFramesDisplayedUsingOptimizedCompositing)
            DispatchQueue.main.async { self?.lastMetrics = str }
            if log { DispatchQueue.main.async { guard let self else { return }; let pb = self.videoRenderer.displayedPixelBuffer()
                let tf = pb.flatMap { CVBufferCopyAttachment($0, kCVImageBufferTransferFunctionKey, nil) as? String } ?? "-"
                if let a = self.audioSourceHTTP { let st = a.stats; NSLog("audio src: ahead %lld KB, downloading %d, %.0f KB/s, stalled %d, cached %lld/%lld KB", st.aheadBytes / 1024, st.downloading ? 1 : 0, st.bytesPerSecond / 1024, a.isStalled ? 1 : 0, st.cachedBytes / 1024, st.length / 1024) }
                NSLog("clock: rate %.3f timebase %.3f video clock %.3f wantsPlay %d buffering %d decoupled %d delays %d", self.synchronizer.rate, CMTimebaseGetRate(self.synchronizer.timebase), CMTimebaseGetRate(self.videoSync.timebase), self.wantsPlay ? 1 : 0, self.buffering == nil ? 0 : 1, self.decoupled ? 1 : 0, self.synchronizer.delaysRateChangeUntilHasSufficientMediaData ? 1 : 0)
                NSLog("metrics: %@ · lead %.2f s · audio lead %.2f s · frame %@ %@", str, self.lastVideoPTS - self.currentTime, self.lastAudioPTS - self.currentTime, pb.map { CVPixelBufferGetPixelFormatType($0).fourCCString } ?? "-", tf) } }
        }
    }
    private var metricsTimer: Timer?

    func statusRows() -> [MediaInfo.Row] {
        refreshMetrics()
        var rows: [MediaInfo.Row] = [("Display sync", displaySync?.summary ?? "off"), ("Renderer", lastMetrics), ("A/V read-ahead", String(format: "video %.1f s · audio %.1f s", max(0, lastVideoPTS - currentTime), max(0, lastAudioPTS - currentTime)))]
        if let s = source?.stats {
            let bps = s.length > 0 && _duration > 0 ? Double(s.length) / _duration : 0
            rows.append(("Buffered ahead", InfoFormat.bytes(s.aheadBytes) + (bps > 0 ? String(format: " (%.0f s)", Double(s.aheadBytes) / bps) : "")))
            rows.append(("Disk cache", InfoFormat.bytes(s.cachedBytes) + " of " + InfoFormat.bytes(s.length)))
            rows.append(("Download", s.downloading ? InfoFormat.bitrate(s.bytesPerSecond * 8) : "paused (buffer full)"))
        }
        return rows
    }
    private var source: CachedHTTPSource?
    private var _naturalSize = CGSize.zero
    private var _subtitleTracks: [SubtitleTrackInfo] = []
    var naturalSize: CGSize { _naturalSize }
    var subtitleTracks: [SubtitleTrackInfo] { _subtitleTracks }
    func makePiPController(sampleBufferDelegate: AVPictureInPictureSampleBufferPlaybackDelegate) -> AVPictureInPictureController? {
        AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: sampleBufferDelegate))
    }
    var bufferedFractions: [ClosedRange<Double>] { source?.bufferedFractions() ?? [] }
    func appendWarning(_ message: String) { warnings.append(EngineWarning(message: message)) }

    func selectSubtitle(_ id: Int?) {
        queue.async { [self] in demuxer?.selectSubtitle(id.map(Int32.init)) }
    }

    func open(_ url: URL) {
        let path = url.isFileURL ? url.path : url.absoluteString
        queue.async { [self] in
            do {
                var src: CachedHTTPSource?
                if let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
                    let st = Settings.shared
                    let s = try CachedHTTPSource(url: url, cacheDirectory: st.cacheDirectory)
                    s.timeout = st.networkTimeout
                    s.maxDiskBytes = Int64(st.maxCacheGB * 1_073_741_824)
                    // Reachable before the (blocking) open, so close() can cancel it and release its cache.
                    source = s
                    try s.open()
                    src = s
                    // Streams: our buffering monitor decides when there's enough data; AVFoundation's own guard
                    // can wait forever on a separate audio input with only a couple of seconds queued.
                    synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
                }
                // Live camera: frames arrive in real time, so the "sufficient data" guard would only add delay.
                if FFDemuxer.isRTSP(path) { synchronizer.delaysRateChangeUntilHasSufficientMediaData = false }
                let d = try FFDemuxer(url: path, source: src)
                if let src, d.duration > 0 {
                    // Read-ahead target = N minutes at the file's average bitrate.
                    let bps = d.bitRate > 0 ? Double(d.bitRate) / 8 : Double(src.length) / d.duration
                    src.readAheadBytes = Int64(bps * Settings.shared.bufferMinutes * 60)
                }
                // Separate audio input (YouTube's high-quality formats: video-only + audio-only files).
                if let au = separateAudioURL {
                    let st = Settings.shared
                    let s = try CachedHTTPSource(url: au, cacheDirectory: st.cacheDirectory)
                    s.timeout = st.networkTimeout
                    s.maxDiskBytes = Int64(st.maxCacheGB * 1_073_741_824)
                    audioSourceHTTP = s
                    try s.open()
                    let ad = try FFDemuxer(url: au.absoluteString, source: s)
                    if ad.duration > 0 { s.readAheadBytes = Int64(Double(s.length) / ad.duration * st.bufferMinutes * 60) }
                    audioDemuxer = ad
                }
                _naturalSize = d.naturalSize
                var info = d.mediaInfo()
                info.engine = "FFmpeg demux (libavformat) → AVSampleBuffer renderers" + (src != nil ? " · disk-cached HTTP" : "")
                info.file.insert((url.isFileURL ? "Path" : "URL", InfoFormat.safeURL(url)), at: 0)
                let size = src?.length ?? ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0)
                if size > 0 { info.file.insert(("Size", InfoFormat.bytes(size)), at: 1) }
                let infoCopy = info
                DispatchQueue.main.async { self._mediaInfo = infoCopy }
                _subtitleTracks = d.subtitleStreams
                demuxer = d
                _duration = d.duration
                let sdr = d.canToneMap && !Settings.shared.hdrEnabled
                sdrOut = sdr
                let hdr = d.videoFormat.map(FFDemuxer.isHDR) ?? false
                let ad = audioDemuxer ?? d
                let hdrName = d.hdrFormatName, decoding = d.videoDecoding, audioDec = ad.audioDecoding
                let tracks = audioDemuxer == nil ? d.audioStreams : [], chapters = d.chapters, audioIdx = Int(ad.audioIndex)
                let frame = d.frameRateInfo.map { (1 / $0.fps, $0.base) }
                DispatchQueue.main.async {
                    self.isHDRVideo = hdr || hdrName != nil
                    self.sdrMode = sdr; self.canToneMap = d.canToneMap
                    // HDR the app can't tone-map itself (Dolby Vision profile 5: the RPU is only applied on the
                    // way to the screen): the display layer tone-maps it instead.
                    self.layerToneMap = !d.canToneMap && hdrName != nil
                    if self.layerToneMap { self.applyLayerDynamicRange(Settings.shared.hdrEnabled) }
                    self.hdrFormat = hdrName; self.videoDecoding = decoding; self.audioDecoding = audioDec
                    self.audioTracks = tracks; self.chapters = chapters
                    self.selectedAudioTrack = audioIdx >= 0 ? audioIdx : nil
                    if let frame { self.frameDuration = frame.0; self.frameBase = frame.1 }
                }
                let w = d.warnings.map(EngineWarning.init)
                let n = d.notices
                let fr = d.frameRateInfo
                // Display sync needs video + audio (the audio clock is the master) and a clean refresh multiple.
                var decouple = false
                if let fr, d.videoIndex >= 0, ad.audioIndex >= 0, ProcessInfo.processInfo.environment["LP_NO_DISPLAY_SYNC"] == nil,
                   let sc = DisplaySync.scale(fps: fr.fps, refreshHz: DisplaySync.mainDisplayRefreshHz) {
                    timeScale = sc
                    playRate = Float(sc)
                    decouple = true
                } else if fr == nil, d.videoIndex >= 0, audioDemuxer != nil, ProcessInfo.processInfo.environment["LP_NO_DISPLAY_SYNC"] == nil {
                    // Separate audio input with no known frame rate (YouTube VP9/WebM): still give video its own clock
                    // slaved to the audio (no refresh-phase lock without a frame rate) — attached directly to the
                    // synchronizer, the two-input case never starts its clock.
                    decouple = true
                }
                DispatchQueue.main.async {
                    self.warnings = w; self.notices = n
                    if decouple {
                        self.videoReceiver = self.videoSync.sampleBufferReceiver(adding: self.videoRenderer)
                        self.decoupled = true
                        self.startDisplaySync(fps: fr?.fps ?? 0, base: fr?.base ?? 0)
                    } else {
                        self.videoReceiver = self.synchronizer.sampleBufferReceiver(adding: self.videoRenderer)
                    }
                    self.onEvent?(.ready)
                    self.startBufferMonitor()
                    if ProcessInfo.processInfo.environment["LP_VIDEO_METRICS"] != nil {
                        self.metricsTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.refreshMetrics(log: true) }
                    }
                    self.queue.async { if d.videoIndex >= 0 || ad.audioIndex >= 0 { self.startFeeding() } }
                }
                if d.videoIndex < 0 && ad.audioIndex < 0 {
                    DispatchQueue.main.async { self.onEvent?(.failed("No playable streams")) }
                    return
                }
                // Decode failures come back from the receiver's enqueue (see startVideoTask).
            } catch {
                DispatchQueue.main.async { self.onEvent?(.failed("\(error)")) }
            }
        }
    }

    // Rate changes go through the feed queue so they're ordered with seeks (a seek queued just before play()
    // must not end up restoring the old paused state).
    func play() {
        wantsPlay = true
        queue.async { [self] in
            guard wantsPlay else { return }
            synchronizer.setRate(playRate, time: synchronizer.currentTime())
        }
    }

    // MARK: Display sync (see DisplaySync)
    private var displaySync: DisplaySync?
    /// Audio clock speed s (×1.001 for 23.976 on 60 Hz). Set in open() before feeding starts, then constant.
    private var timeScale = 1.0
    private var playRate: Float = 1
    /// Decoupled mode: the video layer runs on its own timebase at exactly 1× host time, slaved to the audio
    /// clock as V = C/s + avOffset (AVSampleBufferDisplayLayer judders 2-2-2-4 on a timebase rate ≠ 1).
    /// That clock is a second synchronizer with only the video renderer on it (so it runs on host time): receivers
    /// exist only for renderers attached to a synchronizer.
    private let videoSync = AVSampleBufferRenderSynchronizer()
    private var decoupled = false
    private let clockLock = NSLock()
    private var avOffset = 0.0

    private func startDisplaySync(fps: Double, base: Double) {
        let hostClock = CMClockGetHostTimeClock()
        let ds = DisplaySync(view: view, fps: fps, base: base, scale: timeScale, measure: { [weak self] host in
            guard let self, CMTimebaseGetRate(self.synchronizer.timebase) != 0, CMTimebaseGetRate(self.videoSync.timebase) != 0 else { return nil }
            let h = CMTime(seconds: host, preferredTimescale: 1_000_000_000)
            let c = CMSyncConvertTime(h, from: hostClock, to: self.synchronizer.timebase)
            let v = CMSyncConvertTime(h, from: hostClock, to: self.videoSync.timebase)
            guard c.isValid, v.isValid else { return nil }
            return (c.seconds, v.seconds)
        }, setOffset: { [weak self] d in
            guard let self else { return }
            self.clockLock.lock(); self.avOffset = d; self.clockLock.unlock()
            self.syncVideoClock()
        })
        displaySync = ds
        // Follow every change of the audio clock (play, pause, seek, start after preroll, stalls).
        for name in [CMTimebase.effectiveRateChanged, CMTimebase.timeJumped] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: synchronizer.timebase, queue: nil) { [weak self] n in
                guard let self else { return }
                if ProcessInfo.processInfo.environment["LP_SYNC_DEBUG"] != nil { NSLog("displaysync: audio clock %@ rate %.4f", n.name.rawValue, CMTimebaseGetRate(self.synchronizer.timebase)) }
                self.syncVideoClock()
                DispatchQueue.main.async { self.displaySync?.resync() }
            })
        }
        syncVideoClock()
        ds.start()
    }

    /// Re-anchor the video clock to the audio clock now: V = C/s + avOffset, running at exactly 1× (or stopped).
    private func syncVideoClock() {
        guard decoupled else { return }
        clockLock.lock(); defer { clockLock.unlock() }
        let hostClock = CMClockGetHostTimeClock()
        let host = CMClockGetTime(hostClock)
        let c = CMSyncConvertTime(host, from: hostClock, to: synchronizer.timebase)
        guard c.isValid else { return }
        let v = CMTime(seconds: c.seconds / timeScale + avOffset, preferredTimescale: 1_000_000_000)
        if CMTimebaseGetRate(synchronizer.timebase) == 0 {
            videoSync.setRate(0, time: v)
        } else {
            videoSync.setRate(1, time: v, atHostTime: host)
        }
    }

    /// Content timestamps → video-clock timestamps (decoupled mode with s ≠ 1).
    private func scaledForVideoClock(_ sb: CMSampleBuffer) -> CMSampleBuffer {
        let s = timeScale
        let pts = sb.presentationTimeStamp, dts = sb.decodeTimeStamp, dur = sb.duration
        var timing = CMSampleTimingInfo(
            duration: dur.isValid ? CMTime(seconds: dur.seconds / s, preferredTimescale: 1_000_000_000) : .invalid,
            presentationTimeStamp: CMTime(seconds: pts.seconds / s, preferredTimescale: 1_000_000_000),
            decodeTimeStamp: dts.isValid ? CMTime(seconds: dts.seconds / s, preferredTimescale: 1_000_000_000) : .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out)
        guard let out else { return sb }
        // Attachments (NotSync, DoNotDisplay) live in the sample attachments array, copied with the buffer.
        if let src = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
           let dst = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true) as? [NSMutableDictionary],
           let a = src.first, let b = dst.first, b.count == 0 {
            b.addEntries(from: a as! [AnyHashable: Any])
        }
        return out
    }

    // MARK: HDR on/off
    // HDR content is decoded in-app in its own format; with HDR off each frame is tone-mapped to SDR on its way to
    // the renderer (HWVideoDecoder.sdrCopy). Switching therefore only changes how the next frames are converted —
    // no seek, no pause. The change is a cross-fade: an overlay layer on top keeps playing the old look, in step
    // with the video, while the video underneath switches; then the overlay fades out.
    private var sdrOut = false                 // feed queue: tone-map frames to SDR
    private var fade: HDRFade?                 // feed queue: the overlay also gets frames (in the old look)
    private var sdrMode = false                // main: the current setting
    private var canToneMap = false
    private var layerToneMap = false           // main: HDR off is done by the display layer (see open)

    private var layerDynamicRangeDefaults: [ObjectIdentifier: CALayer.DynamicRange] = [:]

    /// HDR off: standard dynamic range on the display layer and the sublayers it draws the video in (the setting
    /// only affects the layer it's set on; the display layer itself defaults to high). HDR on: their own defaults.
    private func applyLayerDynamicRange(_ hdr: Bool) {
        func walk(_ l: CALayer) {
            let id = ObjectIdentifier(l)
            if layerDynamicRangeDefaults[id] == nil { layerDynamicRangeDefaults[id] = l.preferredDynamicRange }
            l.preferredDynamicRange = hdr ? layerDynamicRangeDefaults[id]! : .standard
            l.sublayers?.forEach(walk)
        }
        walk(displayLayer)
    }
    private var fadeMain: HDRFade?             // main
    private static let fadeDuration = 0.4

    private final class HDRFade {
        let view: NSView, layer: AVSampleBufferDisplayLayer
        /// The overlay is attached to the same synchronizer as the video (so it follows the same clock).
        let sync: AVSampleBufferRenderSynchronizer, receiver: AVSampleBufferVideoRenderer.Receiver
        let oldSDR: Bool, newSDR: Bool
        let started = Date()
        var firstPTS: Double?                  // main: first frame the overlay got
        var shownAt: Double?                   // main: clock time the overlay was made visible
        var switchRequested = false            // main
        var switchPTS: Double?                 // main: first frame the video got in the new look
        var fading = false                     // main
        init(view: NSView, layer: AVSampleBufferDisplayLayer, sync: AVSampleBufferRenderSynchronizer, oldSDR: Bool, newSDR: Bool) {
            self.view = view; self.layer = layer; self.sync = sync; self.oldSDR = oldSDR; self.newSDR = newSDR
            receiver = sync.sampleBufferReceiver(adding: layer.sampleBufferRenderer)
        }
        /// Feed queue / main: empty the overlay and take it off the clock.
        func detach() {
            let r = receiver, sync = sync
            Task.detached {
                await r.flush(removingDisplayedImage: true)
                _ = await sync.removeReceiver(r, at: sync.currentTime())
            }
        }
    }

    func setHDR(_ on: Bool) {
        if Self.fadeDebug { NSLog("setHDR %d canToneMap %d sdrMode %d playing %d", on ? 1 : 0, canToneMap ? 1 : 0, sdrMode ? 1 : 0, wantsPlay ? 1 : 0) }
        if layerToneMap { applyLayerDynamicRange(on); return }
        guard canToneMap, sdrMode == on else { return }
        let newSDR = !on, oldSDR = sdrMode
        endFade()
        sdrMode = newSDR
        let playing = wantsPlay && synchronizer.rate != 0 && hasShownFirstFrame
        guard let f = makeFadeOverlay(oldSDR: oldSDR, newSDR: newSDR) else {
            queue.async { [self] in sdrOut = newSDR }
            if !playing { reshowCurrentFrame() }
            return
        }
        if playing {
            // The overlay starts getting the old look from the next decoded frame on; the video switches once the
            // overlay is showing those frames (see pollFade).
            f.view.alphaValue = 0
            fadeMain = f
            queue.async { [self] in fade = f }
            pollFade(f)
        } else {
            // Paused: the overlay holds the frame on screen; the video underneath re-shows it in the new look,
            // then the overlay fades out.
            guard let pb = videoRenderer.displayedPixelBuffer(), let still = Self.stillSample(pb) else {
                f.view.removeFromSuperview(); f.detach(); queue.async { [self] in sdrOut = newSDR }; reshowCurrentFrame(); return
            }
            let res = f.receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: still))
            if Self.fadeDebug { NSLog("fade: still frame → overlay: %@", "\(res)"); DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { NSLog("fade: overlay shows a frame: %d", f.layer.sampleBufferRenderer.displayedPixelBuffer() != nil ? 1 : 0) } }
            queue.async { [self] in sdrOut = newSDR }
            let gen = reshowCurrentFrame()
            fadeMain = f
            f.switchRequested = true
            stillFadeGen = gen
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.startFadeOut(f) }   // never stuck
        }
    }

    /// Paused: an accurate seek to the frame on screen re-decodes it in the current look. Returns the seek's generation.
    @discardableResult private func reshowCurrentFrame() -> Int {
        performSeek(max(0, currentFrameStart() + 1e-4), accurate: true, forward: false, scrub: false, keepFade: true)
    }

    /// Main: start time of the frame on screen (on the stream's frame grid).
    private func currentFrameStart() -> Double {
        let fd = frameDuration
        return frameBase + ((currentTime - frameBase) / fd + 1e-3).rounded(.down) * fd
    }
    private var stillFadeGen: Int?

    /// The overlay: a second display layer in its own view on top (a plain layer above the video layer isn't
    /// drawn over HDR video), same placement and colour filters as the video, following the video's clock.
    private func makeFadeOverlay(oldSDR: Bool, newSDR: Bool) -> HDRFade? {
        guard let host = view as? LayerHostView else { return nil }
        let l = AVSampleBufferDisplayLayer()
        l.videoGravity = displayLayer.videoGravity
        l.filters = displayLayer.filters
        let v = PassThroughView(frame: host.bounds)
        v.wantsLayer = true
        v.autoresizingMask = [.width, .height]
        CATransaction.begin(); CATransaction.setDisableActions(true)
        l.frame = displayLayer.frame                         // same placement (black-bar crop)
        v.layer?.addSublayer(l)
        CATransaction.commit()
        host.addSubview(v)
        return HDRFade(view: v, layer: l, sync: decoupled ? videoSync : synchronizer, oldSDR: oldSDR, newSDR: newSDR)
    }

    private static func stillSample(_ pb: CVPixelBuffer) -> CMSampleBuffer? {
        var fd: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &fd)
        guard let fd else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb)
        sb?.setAttachment(kCMSampleAttachmentKey_DisplayImmediately, true)
        return sb
    }

    static let fadeDebug = ProcessInfo.processInfo.environment["LP_FADE_DEBUG"] != nil
    /// Playing: overlay shows the old look → switch the video → fade the overlay out. Checked every 20 ms.
    private func pollFade(_ f: HDRFade) {
        guard fadeMain === f, !f.fading else { return }
        // Waiting on the clock (paused meanwhile, a stall): give up after a while and just switch.
        if Date().timeIntervalSince(f.started) > 8 { endFade(); return }
        let now = currentTime
        // A display layer shows the first frame it gets straight away, ahead of its time: keep the overlay invisible
        // until the clock reaches that frame (it shows the same picture as the video until the switch).
        if f.shownAt == nil, let p = f.firstPTS, now >= p + 0.01 { f.view.alphaValue = 1; f.shownAt = now }
        if !f.switchRequested, let s = f.shownAt, now >= s + 0.04 {
            f.switchRequested = true
            queue.async { [self] in if fade === f { sdrOut = f.newSDR } }
        }
        if let p = f.switchPTS, now >= p + 0.03 { startFadeOut(f); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.pollFade(f) }
    }

    private func startFadeOut(_ f: HDRFade) {
        guard fadeMain === f, !f.fading else { return }
        f.fading = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.fadeDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            f.view.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.fadeMain === f else { return }
            self.endFade()
        })
    }

    /// Ends the transition now: overlay gone, frames in the new look from here on.
    private func endFade() {
        guard let f = fadeMain else { return }
        if Self.fadeDebug { NSLog("fade end at %.3f (fading %d)", currentTime, f.fading ? 1 : 0) }
        fadeMain = nil
        stillFadeGen = nil
        f.view.removeFromSuperview()
        queue.async { [self] in
            if fade === f { fade = nil }
            sdrOut = f.newSDR
            f.detach()
        }
    }

    /// Feed queue: a video frame (decoded, in its own format) about to be enqueued at `pts`. Returns the version
    /// for the video layer; during a transition the overlay gets one in the old look.
    private func present(_ sb: CMSampleBuffer, pts: Double, hidden: Bool) -> CMSampleBuffer {
        guard canConvert, !hidden else { return sb }
        let hw = demuxer?.hwVideo
        func look(_ sdr: Bool) -> CMSampleBuffer? { sdr ? hw?.sdrCopy(sb) : Self.copy(sb) }
        if let f = fade, let old = look(f.oldSDR) {
            _ = f.receiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: decoupled && timeScale != 1 ? scaledForVideoClock(old) : old))
            let switched = sdrOut == f.newSDR && f.oldSDR != f.newSDR
            DispatchQueue.main.async { [weak self] in
                guard let self, self.fadeMain === f else { return }
                if f.firstPTS == nil { f.firstPTS = pts }
                if switched, f.switchPTS == nil { f.switchPTS = pts }
            }
        }
        return sdrOut ? (hw?.sdrCopy(sb) ?? sb) : sb
    }
    private var canConvert: Bool { demuxer?.hwVideo != nil && (sdrOut || fade != nil) }

    private static func copy(_ sb: CMSampleBuffer) -> CMSampleBuffer? {
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopy(allocator: nil, sampleBuffer: sb, sampleBufferOut: &out)
        return out
    }

    private(set) var isHDRVideo = false
    private(set) var hdrFormat: String?
    private(set) var videoDecoding: VideoDecodingInfo?
    private(set) var audioDecoding: (codec: String, decoder: String)?

    // MARK: Buffering (network streams)
    // When the demuxer blocks waiting for the network the renderers run dry while the clock keeps going, so frames
    // arrive late and get dropped. Like mpv's cache-pause: hold the clock while the reader is starved and resume once
    // a few seconds of data are buffered ahead (or the download is complete). Checked 4×/s on the main thread.
    private(set) var buffering: (progress: Double, bytesPerSecond: Double)?
    private var bufferTimer: Timer?
    private var hasShownFirstFrame = false
    private static let resumeAfterSeconds = 3.0

    private func startBufferMonitor() {
        guard source != nil, bufferTimer == nil else { return }
        bufferTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkBuffering() }
    }

    private func checkBuffering() {
        guard let source else { return }
        // Each input (the file, plus YouTube's separate audio file) must have ~3 s buffered ahead of its reader.
        func state(_ src: CachedHTTPSource) -> (complete: Bool, ahead: Int64, need: Int64, stalled: Bool, bps: Double) {
            let st = src.stats
            let rate = st.length > 0 && _duration > 0 ? Double(st.length) / _duration : 0
            return (st.length > 0 && st.cachedBytes >= st.length, st.aheadBytes, max(Int64(rate * Self.resumeAfterSeconds), 256 << 10), src.isStalled, st.bytesPerSecond)
        }
        var inputs = [state(source)]
        if let a = audioSourceHTTP { inputs.append(state(a)) }
        let complete = inputs.allSatisfy(\.complete)
        let stalled = inputs.contains(where: \.stalled)
        let ready = inputs.allSatisfy { $0.complete || $0.ahead >= $0.need }
        if buffering == nil {
            // Starving while playing, or a stream starting up: hold the clock and show progress.
            guard !complete, stalled || !hasShownFirstFrame, wantsPlay || !hasShownFirstFrame else { return }
            synchronizer.setRate(0, time: synchronizer.currentTime())
        }
        let progress = inputs.map { $0.complete ? 1 : min(1, Double($0.ahead) / Double($0.need)) }.min() ?? 0
        if ProcessInfo.processInfo.environment["LP_BUFFER_DEBUG"] != nil { NSLog("buffer: stalled=%d progress=%.2f state=%@", stalled ? 1 : 0, progress, buffering == nil ? "play" : "buffering") }
        if complete || (!stalled && ready && hasShownFirstFrame) {
            if buffering != nil, wantsPlay {
                synchronizer.setRate(playRate, time: synchronizer.currentTime())
                // Audio reading may have paused at its lead limit while the clock was held; restart it, since only
                // video feeding would otherwise wake it (and video waits for the clock).
                queue.async { [self] in if audioThrottled { wakeAudio() } }
            }
            buffering = nil
        } else {
            buffering = (progress, inputs.reduce(0) { $0 + $1.bps })
            // A seek or play() meanwhile restarts the clock; keep it held until enough is buffered.
            if synchronizer.rate != 0 { synchronizer.setRate(0, time: synchronizer.currentTime()) }
        }
    }

    private(set) var audioTracks: [AudioTrackInfo] = []
    private(set) var selectedAudioTrack: Int?
    private(set) var chapters: [ChapterInfo] = []
    private var frameDuration = 1.0 / 30, frameBase = 0.0

    func selectAudioTrack(_ id: Int) {
        guard id != selectedAudioTrack else { return }
        let t = currentTime
        queue.async { [self] in
            guard let demuxer, demuxer.selectAudio(Int32(id)) else { return }
            DispatchQueue.main.async {
                self.selectedAudioTrack = id
                self.seek(to: t, accurate: true)       // refill both renderers from here with the new track
            }
        }
    }

    /// Frame step (paused): forward moves the clock to the next frame (already decoded ahead); backward is a
    /// frame-accurate seek to the previous frame.
    func stepFrame(forward: Bool) {
        pause()
        let fd = frameDuration
        let cur = frameBase + ((currentTime - frameBase) / fd + 1e-3).rounded(.down) * fd
        if forward {
            let next = cur + fd
            queue.async { [self] in
                synchronizer.setRate(0, time: CMTime(seconds: next + 1e-4, preferredTimescale: 1_000_000))
            }
        } else {
            seek(to: max(0, cur - fd + 1e-4), accurate: true)
        }
    }

    func pause() {
        wantsPlay = false
        queue.async { [self] in
            guard !wantsPlay else { return }
            synchronizer.rate = 0
        }
    }

    func seek(to seconds: Double, accurate: Bool) {
        pendingScrub = nil
        scrubEnd?.cancel(); scrubEnd = nil
        performSeek(seconds, accurate: accurate, forward: false, scrub: false)
    }

    // Held-arrow scrubbing (like mpv/IINA): keyframe seeks, each one shown before the next starts. Requests
    // that arrive meanwhile collapse into the latest target. Main thread.
    private var scrubInFlight: Int?            // generation of the seek being waited on
    private var pendingScrub: (Double, Bool)?
    private var seekGenerationRequested = 0
    private static let seekDebug = ProcessInfo.processInfo.environment["LP_SEEK_DEBUG"] != nil
    private var seekStarted = Date()

    func scrub(to seconds: Double, forward: Bool) {
        scrubEnd?.cancel(); scrubEnd = nil
        if scrubInFlight != nil { pendingScrub = (seconds, forward); return }
        let gen = performSeek(seconds, accurate: false, forward: forward, scrub: true)
        scrubInFlight = gen
        // Safety net (end of file, decode error): don't wait forever for a frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.seekShown(gen) }
    }

    /// First frame of seek `gen` was handed to the renderer.
    private func seekShown(_ gen: Int) {
        guard scrubInFlight == gen else { return }
        if Self.seekDebug { NSLog("seek: frame after %.0f ms", Date().timeIntervalSince(seekStarted) * 1000) }
        scrubInFlight = nil
        if let (t, f) = pendingScrub { pendingScrub = nil; scrub(to: t, forward: f); return }
        // No more jumps queued: resume normal playback from the frame on screen shortly after the key stops.
        let end = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scrubEnd = nil
            self.queue.async {
                guard self.scrubHold, gen == self.generation else { return }
                self.scrubHold = false
                self.synchronizer.setRate(self.wantsPlay ? self.playRate : 0, time: self.synchronizer.currentTime())
                self.startFeeding()
            }
        }
        scrubEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: end)
    }
    private var scrubEnd: DispatchWorkItem?

    /// Paused HDR switch: the frame in the new look is in the video layer; fade the held frame away.
    private func stillFadeShown(_ gen: Int) {
        guard let f = fadeMain, stillFadeGen == gen else { return }
        stillFadeGen = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.startFadeOut(f) }
    }
    /// Feed queue: while scrubbing, only the landed keyframe is decoded and shown; clock and audio stay paused,
    /// so the next jump has almost nothing to flush.
    private var scrubHold = false

    @discardableResult
    private func performSeek(_ seconds: Double, accurate: Bool, forward: Bool, scrub: Bool, keepFade: Bool = false) -> Int {
        if !keepFade { endFade() }             // a seek refills everything in the new look anyway
        let target = max(0, min(seconds, _duration > 0 ? _duration - 0.5 : seconds))
        seekGenerationRequested += 1
        let gen = seekGenerationRequested
        seekStarted = Date()
        queue.async { [self] in
            guard let demuxer else { return }
            generation = gen
            let playing = wantsPlay
            synchronizer.setRate(0, time: CMTime(seconds: target, preferredTimescale: 90000))
            stopFeeding()
            freePending()
            eof = false
            demuxer.seek(to: target, forward: forward && !accurate)
            audioDemuxer?.seek(to: target)
            audioEOF = false
            seekTarget = accurate ? target : nil
            audioCutoff = accurate ? target : nil
            firstFrameSignaled = false
            // Keyframe seek: start the clock at the keyframe actually landed on, so it shows immediately.
            var start = target
            if !accurate, hasVideo, let first = next(video: true) {
                if first.presentationTimeStamp.isValid { start = first.presentationTimeStamp.seconds }
                videoPending.insert(first, at: 0)
            }
            scrubHold = scrub
            let rate = playing && !scrub ? playRate : 0
            synchronizer.setRate(rate, time: CMTime(seconds: start, preferredTimescale: 90000))
            startFeeding()
        }
        displaySync?.resync()
        return gen
    }

    func close() {
        endFade()
        metricsTimer?.invalidate()
        bufferTimer?.invalidate()
        displaySync?.stop()
        demuxer?.interrupt()
        audioDemuxer?.interrupt()
        source?.close()
        audioSourceHTTP?.close()
        queue.sync {
            generation += 1                     // anything still queued for the feed tasks ends them
            stopFeeding()
            synchronizer.rate = 0
            if let r = videoReceiver { Task.detached { await r.flush(removingDisplayedImage: true) } }
            freePending()
            demuxer = nil
            audioDemuxer = nil
        }
        // An open() that was still running has finished now (same serial queue): close whatever it created too.
        source?.close()
        audioSourceHTTP?.close()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    deinit {
        source?.close()
        audioSourceHTTP?.close()
    }

    func diagnostics() -> [String: String] {
        var d: [String: String] = ["video": demuxer?.videoCodecName ?? "-", "audio": demuxer?.audioCodecName ?? "-"]
        let now = currentTime
        d["lead"] = String(format: "v%.1f a%.1f pend v%d a%d", lastVideoPTS - now, lastAudioPTS - now, videoPending.count, audioPending.count)
        if let sw = demuxer?.swVideo { d["videoDecoder"] = "software:" + sw.decoderName }
        if demuxer?.swAudio != nil { d["audioDecoder"] = "software" }
        if let fd = demuxer?.videoFormat {
            d["hwDecodeSupported"] = String(VTIsHardwareDecodeSupported(CMFormatDescriptionGetMediaSubType(fd)))
        }
        return d
    }

    // MARK: Feeding

    /// Audio may run at most this far ahead of the newest enqueued video frame. AVSampleBufferAudioRenderer
    /// would otherwise pull ~2.5 s ahead and force a matching stash of (large) video packets.
    private static let audioLeadOverVideo = 0.25

    /// What a feed task does next: enqueue this sample (and stop after it if `last`), try again shortly (input not
    /// there yet), wait for wakeAudio (audio only), stop at the end of the stream (and listen for the renderer's
    /// events from then on), or just stop (seek, scrub hold, refill, close).
    private enum Feed { case sample(CMSampleBuffer, last: Bool), retry(after: Double), wait, finished, end }

    /// Feed queue. Starts a task per renderer for the current generation. Each one first waits for the previous
    /// generation's task to finish and flushes once more, so a sample that task had already demuxed can't land
    /// after the seek's flush.
    private func startFeeding() {
        let gen = generation
        audioThrottled = false
        if hasVideo, let r = videoReceiver { startVideoTask(r, gen) }
        if (audioDemuxer ?? demuxer)?.audioIndex ?? -1 >= 0 { startAudioTask(gen) }
    }

    /// Feed queue: ends both tasks (a pending enqueue returns at the flush) and empties the renderers.
    private func stopFeeding() {
        videoTask?.cancel(); audioTask?.cancel()
        videoEvents?.cancel(); audioEvents?.cancel(); videoEvents = nil; audioEvents = nil
        wakeAudio()
        videoReceiver?.flush()
        audioReceiver.flush()
    }

    /// Runs `body` on the feed queue (where all demux/decode state lives) and returns its result.
    private static func onQueue<T>(_ q: DispatchQueue, _ body: @escaping () -> T) async -> T {
        await withCheckedContinuation { c in q.async { c.resume(returning: body()) } }
    }
    private static func runOnQueue(_ q: DispatchQueue, _ body: @escaping () -> Void) { q.async(execute: body) }

    private func startVideoTask(_ r: AVSampleBufferVideoRenderer.Receiver, _ gen: Int) {
        let prev = videoTask, q = queue
        videoTask = Task.detached(priority: .userInitiated) { [weak self] in
            if let prev { await prev.value; r.flush() }
            while !Task.isCancelled {
                let feed = await Self.onQueue(q) { self?.produceVideo(gen) ?? .end }
                switch feed {
                case .end, .wait: return
                case .finished:
                    // Nothing more to enqueue: decode failures of the last frames now arrive as rendering events.
                    let events = Task.detached { [weak self] in
                        for await event in r.renderingEventsAfterFinishedEnqueuing {
                            if Task.isCancelled { break }
                            switch event {
                            case .didFailToDecode(let errors): self?.reportVideoFailure(errors.first)
                            case .requiresFlushToResumeDecoding(let e), .failed(let e): self?.reportVideoFailure(e)
                            @unknown default: break
                            }
                        }
                        if SampleBufferEngine.eventsDebug { NSLog("events: video listener ended") }
                    }
                    Self.runOnQueue(q) { if let self, gen == self.generation { self.videoEvents = events; if Self.eventsDebug { NSLog("events: video listener started at %.2f", self.synchronizer.currentTime().seconds) } } else { events.cancel() } }
                    return
                case .retry(let t): try? await Task.sleep(for: .seconds(t))
                case .sample(let sb, let last):
                    let result: AVSampleBufferVideoRenderer.Receiver.EnqueueResult
                    do { result = try await r.enqueue(CMReadySampleBuffer(unsafeBuffer: sb)) } catch { return }   // cancelled
                    switch result {
                    case .enqueued, .cancelledDueToFlush: break
                    case .enqueuedWithDecodeFailures(let errors): self?.reportVideoFailure(errors.first)
                    case .cancelledDueToFlushRequiredToResume(let e), .cancelledDueToError(let e): self?.reportVideoFailure(e); return
                    @unknown default: break
                    }
                    if last { return }
                }
            }
        }
    }

    private func reportVideoFailure(_ error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.videoFailed else { return }
            self.videoFailed = true
            self.onEvent?(.failed("video decode failed: \(String(describing: error))"))
        }
    }

    private func startAudioTask(_ gen: Int) {
        audioGeneration += 1
        let prev = audioTask, q = queue, r = audioReceiver, agen = audioGeneration
        audioTask = Task.detached(priority: .userInitiated) { [weak self] in
            if let prev { await prev.value; r.flush() }
            while !Task.isCancelled {
                let feed = await Self.onQueue(q) { self?.produceAudio(gen, agen) ?? .end }
                switch feed {
                case .end: return
                case .finished:
                    // The tail is still playing, but with nothing left to enqueue a flush suggestion can't come back as an
                    // EnqueueResult any more; it comes as a rendering event.
                    let events = Task.detached { [weak self] in
                        for await event in r.renderingEventsAfterFinishedEnqueuing {
                            if Task.isCancelled { break }
                            switch event {
                            case .wasFlushedAutomatically(let t): self?.audioNeedsRefill(String(format: "flushed automatically at %.2f s", t.seconds))
                            case .outputConfigurationChanged: self?.audioNeedsRefill("output configuration changed")
                            case .failed(let e): NSLog("audio renderer failed: %@", "\(e)")
                            @unknown default: break
                            }
                        }
                        if SampleBufferEngine.eventsDebug { NSLog("events: audio listener ended") }
                    }
                    Self.runOnQueue(q) { if let self, agen == self.audioGeneration { self.audioEvents = events; if Self.eventsDebug { NSLog("events: audio listener started at %.2f", self.synchronizer.currentTime().seconds) } } else { events.cancel() } }
                    return
                case .retry(let t): try? await Task.sleep(for: .seconds(t))
                case .wait:
                    // Parked on the feed queue until video catches up (resumeAudioIfThrottled) or the task is stopped.
                    let _: Void = await withCheckedContinuation { c in
                        Self.runOnQueue(q) { if let self { self.parkAudio(c, agen) } else { c.resume() } }
                    }
                case .sample(let sb, _):
                    let result: AVSampleBufferAudioRenderer.Receiver.EnqueueResult
                    do { result = try await r.enqueue(CMReadySampleBuffer(unsafeBuffer: sb)) } catch { return }
                    switch result {
                    case .enqueued, .cancelledDueToFlush: break
                    case .enqueuedWithSuggestedFlush(let reasons): self?.audioNeedsRefill(reasons.map(Self.describe).joined(separator: ", "))
                    case .cancelledDueToError(let e): NSLog("audio renderer failed: %@", "\(e)"); return
                    @unknown default: break
                    }
                }
            }
        }
    }

    /// Feed queue: parks the audio task until wakeAudio (unless it was already woken, or the task was replaced).
    private func parkAudio(_ c: CheckedContinuation<Void, Never>, _ agen: Int) {
        if audioThrottled, agen == audioGeneration, audioWake == nil { audioWake = c } else { c.resume() }
    }

    static let eventsDebug = ProcessInfo.processInfo.environment["LP_EVENTS_DEBUG"] != nil
    private static func describe(_ r: AVSampleBufferAudioRenderer.Receiver.SuggestedFlushReason) -> String {
        switch r {
        case .wasFlushedAutomatically(let t): return String(format: "flushed automatically at %.2f s", t.seconds)
        case .outputConfigurationChanged: return "output configuration changed"
        @unknown default: return "\(r)"
        }
    }

    // MARK: Audio refill
    // The audio renderer drops what it has queued when playback moves to another output (headphones, AirPlay), and
    // asks for a flush when the output's configuration no longer fits the stream. Either way the clock keeps going
    // and the renderer needs audio from the playhead again (AVSampleBufferAudioRenderer's documented recipe), not the
    // ~1 s that sits after it. Audio interleaved with video can only be re-read by seeking the demuxer, so that's an
    // accurate seek to the frame on screen (as for switching audio tracks): a short hitch instead of a second of
    // silence. A separate audio input re-seeks just its own demuxer while video plays on.

    /// Any thread.
    private func audioNeedsRefill(_ why: String) {
        DispatchQueue.main.async { [weak self] in self?.refillAudio(why) }
    }

    /// Main.
    private func refillAudio(_ why: String) {
        // One refill per burst (a route change can report several reasons); a scrub refills everything anyway.
        guard !audioRefillPending, scrubInFlight == nil, demuxer != nil else { return }
        audioRefillPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.audioRefillPending = false }
        NSLog("audio: %@ → refilling from the playhead", why)
        if audioDemuxer != nil {
            let t = currentTime
            queue.async { [self] in refillSeparateAudio(from: t) }
        } else {
            performSeek(currentFrameStart() + 1e-4, accurate: true, forward: false, scrub: false)
        }
    }

    /// Feed queue: restarts the separate audio input at `t` (the clock and video carry on).
    private func refillSeparateAudio(from t: Double) {
        guard let ad = audioDemuxer, !scrubHold else { return }
        audioTask?.cancel(); audioEvents?.cancel(); audioEvents = nil
        wakeAudio()
        audioReceiver.flush()
        decodedAudio.removeAll(); audioDrained = false; audioNext = nil
        ad.seek(to: t)
        audioEOF = false
        audioCutoff = t
        lastAudioPTS = t
        startAudioTask(generation)
    }

    /// Feed queue: lets a parked audio task go on.
    private func wakeAudio() {
        audioThrottled = false
        audioWake?.resume()
        audioWake = nil
    }

    private var hasVideo: Bool { (demuxer?.videoIndex ?? -1) >= 0 }

    /// Feed queue: content PTS of the shown frames handed to the video renderer that aren't due yet.
    private var queuedVideoPTS: [Double] = []
    /// How many shown frames may wait in the video renderer ahead of the clock. The receiver keeps more memory per
    /// queued frame than the old isReadyForMoreMediaData path did, and its enqueue(_:) suspends *after* we've decoded
    /// the frame (taking frames in pairs), so left to itself it costs 1–2 extra decoded frames (≈ +15–25 MB at 4K
    /// HDR, +3–5 MB at 1080p, measured in VTDecoderXPCService). Measured: 3 matches the old footprint; 4 is +15 MB
    /// at 4K; the renderer's own drop counters and on-screen cadence are the same at 3, 5 and the old code (60 fps
    /// and 4K HDR clips). Frames are decoded only when there's room, so the task rarely holds one while it waits.
    private static let maxQueuedVideoFrames = 3

    /// Feed queue: the next video sample for generation `gen`, ready to enqueue.
    private func produceVideo(_ gen: Int) -> Feed {
        guard gen == generation else { return .end }
        let now = synchronizer.currentTime().seconds
        queuedVideoPTS.removeAll { $0 <= now }
        if queuedVideoPTS.count >= Self.maxQueuedVideoFrames, let first = queuedVideoPTS.min() {
            // Come back when the next queued frame is due (paused: poll, the clock may restart any time).
            let rate = Double(synchronizer.rate)
            return .retry(after: rate > 0 ? min(max((first - now) / rate, 0.002), 0.05) : 0.025)
        }
        guard let sb = nextVideo() else {
            if eof { resumeAudioIfThrottled(gen); checkEnded(gen); return .finished }
            return .retry(after: 0.01)
        }
        let pts = sb.presentationTimeStamp.seconds
        // Kept until the next seek: reordered B-frames after the target can still precede it.
        let hide = seekTarget.map { pts + 0.001 < $0 } ?? false
        if hide { sb.setAttachment(kCMSampleAttachmentKey_DoNotDisplay, true) }
        lastVideoPTS = max(lastVideoPTS, pts)
        if !hide, pts.isFinite { queuedVideoPTS.append(pts) }
        if Self.videoDebug { debugVideo(sb) }
        let shown = present(sb, pts: pts, hidden: hide)
        let out = decoupled && timeScale != 1 ? scaledForVideoClock(shown) : shown
        if !firstFrameSignaled && !hide {
            firstFrameSignaled = true
            DispatchQueue.main.async { self.seekShown(gen); self.stillFadeShown(gen) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { self.onEvent?(.firstFrame) }
            DispatchQueue.main.async { self.hasShownFirstFrame = true; if self.layerToneMap { self.applyLayerDynamicRange(Settings.shared.hdrEnabled) } }
            if scrubHold { return .sample(out, last: true) }
        }
        resumeAudioIfThrottled(gen)
        return .sample(out, last: false)
    }

    /// Sample-accurate audio clock. Container timestamps are rounded (Matroska: 1 ms), so consecutive
    /// audio buffers would otherwise start up to ±1.7 ms off where the previous one ended, and the renderer
    /// honours that literally (tiny gaps/overlaps = crackle/stutter). We chain buffers back-to-back and only
    /// resync to the container clock on a real discontinuity (seek, gap > 100 ms).
    private var audioNext: CMTime?

    private func continuousAudio(_ sb: CMSampleBuffer) -> CMSampleBuffer {
        guard let asbd = sb.formatDescription.flatMap({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }),
              asbd.mSampleRate > 0 else { return sb }
        let rate = CMTimeScale(asbd.mSampleRate.rounded())
        let isPCM = asbd.mFormatID == kAudioFormatLinearPCM
        let perPacket = Int64(isPCM ? 1 : asbd.mFramesPerPacket)
        guard perPacket > 0 else { audioNext = nil; return sb }   // variable-size packets: keep container timing
        let frames = Int64(CMSampleBufferGetNumSamples(sb)) * perPacket
        let pts = sb.presentationTimeStamp.convertScale(rate, method: .roundHalfAwayFromZero)
        var start = pts
        if ProcessInfo.processInfo.environment["LP_NO_AUDIO_RETIME"] != nil { return sb }
        if let next = audioNext, abs((pts - next).seconds) < 0.1 { start = next } else if audioNext != nil { dbgResyncs += 1 }
        dbgDrift = max(dbgDrift, abs((start - pts).seconds) * 1000)
        audioNext = start + CMTime(value: frames, timescale: rate)
        guard start != sb.presentationTimeStamp else { return sb }
        var timing = CMSampleTimingInfo(duration: CMTime(value: perPacket, timescale: rate), presentationTimeStamp: start, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &out)
        return out ?? sb
    }

    static let videoDebug = ProcessInfo.processInfo.environment["LP_VIDEO_DEBUG"] != nil
    private var vdbg: (n: Int, offGrid: Int, nonMono: Int, lastDTS: CMTime, maxErr: Double) = (0, 0, 0, .invalid, 0)
    private func debugVideo(_ sb: CMSampleBuffer) {
        let pts = sb.presentationTimeStamp, dts = sb.decodeTimeStamp, d = sb.duration
        if d.isValid, d.seconds > 0 {
            let idx = (pts.seconds / d.seconds).rounded()
            let err = abs(pts.seconds - idx * d.seconds) * 1000
            vdbg.maxErr = max(vdbg.maxErr, err)
            if err > 0.001 { vdbg.offGrid += 1 }   // (assumes the stream starts at 0)
        }
        if dts.isValid, vdbg.lastDTS.isValid, dts < vdbg.lastDTS { vdbg.nonMono += 1 }
        if dts.isValid { vdbg.lastDTS = dts }
        vdbg.n += 1
        if vdbg.n == 300 {
            print(String(format: "VIDEODBG 300 frames: off-grid %d (max err %.3f ms), non-monotonic DTS %d, frame %.4f ms", vdbg.offGrid, vdbg.maxErr, vdbg.nonMono, d.seconds * 1000))
            fflush(stdout); vdbg = (0, 0, 0, vdbg.lastDTS, 0)
        }
    }

    static let audioDebug = ProcessInfo.processInfo.environment["LP_AUDIO_DEBUG"] != nil
    private var dbgExpected: Double?
    private var dbgDrift = 0.0, dbgResyncs = 0
    /// Bench-only: lets the harness sample what's on screen to measure frame pacing.
    var debugRenderer: AVSampleBufferVideoRenderer { videoRenderer }
    private var dbgGaps: [Double] = []
    private func debugAudio(_ sb: CMSampleBuffer) {
        guard let asbd = sb.formatDescription.flatMap({ CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }) else { return }
        let n = Double(CMSampleBufferGetNumSamples(sb)) * Double(max(asbd.mFramesPerPacket, 1))
        let pts = sb.presentationTimeStamp.seconds
        if let e = dbgExpected { dbgGaps.append((pts - e) * 1000) }
        dbgExpected = pts + n / asbd.mSampleRate
        if dbgGaps.count == 400 {
            let nonzero = dbgGaps.filter { abs($0) > 0.01 }
            print(String(format: "AUDIODBG fmt=%@ n=%.0f gaps>0.01ms: %d/400, min %.3f max %.3f ms, drift vs container max %.2f ms, resyncs %d", asbd.mFormatID.fourCCString, n, nonzero.count, dbgGaps.min()!, dbgGaps.max()!, dbgDrift, dbgResyncs))
            dbgDrift = 0
            fflush(stdout); dbgGaps.removeAll()
        }
    }

    /// Re-times a video sample by the display-sync phase offset (a few ms).
    /// Audio reading pauses only when it's well ahead: of the newest video packet (so video packets read past
    /// it don't pile up in memory) *and* of the clock by a second — the decoded-video queue is short (~0.15 s), so
    /// the video position alone would starve the audio renderer. A separate audio input never piles up video.
    private var audioMayWait: Bool {
        guard hasVideo, !eof else { return false }
        let clock = synchronizer.currentTime().seconds
        // Separate audio input (YouTube): no video pile-up, but don't let audio reads (which block on a slow
        // download) monopolise the shared feed queue — 2 s ahead of the playhead is plenty.
        if audioDemuxer != nil { return lastAudioPTS > clock + 2.0 }
        return lastAudioPTS > max(lastVideoPTS + Self.audioLeadOverVideo, clock + 1.0)
    }

    private func resumeAudioIfThrottled(_ gen: Int) {
        guard audioThrottled, !audioMayWait else { return }
        wakeAudio()
    }

    /// Feed queue: the next audio sample for generation `gen` (audio task `agen`), ready to enqueue.
    private func produceAudio(_ gen: Int, _ agen: Int) -> Feed {
        guard gen == generation, agen == audioGeneration, !scrubHold else { return .end }
        while true {
            if audioMayWait { audioThrottled = true; return .wait }
            guard let sb = nextAudio() else { return (audioDemuxer != nil ? audioEOF : eof) ? .finished : .retry(after: 0.01) }
            let pts = sb.presentationTimeStamp.seconds
            if let t = audioCutoff {
                if pts + sb.duration.seconds.finiteOrZero < t { continue }
                audioCutoff = nil
            }
            let timed = continuousAudio(sb)
            lastAudioPTS = timed.presentationTimeStamp.seconds
            dbgAudioCount += 1
            if dbgAudioCount % 100 == 1, ProcessInfo.processInfo.environment["LP_OPEN_DEBUG"] != nil { NSLog("audio feed #%d pts %.2f (raw %.2f) clock %.2f", dbgAudioCount, lastAudioPTS, pts, synchronizer.currentTime().seconds) }
            if Self.audioDebug { debugAudio(timed) }
            return .sample(timed, last: false)
        }
    }

    // Software-decoded output waiting for the renderer. Decoding happens only when the renderer asks
    // for data, so at most one packet's worth of decoded frames ever sits here.
    private var decodedVideo: [CMSampleBuffer] = []
    private var decodedAudio: [CMSampleBuffer] = []
    private var videoDrained = false, audioDrained = false

    private func nextVideo() -> CMSampleBuffer? {
        if let hw = demuxer?.hwVideo { return hw.nextFrame(pull: { next(video: true) }, atEnd: { eof }) }
        guard let sw = demuxer?.swVideo else { return next(video: true) }
        while decodedVideo.isEmpty {
            if let sb = next(video: true) { decodedVideo = sw.decode(sb) }
            else if eof && !videoDrained { videoDrained = true; decodedVideo = sw.decode(nil); if decodedVideo.isEmpty { return nil } }
            else { return nil }
        }
        return decodedVideo.removeFirst()
    }

    private func nextAudio() -> CMSampleBuffer? {
        guard let sw = (audioDemuxer ?? demuxer)?.swAudio else { return next(video: false) }
        while decodedAudio.isEmpty {
            if let sb = next(video: false) { decodedAudio = sw.decode(sb) }
            else if (audioDemuxer != nil ? audioEOF : eof) && !audioDrained { audioDrained = true; decodedAudio = sw.decode(nil); if decodedAudio.isEmpty { return nil } }
            else { return nil }
        }
        return decodedAudio.removeFirst()
    }

    /// Pops the next sample for one renderer, demuxing (and stashing the other stream's samples) as needed.
    // Separate audio input (set before open()): audio packets come from here instead of the main demuxer.
    var separateAudioURL: URL?
    private var audioDemuxer: FFDemuxer?
    private var audioSourceHTTP: CachedHTTPSource?
    private var audioEOF = false
    private var dbgAudioCount = 0

    private func next(video: Bool) -> CMSampleBuffer? {
        if !video, let ad = audioDemuxer {
            guard !audioEOF else { return nil }
            while true {
                guard let item = ad.readItem() else {
                    audioEOF = true
                    if ProcessInfo.processInfo.environment["LP_OPEN_DEBUG"] != nil { NSLog("audio input ended at %.2f s (last audio pts)", lastAudioPTS) }
                    return nil
                }
                if case .audio(let sb) = item { return sb }
            }
        }
        if video, !videoPending.isEmpty { return videoPending.removeFirst() }
        if !video, !audioPending.isEmpty { return audioPending.removeFirst() }
        guard let demuxer, !eof else { return nil }
        while true {
            // Don't let one side run away if the other renderer is stalled.
            if (video ? audioPending.count : videoPending.count) > Self.maxPending { return nil }
            guard let item = demuxer.readItem() else { eof = true; return nil }
            switch item {
            case .video(let sb): if video { return sb } else { videoPending.append(sb) }
            case .audio(let sb): if !video { return sb } else { audioPending.append(sb) }
            case .subtitle(let cue): cues.append(cue)
            case .bitmaps(let start, let end, let items): cues.appendBitmaps(start: start, end: end, items)
            }
        }
    }

    private func freePending() {
        videoPending.removeAll(); audioPending.removeAll()
        decodedVideo.removeAll(); decodedAudio.removeAll()
        audioNext = nil
        videoDrained = false; audioDrained = false
        lastVideoPTS = 0; lastAudioPTS = 0
        queuedVideoPTS.removeAll()
    }

    /// The demuxer hits EOF seconds before playback gets there (read-ahead), so keep checking until the clock
    /// actually reaches the end; a seek (new generation) cancels the wait.
    private func checkEnded(_ gen: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, gen == self.generation, self.eof, self._duration > 0 else { return }
            if self.currentTime >= self._duration - 0.08 { self.onEvent?(.ended) } else { self.checkEnded(gen) }
        }
    }
}
