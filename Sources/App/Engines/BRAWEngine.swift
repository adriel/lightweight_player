import AppKit
import AVFoundation
import AVKit

/// Blackmagic RAW (.braw): Blackmagic's own SDK decodes and processes each frame on the GPU (Metal), at a reduced
/// resolution when the screen can't show the full one (BRAW decodes half / quarter / eighth size natively, at a
/// fraction of the cost and memory). Finished frames go to AVSampleBufferDisplayLayer, the clip's PCM audio to
/// AVSampleBufferAudioRenderer; AVSampleBufferRenderSynchronizer keeps them in sync.
///
/// Every BRAW frame is intra-coded, so seeks are exact and cheap. Only a few frames are decoded ahead (each one is
/// an uncompressed BGRA image); when decoding can't keep up, frames are skipped to stay on the clock, and after
/// repeated skips the decode resolution steps down.
final class BRAWEngine: PlayerEngine {
    let kind = EngineKind.braw
    let view: NSView
    var onEvent: ((EngineEvent) -> Void)?
    private(set) var warnings: [EngineWarning] = []
    private(set) var notices: [String] = []

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "engine.braw.feed", qos: .userInitiated)
    // Samples go in through receivers (one per renderer, from the synchronizer), with enqueueImmediately from the feed
    // queue: the engine paces both itself (video: frames decoded ahead, leadFrames; audio: 2 s ahead of the clock),
    // as it did before, so nothing waits on the renderers.
    private let videoReceiver: AVSampleBufferVideoRenderer.Receiver
    private var audioReceiver: AVSampleBufferAudioRenderer.Receiver?   // queue; set in open() when the clip has audio
    private var audioGeneration = 0                                    // queue: bumped to end the audio feed chain
    private var audioRefillPending = false                             // queue
    private var videoFailed = false                                    // main

    // Clip facts (set once in open()).
    private var clip: LPBrawClip?
    private var fps = 24.0
    private var frameCount: Int64 = 0
    private var audioRate = 0, audioChannels = 0
    private var audioFormat: CMAudioFormatDescription?
    private var timescale: CMTimeScale = 24024
    private var frameTicks: Int64 = 1001
    private var _duration = 0.0
    private var _naturalSize = CGSize.zero
    private var wantsPlay = false

    // Feed state (queue only).
    private var generation = 0
    private var scale = LPBrawScale.half
    private var nextDecode: Int64 = 0         // next frame to submit
    private var nextEnqueue: Int64 = 0        // next frame to hand to the display layer (in order)
    private var ready: [Int64: CVPixelBuffer] = [:]
    private var failed: Set<Int64> = []
    private var inFlight = 0                  // all generations: bounds GPU work during fast seeking
    private var audioPos: Int64 = 0
    private var audioDone = false
    private var formatDesc: CMVideoFormatDescription?
    private var firstFrameSignaled = false
    private var pumpScheduled = false
    private var skipTimes: [Date] = []
    private var lastEnqueuedPTS = 0.0

    private static let maxInFlight = 3
    private static let debug = ProcessInfo.processInfo.environment["LP_BRAW_DEBUG"] != nil

    init() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true
        view = LayerHostView(hosted: displayLayer)
        videoReceiver = synchronizer.sampleBufferReceiver(adding: displayLayer.sampleBufferRenderer)
    }

    var currentTime: Double { synchronizer.currentTime().seconds.finiteOrZero }
    var duration: Double { _duration }
    var isPlaying: Bool { wantsPlay }
    var volume: Float {
        get { audioRenderer.volume }
        set { audioRenderer.volume = newValue }
    }
    var naturalSize: CGSize { _naturalSize }
    let cues = CueStore()
    private var _mediaInfo = MediaInfo()
    var mediaInfo: MediaInfo { _mediaInfo }
    private(set) var looks: [LookOption] = []
    private(set) var look: String?
    private(set) var hdrFormat: String?
    private(set) var videoDecoding: VideoDecodingInfo?
    private(set) var audioDecoding: (codec: String, decoder: String)?
    func appendWarning(_ message: String) { warnings.append(EngineWarning(message: message)) }

    func snapshotFrame(_ completion: @escaping (CVPixelBuffer?) -> Void) {
        completion(videoRenderer.displayedPixelBuffer())
    }

    func makePiPController(sampleBufferDelegate: AVPictureInPictureSampleBufferPlaybackDelegate) -> AVPictureInPictureController? {
        AVPictureInPictureController(contentSource: .init(sampleBufferDisplayLayer: displayLayer, playbackDelegate: sampleBufferDelegate))
    }

    // MARK: Open

    func open(_ url: URL) {
        let screen = Self.largestScreenPixels()
        queue.async { [self] in
            let c: LPBrawClip
            do { c = try LPBrawClip(path: url.path) } catch {
                DispatchQueue.main.async { self.onEvent?(.failed(error.localizedDescription)) }
                return
            }
            guard c.frameCount > 0, c.frameRate > 0, c.width > 0 else {
                c.close()
                DispatchQueue.main.async { self.onEvent?(.failed("This BRAW clip has no frames.")) }
                return
            }
            // Look: the app setting (one choice for every BRAW clip), or the nearest this clip offers.
            let looks = Self.looks(for: c)
            let lookID = Self.resolve(Settings.shared.brawLook, in: looks)
            c.look = Self.brawLook(lookID)
            clip = c
            fps = c.frameRate
            frameCount = c.frameCount
            // Exact frame times for both integer and NTSC rates (24 → 1001/24024 s, 23.976 → 1001/24000 s).
            timescale = CMTimeScale((fps * 1001).rounded())
            frameTicks = 1001
            _duration = Double(frameCount) / fps
            _naturalSize = CGSize(width: c.width, height: c.height)
            scale = Self.decodeScale(for: c, screen: screen)
            if c.audioChannels > 0 {
                audioRate = c.audioSampleRate
                audioChannels = c.audioChannels
                var asbd = AudioStreamBasicDescription(
                    mSampleRate: Float64(audioRate), mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                    mBytesPerPacket: UInt32(4 * audioChannels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(4 * audioChannels),
                    mChannelsPerFrame: UInt32(audioChannels), mBitsPerChannel: 32, mReserved: 0)
                CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                               magicCookie: nil, extensions: nil, formatDescriptionOut: &audioFormat)
                if audioFormat != nil { audioReceiver = synchronizer.sampleBufferReceiver(adding: audioRenderer) }
            }
            let info = makeMediaInfo(c, url: url)
            let decoding = VideoDecodingInfo(hardware: c.usesGPU, codec: "Blackmagic RAW",
                                             decoder: "Blackmagic RAW SDK · \(c.usesGPU ? "Metal, \(c.deviceName)" : "CPU")")
            let audioDec: (String, String)? = audioFormat != nil ? ("Linear PCM \(c.audioBitDepth)-bit", "none (PCM)") : nil
            let size = c.size(for: scale)
            if Self.debug { NSLog("braw: %@ %.3f fps, decoding at %@ (1/%d)", NSStringFromSize(_naturalSize), fps, NSStringFromSize(size), scale.rawValue) }
            DispatchQueue.main.async {
                self._mediaInfo = info
                self.looks = looks
                self.look = lookID
                self.hdrFormat = lookID == "hdr" ? "HDR" : nil
                self.videoDecoding = decoding
                self.audioDecoding = audioDec
                if self.scale != .full {
                    self.notices = ["Blackmagic RAW decoded at \(Int(size.width))×\(Int(size.height)) (1/\(self.scale.rawValue) resolution, enough for this screen)"]
                }
                self.onEvent?(.ready)
                self.queue.async { self.restart(at: 0, playing: self.wantsPlay) }
            }
        }
    }

    /// Smallest native decode size that still covers the video's size when fitted to the largest screen.
    private static func decodeScale(for c: LPBrawClip, screen: CGSize) -> LPBrawScale {
        if let env = ProcessInfo.processInfo.environment["LP_BRAW_SCALE"], let n = Int(env), let s = LPBrawScale(rawValue: n) { return s }
        let w = Double(c.width), h = Double(c.height)
        let fit = min(1, Double(screen.width) / w, Double(screen.height) / h)
        let needW = w * fit * 0.95, needH = h * fit * 0.95
        for s in [LPBrawScale.eighth, .quarter, .half] {
            let out = c.size(for: s)
            if Double(out.width) >= needW && Double(out.height) >= needH { return s }
        }
        return .full
    }

    private static func largestScreenPixels() -> CGSize {
        var best = CGSize(width: 1920, height: 1080)
        for s in NSScreen.screens {
            let px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
            if px.width * px.height > best.width * best.height { best = px }
        }
        return best
    }

    private func makeMediaInfo(_ c: LPBrawClip, url: URL) -> MediaInfo {
        var m = MediaInfo()
        let sdk = LPBrawClip.frameworkDescription ?? "?"
        m.engine = "Blackmagic RAW SDK \(sdk) → \(c.usesGPU ? "Metal (\(c.deviceName))" : "CPU") → AVSampleBufferDisplayLayer"
        let meta = c.metadata
        var codec = "Blackmagic RAW"
        if let q = meta["braw_compression_ratio"] { codec += " \(q)" }
        let out = c.size(for: scale)
        m.video = [
            ("Codec", codec),
            ("Resolution", "\(c.width) × \(c.height)"),
            ("Decoded at", "\(Int(out.width)) × \(Int(out.height))" + (scale == .full ? "" : " (1/\(scale.rawValue))")),
            ("Frame rate", InfoFormat.fps(c.frameRate) + " fps"),
            ("Frames", "\(c.frameCount)"),
            ("Gamma", c.gamma), ("Gamut", c.gamut),
            ("LUT", c.lutName.map { "\($0) (built in)" } ?? "none"),
            ("Look", Self.lookRow(c)),
        ]
        if let b = meta["braw_codec_bitrate"].flatMap(Double.init) { m.video.insert(("Bitrate", InfoFormat.bitrate(b)), at: 1) }
        if !c.startTimecode.isEmpty { m.video.append(("Timecode", c.startTimecode)) }
        if c.hasSidecar { m.video.append(("Sidecar", ".sidecar settings applied")) }
        if c.audioChannels > 0 {
            m.audio = [("Codec", "Linear PCM, \(c.audioBitDepth)-bit"), ("Channels", InfoFormat.channels(c.audioChannels)),
                       ("Sample rate", "\(c.audioSampleRate) Hz")]
        }
        m.file = [("Path", url.path), ("Container", "BRAW")]
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize { m.file.append(("Size", InfoFormat.bytes(Int64(size)))) }
        m.file.append(("Blackmagic RAW", sdk))
        let shown: [(String, String)] = [
            ("camera_type", "Camera"), ("firmware_version", "Firmware"), ("lens_type", "Lens"), ("iso", "ISO"),
            ("exposure", "Exposure"), ("shutter_value", "Shutter"), ("shutter_angle", "Shutter angle"),
            ("white_balance_kelvin", "White balance (K)"), ("white_balance_tint", "Tint"), ("aperture", "Aperture"),
            ("focal_length", "Focal length"), ("date_recorded", "Recorded"), ("clip_number", "Clip"), ("reel_name", "Reel"),
            ("scene", "Scene"), ("take", "Take"), ("camera_number", "Camera ID"), ("rotation", "Rotation"),
        ]
        m.metadata = shown.compactMap { k, label in meta[k].map { (label, $0) } }
        return m
    }

    // MARK: Looks

    /// What this clip can show: its built-in LUT (SDR grade), HDR (Rec.2100 PQ) and its own gamma without a LUT.
    static func looks(for c: LPBrawClip) -> [LookOption] {
        var l: [LookOption] = []
        if let name = c.lutName { l.append(LookOption(id: "lut", title: "Clip LUT", detail: "\(name) — the grade built into this clip (SDR)")) }
        if c.hdrAvailable { l.append(LookOption(id: "hdr", title: "HDR", detail: "Rec.2100 PQ: the raw's highlights use the display's extra brightness")) }
        let log = c.gamma.localizedCaseInsensitiveContains("film") || c.gamma.localizedCaseInsensitiveContains("log")
        l.append(LookOption(id: "log", title: log ? "Log" : "Ungraded",
                            detail: c.gamma.isEmpty ? "As recorded, no LUT" : "\(c.gamma), as recorded, no LUT"))
        return l
    }

    /// The saved choice if this clip offers it; otherwise its LUT, else as recorded.
    static func resolve(_ stored: String, in looks: [LookOption]) -> String {
        if looks.contains(where: { $0.id == stored }) { return stored }
        return looks.first?.id ?? "log"
    }

    private static func brawLook(_ id: String) -> LPBrawLook { id == "hdr" ? .HDR : id == "lut" ? .LUT : .log }

    private static func lookRow(_ c: LPBrawClip) -> String {
        switch c.look {
        case .HDR: "HDR · Rec.2100 PQ, Rec.2020 · 10-bit 4:2:0"
        case .LUT: "Clip LUT · 8-bit BGRA, BT.709"
        default: "\(c.gamma.isEmpty ? "As recorded" : c.gamma), no LUT · 8-bit BGRA, BT.709"
        }
    }

    /// Switch look. Playing: frames decoded from now on use it (the few already decoded ahead finish first).
    /// Paused: the frame on screen is decoded again.
    func setLook(_ id: String) {
        guard looks.contains(where: { $0.id == id }), id != look else { return }
        look = id
        hdrFormat = id == "hdr" ? "HDR" : nil
        queue.async { [self] in
            guard let clip else { return }
            clip.look = Self.brawLook(id)
            let row = Self.lookRow(clip)
            DispatchQueue.main.async {
                if let i = self._mediaInfo.video.firstIndex(where: { $0.label == "Look" }) { self._mediaInfo.video[i].value = row }
            }
            if synchronizer.rate == 0 { restart(at: currentTime, playing: wantsPlay) }
        }
    }

    // MARK: Transport

    func play() {
        wantsPlay = true
        queue.async { [self] in
            guard wantsPlay else { return }
            // Played from the last frame: start over.
            if nextEnqueue >= frameCount && currentTime >= _duration - 1.5 / fps { restart(at: 0, playing: true); return }
            if firstFrameSignaled { synchronizer.setRate(1, time: synchronizer.currentTime()) }
            pump(generation)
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
        let t = max(0, min(seconds, _duration - 1 / fps))
        queue.async { [self] in restart(at: t, playing: wantsPlay) }
    }

    func stepFrame(forward: Bool) {
        pause()
        let cur = Int64((currentTime * fps + 1e-3).rounded(.down))
        let target = max(0, min(frameCount - 1, cur + (forward ? 1 : -1)))
        seek(to: Double(target) / fps, accurate: true)
    }

    /// Queue: flush and refill both renderers from `t` (every BRAW frame is a keyframe, so this is exact).
    private func restart(at t: Double, playing: Bool) {
        guard clip != nil else { return }
        generation += 1
        let gen = generation
        synchronizer.setRate(0, time: CMTime(seconds: t, preferredTimescale: 90000))
        videoReceiver.flush()
        audioReceiver?.flush()
        ready.removeAll()
        failed.removeAll()
        skipTimes.removeAll()
        let idx = max(0, min(frameCount - 1, Int64((t * fps + 1e-6).rounded(.down))))
        nextDecode = idx
        nextEnqueue = idx
        audioPos = Int64(t * Double(audioRate))
        audioDone = false
        firstFrameSignaled = false
        // The clock starts when the first frame is in the layer (the first decode after opening includes the
        // GPU pipeline's warm-up), so playback never begins by skipping frames.
        startAudio()
        pump(gen)
    }

    // MARK: Video feeding

    /// Frames decoded ahead of the clock (each is an uncompressed image, so keep this small).
    private var leadFrames: Int64 { max(4, Int64((fps * 0.2).rounded(.up))) }

    private var lastDebugLog = Date.distantPast
    private func pump(_ gen: Int) {
        guard gen == generation, let clip else { return }
        if Self.debug && Date().timeIntervalSince(lastDebugLog) > 1 {
            lastDebugLog = Date()
            NSLog("braw: clock %.2f rate %.0f decode %lld enqueue %lld inFlight %d ready %d audio %.2f",
                  currentTime, synchronizer.rate, nextDecode, nextEnqueue, inFlight, ready.count, Double(audioPos) / Double(max(1, audioRate)))
        }
        let playing = synchronizer.rate != 0
        let clockFrame = Int64((currentTime * fps + 1e-3).rounded(.down))
        // Behind the clock (decoding slower than real time): skip to stay in sync.
        if playing && nextDecode < clockFrame && nextEnqueue < clockFrame {
            noteSkip(Int(clockFrame - nextEnqueue))
            nextDecode = clockFrame + 1
            nextEnqueue = nextDecode
            ready = ready.filter { $0.key >= nextEnqueue }
        }
        while inFlight < Self.maxInFlight, nextDecode < frameCount, nextDecode < clockFrame + leadFrames {
            let index = nextDecode
            nextDecode += 1
            inFlight += 1
            clip.decodeFrame(index, scale: scale) { [weak self] frame, index in
                guard let self else { return }
                self.queue.async {
                    self.inFlight -= 1
                    guard gen == self.generation else { self.pump(self.generation); return }
                    // Frames skipped while this one was decoding are dropped.
                    if index >= self.nextEnqueue { if let frame { self.ready[index] = frame } else { self.failed.insert(index) } }
                    self.enqueueReady(gen)
                    self.pump(gen)
                }
            }
        }
        if nextEnqueue >= frameCount { checkEnded(gen); return }
        // Lead full (or GPU busy): look again in half a frame while playing; completions also re-pump.
        if playing && !pumpScheduled && inFlight < Self.maxInFlight {
            pumpScheduled = true
            queue.asyncAfter(deadline: .now() + 0.5 / fps) { [weak self] in
                guard let self else { return }
                self.pumpScheduled = false
                self.pump(self.generation)
            }
        }
    }

    private func enqueueReady(_ gen: Int) {
        while true {
            if failed.remove(nextEnqueue) != nil { nextEnqueue += 1; continue }
            guard let pb = ready.removeValue(forKey: nextEnqueue) else { break }
            let index = nextEnqueue
            nextEnqueue += 1
            guard let sb = sampleBuffer(pb, index: index) else { continue }
            switch videoReceiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sb)) {
            case .enqueued, .cancelledDueToFlush: break
            case .enqueuedWithDecodeFailures(let errors): reportVideoFailure(errors.first)
            case .cancelledDueToFlushRequiredToResume(let e), .cancelledDueToError(let e): reportVideoFailure(e)
            @unknown default: break
            }
            lastEnqueuedPTS = Double(index) / fps
            if !firstFrameSignaled {
                firstFrameSignaled = true
                if wantsPlay { synchronizer.setRate(1, time: synchronizer.currentTime()) }
                DispatchQueue.main.async { self.onEvent?(.firstFrame) }
            }
        }
    }

    private func sampleBuffer(_ pb: CVPixelBuffer, index: Int64) -> CMSampleBuffer? {
        if formatDesc == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDesc!, imageBuffer: pb) {
            formatDesc = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &formatDesc)
        }
        guard let formatDesc else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: frameTicks, timescale: timescale),
                                        presentationTimeStamp: CMTime(value: index * frameTicks, timescale: timescale),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: formatDesc,
                                                 sampleTiming: &timing, sampleBufferOut: &sb)
        return sb
    }

    /// Repeated skipping means this Mac can't decode this size in real time: drop one resolution step.
    private func noteSkip(_ frames: Int) {
        let now = Date()
        skipTimes.append(contentsOf: Array(repeating: now, count: frames))
        skipTimes.removeAll { now.timeIntervalSince($0) > 3 }
        if Self.debug { NSLog("braw: skipped %d frame(s) (%d in 3 s) at 1/%d", frames, skipTimes.count, scale.rawValue) }
        guard skipTimes.count >= 12, scale != .eighth, ProcessInfo.processInfo.environment["LP_BRAW_SCALE"] == nil else { return }
        scale = LPBrawScale(rawValue: scale.rawValue * 2) ?? .eighth
        skipTimes.removeAll()
        let size = clip?.size(for: scale) ?? .zero
        DispatchQueue.main.async {
            if let i = self._mediaInfo.video.firstIndex(where: { $0.label == "Decoded at" }) {
                self._mediaInfo.video[i].value = "\(Int(size.width)) × \(Int(size.height)) (1/\(self.scale.rawValue), reduced to keep up)"
            }
        }
    }

    // MARK: Audio feeding

    /// Queue. Feeds clip audio from `audioPos` as a new chain (bumping audioGeneration ends any older one).
    private func startAudio() {
        guard audioReceiver != nil else { return }
        audioGeneration += 1
        feedAudio(audioGeneration)
    }

    /// Queue. Reads clip audio up to 2 s ahead of the clock and hands it to the renderer, then looks again in 0.25 s.
    /// The lead is ours to pace (the old isReadyForMoreMediaData path held ~1.8 s; this holds 2 s, ~80 KB more of
    /// Float32 stereo), so chunks go in with enqueueImmediately in one burst. Reading them one per enqueue(_:) round trip from a Task interleaves them with
    /// the SDK's frame reads, and on high-bitrate clips from an external SSD each read then took ~25–70% longer and
    /// audio fell behind the clock (measured).
    private func feedAudio(_ agen: Int) {
        guard agen == audioGeneration, let clip, let audioFormat, let audioReceiver else { return }
        let chunk = max(1024, audioRate / 10)
        // Keep the audio's lead modest; it only needs to cover the renderer's own buffering.
        while !audioDone && Double(audioPos) / Double(audioRate) <= currentTime + 2 {
            let count = Int(min(Int64(chunk), max(0, Int64(clip.audioSampleCount) - audioPos)))
            guard count > 0 else { audioDone = true; break }
            let bytes = count * audioChannels * 4
            guard let block = try? CMBlockBuffer(length: bytes, flags: .assureMemoryNow) else { break }
            var got = 0
            try? block.withUnsafeMutableBytes { raw in
                got = clip.readAudio(from: audioPos, frames: count, into: raw.baseAddress!.assumingMemoryBound(to: Float.self))
            }
            guard got > 0 else { audioDone = true; break }
            let pts = CMTime(value: audioPos, timescale: CMTimeScale(audioRate))
            audioPos += Int64(got)
            var sb: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: audioFormat,
                                                                 sampleCount: got, presentationTimeStamp: pts,
                                                                 packetDescriptions: nil, sampleBufferOut: &sb)
            guard let sb else { continue }
            switch audioReceiver.enqueueImmediately(CMReadySampleBuffer(unsafeBuffer: sb)) {
            case .enqueued, .cancelledDueToFlush: break
            case .enqueuedWithSuggestedFlush(let reasons):
                if refillAudio(reasons.map(Self.describe).joined(separator: ", ")) { return }
            case .cancelledDueToError(let e): NSLog("braw: audio renderer failed: %@", "\(e)"); return
            @unknown default: break
            }
        }
        guard !audioDone else { return }
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.feedAudio(agen) }
    }

    /// Queue. The audio renderer dropped what it had queued (playback moved to another output) or wants a flush (the
    /// output's format changed); the clock keeps going, so it needs audio from the playhead again. Clip audio is read
    /// by position, so only the audio is refilled and video plays on. One refill per burst; returns whether it did.
    private func refillAudio(_ why: String) -> Bool {
        guard !audioRefillPending else { return false }
        audioRefillPending = true
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.audioRefillPending = false }
        NSLog("braw: audio %@ → refilling from the playhead", why)
        audioReceiver?.flush()
        audioPos = max(0, Int64(currentTime * Double(audioRate)))
        audioDone = false
        startAudio()
        return true
    }

    private static func describe(_ r: AVSampleBufferAudioRenderer.Receiver.SuggestedFlushReason) -> String {
        switch r {
        case .wasFlushedAutomatically(let t): return String(format: "flushed automatically at %.2f s", t.seconds)
        case .outputConfigurationChanged: return "output configuration changed"
        @unknown default: return "\(r)"
        }
    }

    /// Any thread. BRAW frames arrive already decoded, so this means the renderer itself has failed.
    private func reportVideoFailure(_ error: (any Error)?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.videoFailed else { return }
            self.videoFailed = true
            self.onEvent?(.failed("video renderer failed: \(String(describing: error))"))
        }
    }

    // MARK: End / close

    private var endCheckScheduled = false
    private func checkEnded(_ gen: Int) {
        guard !endCheckScheduled else { return }
        endCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.queue.async {
                self.endCheckScheduled = false
                // Only playback reaching the end counts (not a paused re-decode of the last frame, e.g. a LUT switch).
                guard gen == self.generation, self.nextEnqueue >= self.frameCount, self.wantsPlay else { return }
                if self.currentTime >= self._duration - 0.5 / self.fps {
                    self.synchronizer.setRate(0, time: CMTime(seconds: self._duration - 0.5 / self.fps, preferredTimescale: 90000))
                    DispatchQueue.main.async { self.wantsPlay = false; self.onEvent?(.ended) }
                } else {
                    self.checkEnded(gen)
                }
            }
        }
    }

    func close() {
        let c: LPBrawClip? = queue.sync {
            generation += 1
            audioGeneration += 1                // ends the audio feed chain
            synchronizer.rate = 0
            let v = videoReceiver
            Task.detached { await v.flush(removingDisplayedImage: true) }
            audioReceiver?.flush()
            ready.removeAll()
            let c = clip
            clip = nil
            return c
        }
        // Waits for decodes in flight (their completions are dropped by the generation check).
        c?.close()
    }

    func statusRows() -> [MediaInfo.Row] {
        let lead = queue.sync { (Double(nextEnqueue) / fps - currentTime, inFlight, scale) }
        return [("Decode", "1/\(lead.2.rawValue) resolution · \(lead.1) frame(s) decoding"),
                ("Video read-ahead", String(format: "%.2f s", max(0, lead.0)))]
    }

    func diagnostics() -> [String: String] {
        ["video": "braw", "audio": audioFormat != nil ? "pcm" : "-", "videoDecoder": "BlackmagicRawAPI 1/\(scale.rawValue)"]
    }
}
