import AppKit
import AVFoundation
import AVKit

/// Magic Lantern Video (.MLV, with .M00… chunks): raw Bayer frames from Canon DSLRs running Magic Lantern.
///
/// The app reads the container itself (`MLVClip`), decodes lossless-JPEG / bit-packed frames on several CPU cores at
/// once (one frame per core, ~10 ms for 1824×1026 on M2) and develops each on the GPU in one Metal pass
/// (`MLVRenderer`: black/white level, white balance, demosaic, colour matrix, highlight roll-off) straight into a
/// pooled 4:2:0 IOSurface buffer for AVSampleBufferDisplayLayer. The clip's PCM audio goes to
/// AVSampleBufferAudioRenderer; AVSampleBufferRenderSynchronizer keeps them in sync.
///
/// Every MLV frame is intra, so seeks are exact. Only a few frames are developed ahead of the clock; when decoding
/// can't keep up, frames are skipped to stay on the clock, and repeated skipping switches to half-size developing.
final class MLVEngine: PlayerEngine {
    let kind = EngineKind.mlv
    let view: NSView
    var onEvent: ((EngineEvent) -> Void)?
    private(set) var warnings: [EngineWarning] = []
    private(set) var notices: [String] = []

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var videoRenderer: AVSampleBufferVideoRenderer { displayLayer.sampleBufferRenderer }
    private let audioRenderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let queue = DispatchQueue(label: "engine.mlv.feed", qos: .userInitiated)
    private let decodeQueue = DispatchQueue(label: "engine.mlv.decode", qos: .userInitiated, attributes: .concurrent)
    private let videoReceiver: AVSampleBufferVideoRenderer.Receiver
    private var audioReceiver: AVSampleBufferAudioRenderer.Receiver?
    private var audioGeneration = 0
    private var audioRefillPending = false
    private var videoFailed = false

    // Clip facts (set once in open()).
    private var dev: MLVDeveloper?
    private var fps = 24.0
    private var frameCount: Int64 = 0
    private var audioRate = 0, audioChannels = 0
    private var audioFormat: CMAudioFormatDescription?
    private var timescale: CMTimeScale = 24000
    private var frameTicks: Int64 = 1000
    private var _duration = 0.0
    private var _naturalSize = CGSize.zero
    private var wantsPlay = false

    // Feed state (queue only).
    private var generation = 0
    private var half = false
    private var nextDecode: Int64 = 0
    private var nextEnqueue: Int64 = 0
    private var ready: [Int64: CVPixelBuffer] = [:]
    private var failed: Set<Int64> = []
    private var inFlight = 0
    private var audioPos: Int64 = 0
    private var audioDone = false
    private var formatDesc: CMVideoFormatDescription?
    private var firstFrameSignaled = false
    private var pumpScheduled = false
    private var skipTimes: [Date] = []
    private var decodeTimes: [Double] = []      // recent decode+develop times (ms), for the inspector

    private static let maxInFlight = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    private static let debug = ProcessInfo.processInfo.environment["LP_MLV_DEBUG"] != nil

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
    private(set) var videoDecoding: VideoDecodingInfo?
    private(set) var asShotWhiteBalance: Double?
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
        // Compile the GPU kernel while the clip is being indexed.
        let compile = DispatchWorkItem { _ = try? MLVRenderer.compiled() }
        DispatchQueue.global(qos: .userInitiated).async(execute: compile)
        queue.async { [self] in
            let t0 = Date()
            let d: MLVDeveloper
            do { d = try MLVDeveloper(clip: MLVClip(path: url.path)) } catch {
                DispatchQueue.main.async { self.onEvent?(.failed(error.localizedDescription)) }
                return
            }
            let c = d.clip
            dev = d
            fps = c.frameRate
            frameCount = Int64(c.frameCount)
            // Exact frame times: the clip's own rational rate (25000/1000, 24000/1001…).
            timescale = CMTimeScale(clamping: c.fpsNum)
            frameTicks = Int64(c.fpsDen)
            if timescale <= 0 || frameTicks <= 0 { timescale = CMTimeScale((fps * 1000).rounded()); frameTicks = 1000 }
            _duration = c.duration
            _naturalSize = CGSize(width: c.width, height: c.height)
            half = Self.useHalf(c, screen: screen)
            if c.audioChannels > 0 && c.audioSampleCount > 0 {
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
            let info = makeMediaInfo(d, url: url)
            let decoding = VideoDecodingInfo(hardware: false, codec: "Magic Lantern RAW",
                                             decoder: "LightPlayer \(c.compression == .lj92 ? "LJ92" : "raw unpack") (\(Self.maxInFlight) threads) + Metal develop")
            let audioDec: (String, String)? = audioFormat != nil ? ("Linear PCM \(c.audioBitsPerSample)-bit", "none (PCM)") : nil
            let size = d.outputSize(half: half)
            if Self.debug { NSLog("mlv: opened in %.0f ms, %@ %.3f fps, developing at %@", Date().timeIntervalSince(t0) * 1000, NSStringFromSize(_naturalSize), fps, NSStringFromSize(size)) }
            DispatchQueue.main.async {
                self._mediaInfo = info
                self.videoDecoding = decoding
                self.asShotWhiteBalance = d.asShotKelvin
                self.audioDecoding = audioDec
                if self.half { self.notices = ["MLV developed at \(Int(size.width))×\(Int(size.height)) (half size, enough for this screen)"] }
                self.onEvent?(.ready)
                self.queue.async { self.restart(at: 0, playing: self.wantsPlay) }
            }
        }
    }

    /// Half size (2×2 binning) when it still covers the video fitted to the largest screen.
    private static func useHalf(_ c: MLVClip, screen: CGSize) -> Bool {
        if let env = ProcessInfo.processInfo.environment["LP_MLV_SCALE"] { return env == "2" }
        let w = Double(c.width), h = Double(c.height)
        let fit = min(1, Double(screen.width) / w, Double(screen.height) / h)
        return w / 2 >= w * fit * 0.95 && h / 2 >= h * fit * 0.95
    }

    private static func largestScreenPixels() -> CGSize {
        var best = CGSize(width: 1920, height: 1080)
        for s in NSScreen.screens {
            let px = CGSize(width: s.frame.width * s.backingScaleFactor, height: s.frame.height * s.backingScaleFactor)
            if px.width * px.height > best.width * best.height { best = px }
        }
        return best
    }

    private func makeMediaInfo(_ d: MLVDeveloper, url: URL) -> MediaInfo {
        let c = d.clip
        var m = MediaInfo()
        m.engine = "MLV reader → \(c.compression == .lj92 ? "LJ92 decode" : "raw unpack") (CPU, \(Self.maxInFlight) frames at once) → Metal develop (\(d.renderer.device.name)) → AVSampleBufferDisplayLayer"
        let out = d.outputSize(half: half)
        let bitrate = c.duration > 0 ? Double(c.fileSize) * 8 / c.duration : 0
        m.video = [
            ("Codec", "Magic Lantern RAW, \(c.compression.rawValue)"),
            ("Bitrate", InfoFormat.bitrate(bitrate)),
            ("Resolution", "\(c.width) × \(c.height)"),
            ("Developed at", "\(Int(out.width)) × \(Int(out.height))" + (half ? " (half size)" : "")),
            ("Bit depth", "\(c.bitsPerPixel)-bit Bayer, black \(c.blackLevel), white \(c.whiteLevel)"),
            ("Frame rate", InfoFormat.fps(c.frameRate) + " fps"),
            ("Frames", "\(c.frameCount)"),
            ("White balance", Self.wbRow(d)),
            ("Look", "Camera matrix → Rec.709, highlight roll-off · 8-bit 4:2:0"),
        ]
        if let s = c.sensorSize { m.video.append(("Sensor", "\(s.0) × \(s.1)" + (c.binning.map { " · \($0.x)×\($0.y) line skipping/binning" } ?? ""))) }
        if c.audioChannels > 0 {
            m.audio = [("Codec", "Linear PCM, \(c.audioBitsPerSample)-bit"), ("Channels", InfoFormat.channels(c.audioChannels)),
                       ("Sample rate", "\(c.audioSampleRate) Hz")]
        }
        m.file = [("Path", url.path), ("Container", "MLV" + (c.versionString.isEmpty ? "" : " \(c.versionString)"))]
        m.file.append(("Size", InfoFormat.bytes(c.fileSize)))
        if c.chunkCount > 1 { m.file.append(("Chunks", "\(c.chunkCount) files (.MLV + .M00…)")) }
        var meta: [(String, String)] = []
        if !c.cameraName.isEmpty { meta.append(("Camera", c.cameraName)) }
        if !c.cameraSerial.isEmpty { meta.append(("Serial", c.cameraSerial)) }
        if !c.lensName.isEmpty { meta.append(("Lens", c.lensName)) }
        if c.focalLength > 0 { meta.append(("Focal length", "\(c.focalLength) mm")) }
        if c.aperture > 0 { meta.append(("Aperture", String(format: "f/%.1f", Double(c.aperture) / 100))) }
        if c.iso > 0 { meta.append(("ISO", "\(c.iso)")) }
        if c.shutterMicroseconds > 0 {
            let s = Double(c.shutterMicroseconds) / 1e6
            meta.append(("Shutter", s < 1 ? "1/\(Int((1 / s).rounded())) s" : String(format: "%.1f s", s)))
        }
        if let r = c.recorded { meta.append(("Recorded", DateFormatter.localizedString(from: r, dateStyle: .medium, timeStyle: .medium))) }
        m.metadata = meta
        return m
    }

    private static func wbRow(_ d: MLVDeveloper) -> String {
        let wb = d.whiteBalance
        let shot = "\(Int(d.asShotKelvin)) K" + (wbModeName(d.clip.wbMode).map { ", \($0)" } ?? "")
        if abs(wb.kelvin - d.asShotKelvin) < 1 && abs(wb.tint) < 0.005 { return "\(shot) (as shot)" }
        return "\(Int(wb.kelvin)) K" + (abs(wb.tint) >= 0.005 ? String(format: ", tint %+.0f", wb.tint * 100) : "") + " (shot at \(shot))"
    }

    /// Frames developed from now on use the new white balance; paused, the frame on screen is developed again.
    func setWhiteBalance(kelvin: Double, tint: Double) {
        queue.async { [self] in
            guard let dev else { return }
            let old = dev.whiteBalance
            guard abs(old.kelvin - kelvin) > 0.5 || abs(old.tint - tint) > 0.001 else { return }
            dev.setWhiteBalance(kelvin: kelvin, tint: tint)
            let row = Self.wbRow(dev)
            DispatchQueue.main.async {
                if let i = self._mediaInfo.video.firstIndex(where: { $0.label == "White balance" }) { self._mediaInfo.video[i].value = row }
            }
            if synchronizer.rate == 0 && firstFrameSignaled { restart(at: currentTime, playing: wantsPlay) }
        }
    }

    private static func wbModeName(_ mode: Int) -> String? {
        switch mode {
        case 0: "auto"; case 1: "daylight"; case 2: "cloudy"; case 3: "tungsten"; case 4: "fluorescent"
        case 5: "flash"; case 6: "custom"; case 8: "shade"; case 9: "Kelvin"
        default: nil
        }
    }

    // MARK: Transport

    func play() {
        wantsPlay = true
        queue.async { [self] in
            guard wantsPlay else { return }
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

    /// Queue: flush and refill both renderers from `t` (every frame is intra, so this is exact).
    private func restart(at t: Double, playing: Bool) {
        guard dev != nil else { return }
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
        startAudio()
        pump(gen)
    }

    // MARK: Video feeding

    /// Frames developed ahead of the clock (each is a finished image, so keep this small).
    private var leadFrames: Int64 { max(4, Int64((fps * 0.2).rounded(.up))) }

    private var lastDebugLog = Date.distantPast
    private func pump(_ gen: Int) {
        guard gen == generation, let dev else { return }
        if Self.debug && Date().timeIntervalSince(lastDebugLog) > 1 {
            lastDebugLog = Date()
            let avg = decodeTimes.isEmpty ? 0 : decodeTimes.reduce(0, +) / Double(decodeTimes.count)
            NSLog("mlv: clock %.2f rate %.0f decode %lld enqueue %lld inFlight %d ready %d audio %.2f, %.1f ms/frame",
                  currentTime, synchronizer.rate, nextDecode, nextEnqueue, inFlight, ready.count,
                  Double(audioPos) / Double(max(1, audioRate)), avg)
        }
        let playing = synchronizer.rate != 0
        let clockFrame = Int64((currentTime * fps + 1e-3).rounded(.down))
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
            let half = self.half
            decodeQueue.async { [weak self] in
                let t0 = DispatchTime.now().uptimeNanoseconds
                let frame = dev.frame(Int(index), half: half)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                guard let self else { return }
                self.queue.async {
                    self.inFlight -= 1
                    self.decodeTimes.append(ms)
                    if self.decodeTimes.count > 24 { self.decodeTimes.removeFirst() }
                    guard gen == self.generation else { self.pump(self.generation); return }
                    if index >= self.nextEnqueue { if let frame { self.ready[index] = frame } else { self.failed.insert(index) } }
                    self.enqueueReady(gen)
                    self.pump(gen)
                }
            }
        }
        if nextEnqueue >= frameCount { checkEnded(gen); return }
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

    /// Repeated skipping means this Mac can't develop full size in real time: switch to half size.
    private func noteSkip(_ frames: Int) {
        let now = Date()
        skipTimes.append(contentsOf: Array(repeating: now, count: frames))
        skipTimes.removeAll { now.timeIntervalSince($0) > 3 }
        if Self.debug { NSLog("mlv: skipped %d frame(s) (%d in 3 s), half %d", frames, skipTimes.count, half ? 1 : 0) }
        guard skipTimes.count >= 12, !half, ProcessInfo.processInfo.environment["LP_MLV_SCALE"] == nil, let dev else { return }
        half = true
        skipTimes.removeAll()
        let size = dev.outputSize(half: true)
        DispatchQueue.main.async {
            if let i = self._mediaInfo.video.firstIndex(where: { $0.label == "Developed at" }) {
                self._mediaInfo.video[i].value = "\(Int(size.width)) × \(Int(size.height)) (half size, reduced to keep up)"
            }
        }
    }

    // MARK: Audio feeding

    private func startAudio() {
        guard audioReceiver != nil else { return }
        audioGeneration += 1
        feedAudio(audioGeneration)
    }

    /// Queue. Reads clip audio up to 2 s ahead of the clock and hands it to the renderer, then looks again in 0.25 s.
    private func feedAudio(_ agen: Int) {
        guard agen == audioGeneration, let clip = dev?.clip, let audioFormat, let audioReceiver else { return }
        let chunk = max(1024, audioRate / 10)
        while !audioDone && Double(audioPos) / Double(audioRate) <= currentTime + 2 {
            let count = Int(min(Int64(chunk), max(0, clip.audioSampleCount - audioPos)))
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
                if refillAudio(reasons.map { "\($0)" }.joined(separator: ", ")) { return }
            case .cancelledDueToError(let e): NSLog("mlv: audio renderer failed: %@", "\(e)"); return
            @unknown default: break
            }
        }
        guard !audioDone else { return }
        queue.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.feedAudio(agen) }
    }

    /// Queue. The audio renderer dropped its queue (output changed): refill audio from the playhead, video plays on.
    private func refillAudio(_ why: String) -> Bool {
        guard !audioRefillPending else { return false }
        audioRefillPending = true
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.audioRefillPending = false }
        NSLog("mlv: audio %@ → refilling from the playhead", why)
        audioReceiver?.flush()
        audioPos = max(0, Int64(currentTime * Double(audioRate)))
        audioDone = false
        startAudio()
        return true
    }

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
        queue.sync {
            generation += 1
            audioGeneration += 1
            synchronizer.rate = 0
            let v = videoReceiver
            Task.detached { await v.flush(removingDisplayedImage: true) }
            audioReceiver?.flush()
            ready.removeAll()
            dev?.trim()
            dev = nil           // decodes in flight hold their own reference and finish on their own
        }
    }

    func statusRows() -> [MediaInfo.Row] {
        let s = queue.sync { (Double(nextEnqueue) / fps - currentTime, inFlight, half,
                              decodeTimes.isEmpty ? 0 : decodeTimes.reduce(0, +) / Double(decodeTimes.count)) }
        return [("Develop", "\(s.2 ? "half" : "full") size · \(s.1) frame(s) in progress · \(String(format: "%.1f", s.3)) ms per frame"),
                ("Video read-ahead", String(format: "%.2f s", max(0, s.0)))]
    }

    func diagnostics() -> [String: String] {
        ["video": "mlv", "audio": audioFormat != nil ? "pcm" : "-", "videoDecoder": "LJ92+Metal \(half ? "half" : "full")"]
    }
}
