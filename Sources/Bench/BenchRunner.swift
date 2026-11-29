import AppKit
import Darwin
import IOSurface
import CoreVideo

/// `LightPlayer --bench --engine C --media <path|url> --seconds 45`
/// Plays the media in a 1280x720 window, exercises seeks, and prints one JSON line per second plus a summary.
final class BenchRunner: NSObject, NSApplicationDelegate {
    let engineKind: EngineKind
    let media: URL
    let seconds: Double
    var engine: PlayerEngine!
    var window: NSWindow!
    var start = Date()
    var firstFrameAt: Double?
    var samples: [(mem: Double, cpu: Double)] = []
    var lastCPU = BenchRunner.cpuSeconds()
    var lastWall = Date()
    var timer: Timer?
    var failure: String?
    var seekLog: [String] = []
    let loopTest = ProcessInfo.processInfo.environment["LP_BENCH_LOOP"] != nil

    init(engine: EngineKind, media: URL, seconds: Double) {
        engineKind = engine; self.media = media; self.seconds = seconds
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 1280, height: 720), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Bench \(engineKind.label)"
        engine = makeEngine(engineKind)
        window.contentView = engine.view
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        engine.onEvent = { [weak self] ev in
            guard let self else { return }
            switch ev {
            case .ready: self.engine.play()
            case .firstFrame: if self.firstFrameAt == nil { self.firstFrameAt = Date().timeIntervalSince(self.start) }
            case .failed(let m): self.failure = m; self.emit(["event": "failed", "message": m])
            case .ended:
                self.emit(["event": "ended", "pos": round1(self.engine.currentTime)])
                // LP_BENCH_LOOP: what the player's Loop option does at the end.
                if self.loopTest { self.engine.seek(to: 0, accurate: true); self.engine.play(); self.emit(["event": "looped"]) }
            case .needsFallback: self.emit(["event": "needsFallback"])
            default: break
            }
        }
        start = Date()
        engine.open(media)
        if loopTest || !hdrTimes.isEmpty { engine.volume = 0 }      // silent
        if ProcessInfo.processInfo.environment["LP_PACING"] != nil, engine is SampleBufferEngine {
            let link = engine.view.displayLink(target: self, selector: #selector(vsync(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        for t in hdrTimes + [Double(ProcessInfo.processInfo.environment["LP_BENCH_RESUME"] ?? "") ?? 0] where t > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self.map { $0.hdrToggles(at: Date().timeIntervalSince($0.start)) } } }
    }

    // Frame pacing: count how many vsyncs each displayed frame stays on screen.
    var displayLink: CADisplayLink?
    var lastShown: UInt32 = 0
    var holds = 0
    var holdHist: [Int: Int] = [:]
    @objc func vsync(_ link: CADisplayLink) {
        guard let e = engine as? SampleBufferEngine, e.isPlaying else { return }
        guard let pb = e.debugRenderer.displayedPixelBuffer(), let surf = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        let id = IOSurfaceGetID(surf)
        holds += 1
        if id != lastShown {
            if lastShown != 0 { holdHist[holds, default: 0] += 1 }
            lastShown = id; holds = 0
        }
    }

    func tick() {
        let el = Date().timeIntervalSince(start)
        let cpuNow = Self.cpuSeconds(), wallNow = Date()
        let cpuPct = (cpuNow - lastCPU) / wallNow.timeIntervalSince(lastWall) * 100
        lastCPU = cpuNow; lastWall = wallNow
        let mem = Double(Self.physFootprint()) / 1_048_576
        if el > 5 { samples.append((mem, cpuPct)) } // skip startup
        var line: [String: Any] = ["t": round(el), "mem": round1(mem), "cpu": round1(cpuPct), "pos": round1(engine.currentTime)]
        if ProcessInfo.processInfo.environment["LP_DEBUG"] != nil { line["diag"] = engine.diagnostics() }
        emit(line)

        let e = Int(el)
        hdrToggles(at: el)
        lutToggles(at: el)
        // Loop test: jump to 3 s before the end once, then just watch the position.
        if loopTest {
            if e == 3, engine.duration > 0 { engine.seek(to: engine.duration - 3, accurate: true) }
            if el >= seconds { finish() }
            return
        }
        // Seek script: three +5s accurate skips, then a jump to 50%, then a jump back to 10%.
        guard scriptedSeeks else { if el >= seconds { finish() }; return }
        if [15, 16, 17].contains(e) { seekLog.append("+5@\(round1(engine.currentTime))"); engine.seek(to: engine.currentTime + 5, accurate: true) }
        if e == 22, engine.duration > 0 { engine.seek(to: engine.duration * 0.5, accurate: false) }
        if e == 30, engine.duration > 0 { engine.seek(to: engine.duration * 0.1, accurate: false) }
        if Int(el) % 5 == 0, !holdHist.isEmpty {
            let fps = displayLink.map { 1 / ($0.targetTimestamp - $0.timestamp) } ?? 0
            print("PACING display \(Int(fps.rounded())) Hz, vsyncs-per-frame histogram:", holdHist.sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " "))
            fflush(stdout); holdHist.removeAll()
        }
        if el >= seconds { finish() }
    }

    // LP_BENCH_HDR=4,10: switch HDR off / on at those seconds (starting from the saved setting); no seek script.
    // LP_BENCH_PAUSE=3: pause at that second (to test switching while paused).
    let hdrTimes = (ProcessInfo.processInfo.environment["LP_BENCH_HDR"] ?? "").split(separator: ",").compactMap { Double($0) }
    var hdrDone = 0
    var resumed = false
    lazy var hdrOn = Settings.shared.hdrEnabled
    func hdrToggles(at el: Double) {
        let env = ProcessInfo.processInfo.environment
        let resume = env["LP_BENCH_RESUME"].flatMap(Double.init)
        if let p = env["LP_BENCH_PAUSE"].flatMap(Double.init), el >= p, el < (resume ?? .infinity), engine.isPlaying { engine.pause() }
        if let r = resume, el >= r, !engine.isPlaying, !resumed { resumed = true; engine.play() }
        while hdrDone < hdrTimes.count, el >= hdrTimes[hdrDone] - 0.01 {
            hdrDone += 1; hdrOn.toggle()
            engine.setHDR(hdrOn)
            emit(["event": "hdr", "on": hdrOn, "pos": round2(engine.currentTime)])
        }
    }
    var scriptedSeeks: Bool { hdrTimes.isEmpty && lutTimes.isEmpty && ProcessInfo.processInfo.environment["LP_BENCH_PAUSE"] == nil }

    // LP_BENCH_LOOK=2,4: switch to the next look (Blackmagic RAW: LUT → HDR → log) at those seconds; logs the frame on
    // screen half a second later (format, transfer function, centre pixel / luma), so the change is visible in the log.
    let lutTimes = (ProcessInfo.processInfo.environment["LP_BENCH_LOOK"] ?? "").split(separator: ",").compactMap { Double($0) }
    var lutDone = 0
    func lutToggles(at el: Double) {
        while lutDone < lutTimes.count, el >= lutTimes[lutDone] - 0.01, !engine.looks.isEmpty {
            lutDone += 1
            let looks = engine.looks
            let i = looks.firstIndex { $0.id == engine.look } ?? 0
            let next = looks[(i + 1) % looks.count].id
            engine.setLook(next)
            emit(["event": "look", "look": next, "pos": round2(engine.currentTime)])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.engine.snapshotFrame { pb in
                    guard let self, let pb else { return }
                    CVPixelBufferLockBaseAddress(pb, .readOnly)
                    defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                    let fmt = CVPixelBufferGetPixelFormatType(pb)
                    let tf = (CVBufferCopyAttachment(pb, kCVImageBufferTransferFunctionKey, nil) as? String) ?? "-"
                    var info: [String: Any] = ["event": "lookFrame", "look": next, "format": fmt.fourCCString, "transfer": tf]
                    if fmt == kCVPixelFormatType_32BGRA, let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                        let p = base + CVPixelBufferGetBytesPerRow(pb) * (CVPixelBufferGetHeight(pb) / 2) + 4 * (CVPixelBufferGetWidth(pb) / 2)
                        info["bgr"] = [p[0], p[1], p[2]].map(Int.init)
                    } else if CVPixelBufferIsPlanar(pb), let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)?.assumingMemoryBound(to: UInt16.self) {
                        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / 2
                        var mx = 0
                        for r in 0..<CVPixelBufferGetHeightOfPlane(pb, 0) { for x in 0..<CVPixelBufferGetWidthOfPlane(pb, 0) { mx = max(mx, Int(y[r * stride + x] >> 6)) } }
                        info["lumaMax10bit"] = mx
                    }
                    self.emit(info)
                }
            }
        }
    }

    func finish() {
        timer?.invalidate()
        let mems = samples.map(\.mem), cpus = samples.map(\.cpu)
        var summary: [String: Any] = [
            "event": "summary", "engine": engineKind.rawValue, "label": engineKind.label, "media": media.lastPathComponent,
            "pid": getpid(),
            "memAvgMB": round1(mems.avg), "memPeakMB": round1(mems.max() ?? 0),
            "cpuAvgPct": round1(cpus.avg), "cpuPeakPct": round1(cpus.max() ?? 0),
            "firstFrameSec": firstFrameAt.map(round2) ?? -1,
            "finalPos": round1(engine.currentTime), "duration": round1(engine.duration),
            "warnings": engine.warnings.map(\.message),
            "diag": engine.diagnostics(),
        ]
        if let failure { summary["failure"] = failure }
        emit(summary)
        engine.close()
        exit(0)
    }

    func emit(_ obj: [String: Any]) {
        if let d = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]), let s = String(data: d, encoding: .utf8) {
            print("BENCH " + s); fflush(stdout)
        }
    }

    static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? info.phys_footprint : 0
    }

    static func cpuSeconds() -> Double {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
}

func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }
extension Array where Element == Double { var avg: Double { isEmpty ? 0 : reduce(0, +) / Double(count) } }
