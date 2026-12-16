import Foundation

/// One Magic Lantern Video clip (.MLV, plus its .M00, .M01… chunks): block index, metadata, raw frames, audio.
///
/// Opening reads only the 16–32-byte block headers (one `pread` each), so a multi-GB clip indexes in milliseconds.
/// Frames are read with `pread` (thread-safe; several frames decode at once) and decoded on the calling thread:
/// lossless (LJ92) with the in-app decoder, uncompressed by unpacking ML's bit-packed words.
final class MLVClip {
    struct FrameRef { let file: Int32; let offset: Int64; let size: Int }

    enum Compression: String { case none = "Uncompressed", lj92 = "Lossless (LJ92)" }

    // Video
    let width: Int
    let height: Int
    let bitsPerPixel: Int
    let blackLevel: Int
    let whiteLevel: Int
    let frameRate: Double
    let fpsNum: Int, fpsDen: Int
    let compression: Compression
    /// cfa_pattern from RAWI (0x02010100 = RGGB).
    let cfaPattern: UInt32
    /// XYZ (D65) → camera, row-major (DNG ColorMatrix).
    let colorMatrix: [Double]
    /// Timeline frames (frame numbers missing from the file show the previous frame).
    let frameCount: Int
    private let frames: [FrameRef?]

    // Audio (16-bit PCM in ML clips)
    let audioChannels: Int
    let audioSampleRate: Int
    let audioBitsPerSample: Int
    private let audioChunks: [(ref: FrameRef, startByte: Int64)]
    let audioByteCount: Int64
    var audioSampleCount: Int64 { audioChannels > 0 && audioBitsPerSample > 0 ? audioByteCount / Int64(audioChannels * audioBitsPerSample / 8) : 0 }

    // Metadata
    let cameraName: String
    let cameraSerial: String
    let lensName: String
    let focalLength: Int
    let aperture: Int              // f-number × 100
    let iso: Int
    let shutterMicroseconds: Int64
    let wbMode: Int
    let wbKelvin: Int
    let recorded: Date?
    let versionString: String
    let sensorSize: (Int, Int)?    // RAWC sensor resolution
    let binning: (x: Int, y: Int)?
    let chunkCount: Int
    let fileSize: Int64

    private let fds: [Int32]

    private static let debug = ProcessInfo.processInfo.environment["LP_MLV_DEBUG"] != nil

    struct OpenError: LocalizedError { let errorDescription: String? }

    init(path: String) throws {
        // Chunk files: NAME.MLV, NAME.M00, NAME.M01, …
        var paths = [path]
        let base = (path as NSString).deletingPathExtension
        let upper = (path as NSString).pathExtension == (path as NSString).pathExtension.uppercased()
        for i in 0..<100 {
            let ext = String(format: upper ? "M%02d" : "m%02d", i)
            let p = base + "." + ext
            guard FileManager.default.fileExists(atPath: p) else { break }
            paths.append(p)
        }
        var fds: [Int32] = []
        var total: Int64 = 0
        for p in paths {
            let fd = Darwin.open(p, O_RDONLY)
            if fd < 0 { if fds.isEmpty { throw OpenError(errorDescription: "Couldn't open the file (\(String(cString: strerror(errno))))") }; break }
            _ = fcntl(fd, F_RDAHEAD, 1)
            fds.append(fd)
            var st = stat()
            if fstat(fd, &st) == 0 { total += Int64(st.st_size) }
        }
        self.fds = fds
        fileSize = total
        chunkCount = fds.count

        var guid: UInt64?
        var videoClass = 0, audioClass = 0
        var fpsN = 0, fpsD = 1
        var xRes = 0, yRes = 0, bpp = 14, black = 2048, white = 15000, cfa: UInt32 = 0x02010100
        var matrix: [Double] = []
        var vidf: [(num: UInt32, ref: FrameRef)] = []
        var audf: [(num: UInt32, ts: UInt64, ref: FrameRef)] = []
        var channels = 0, rate = 0, abits = 16
        var camera = "", serial = "", lens = "", focal = 0, aperture = 0, iso = 0, shutter: Int64 = 0
        var wbMode = -1, kelvin = 0
        var recorded: Date?
        var version = ""
        var sensor: (Int, Int)?
        var binning: (Int, Int)?

        func cstr(_ d: Data, _ off: Int, _ len: Int) -> String {
            guard off + len <= d.count else { return "" }
            let bytes = d[d.startIndex + off ..< d.startIndex + off + len].prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        }

        for (fi, fd) in fds.enumerated() {
            var st = stat()
            fstat(fd, &st)
            let end = Int64(st.st_size)
            var pos: Int64 = 0
            var header = [UInt8](repeating: 0, count: 64)
            while pos + 16 <= end {
                let n = pread(fd, &header, 64, off_t(pos))
                guard n >= 16 else { break }
                let type = String(bytes: header[0..<4], encoding: .ascii) ?? "????"
                let size = Int64(Self.u32(header, 4))
                if size < 16 || pos + size > end {
                    if Self.debug { NSLog("mlv: chunk %d: bad block %@ size %lld at %lld (end %lld)", fi, type, size, pos, end) }
                    break
                }
                switch type {
                case "VIDF":
                    let num = Self.u32(header, 16)
                    let space = Int64(Self.u32(header, 28))
                    let dataSize = size - 32 - space
                    if dataSize > 0 { vidf.append((num, FrameRef(file: fd, offset: pos + 32 + space, size: Int(dataSize)))) }
                case "AUDF":
                    let num = Self.u32(header, 16)
                    let ts = Self.u64(header, 8)
                    let space = Int64(Self.u32(header, 20))
                    let dataSize = size - 24 - space
                    if dataSize > 0 { audf.append((num, ts, FrameRef(file: fd, offset: pos + 24 + space, size: Int(dataSize)))) }
                case "MLVI", "RAWI", "RAWC", "WAVI", "WBAL", "IDNT", "EXPO", "LENS", "RTCI", "VERS":
                    // Small metadata blocks: read whole.
                    var d = Data(count: Int(min(size, 4096)))
                    let got = d.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, off_t(pos)) }
                    guard got == d.count else { break }
                    let b = [UInt8](d)
                    switch type {
                    case "MLVI" where b.count >= 52:
                        let g = Self.u64(b, 16)
                        if guid == nil { guid = g }
                        if fi == 0 {
                            version = cstr(d, 8, 8)
                            videoClass = Int(Self.u16(b, 32)); audioClass = Int(Self.u16(b, 34))
                            fpsN = Int(Self.u32(b, 44)); fpsD = Int(Self.u32(b, 48))
                        }
                    case "RAWI" where b.count >= 180:
                        xRes = Int(Self.u16(b, 16)); yRes = Int(Self.u16(b, 18))
                        let ri = 20
                        bpp = Int(Self.u32(b, ri + 24))
                        black = Int(Self.u32(b, ri + 28))
                        white = Int(Self.u32(b, ri + 32))
                        cfa = Self.u32(b, ri + 76)
                        matrix = (0..<9).map { k in
                            let num = Double(Int32(bitPattern: Self.u32(b, ri + 84 + k * 8)))
                            let den = Double(Int32(bitPattern: Self.u32(b, ri + 88 + k * 8)))
                            return den != 0 ? num / den : 0
                        }
                    case "RAWC" where b.count >= 32:
                        sensor = (Int(Self.u16(b, 16)), Int(Self.u16(b, 18)))
                        let bx = Int(b[24]), sx = Int(b[25]), by = Int(b[26]), sy = Int(b[27])
                        if bx + sx > 0 && by + sy > 0 { binning = (bx + sx, by + sy) }
                    case "WAVI" where b.count >= 32:
                        channels = Int(Self.u16(b, 18)); rate = Int(Self.u32(b, 20)); abits = Int(Self.u16(b, 30))
                    case "WBAL" where b.count >= 24:
                        wbMode = Int(Self.u32(b, 16)); kelvin = Int(Self.u32(b, 20))
                    case "IDNT" where b.count >= 84:
                        camera = cstr(d, 16, 32); serial = cstr(d, 52, 32)
                    case "EXPO" where b.count >= 40:
                        iso = Int(Self.u32(b, 20))
                        shutter = Int64(bitPattern: Self.u64(b, 32))
                    case "LENS" where b.count >= 64:
                        focal = Int(Self.u16(b, 16)); aperture = Int(Self.u16(b, 20))
                        lens = cstr(d, 32, 32)
                    case "RTCI" where b.count >= 34:
                        var c = DateComponents()
                        c.second = Int(Self.u16(b, 16)); c.minute = Int(Self.u16(b, 18)); c.hour = Int(Self.u16(b, 20))
                        c.day = Int(Self.u16(b, 22)); c.month = Int(Self.u16(b, 24)) + 1; c.year = Int(Self.u16(b, 26)) + 1900
                        if recorded == nil { recorded = Calendar.current.date(from: c) }
                    default: break
                    }
                default: break
                }
                pos += size
            }
        }

        guard xRes > 0, yRes > 0 else { throw OpenError(errorDescription: "Not a Magic Lantern raw video (no RAWI block).") }
        guard !vidf.isEmpty else { throw OpenError(errorDescription: "This MLV file has no video frames.") }
        if videoClass & 0x40 != 0 || videoClass & 0x80 != 0 {
            throw OpenError(errorDescription: "Delta / LZMA-compressed MLV isn't supported (only uncompressed and lossless).")
        }
        if videoClass & 0x0F != 0x01 { throw OpenError(errorDescription: "Not a raw MLV (video class \(videoClass)).") }

        width = xRes
        height = yRes
        bitsPerPixel = bpp
        compression = videoClass & 0x20 != 0 ? .lj92 : .none
        cfaPattern = cfa
        colorMatrix = matrix.count == 9 && matrix.contains(where: { $0 != 0 }) ? matrix
            : [0.6461, -0.0907, -0.0882, -0.4300, 1.2184, 0.2378, -0.0819, 0.1944, 0.5931]   // Canon 5D Mark III
        fpsNum = fpsN > 0 ? fpsN : 24000
        fpsDen = fpsD > 0 && fpsN > 0 ? fpsD : 1000
        frameRate = Double(fpsNum) / Double(fpsDen)

        // Frames by frame number; gaps (skipped frames) repeat the previous frame.
        vidf.sort { $0.num < $1.num }
        let first = vidf.first!.num
        let span = Int(vidf.last!.num - first) + 1
        var table = [FrameRef?](repeating: nil, count: min(span, vidf.count * 4 + 16))
        for v in vidf { let i = Int(v.num - first); if i < table.count { table[i] = v.ref } }
        var last: FrameRef?
        for i in table.indices { if let r = table[i] { last = r } else { table[i] = last } }
        frames = table
        frameCount = table.count

        // Levels: some lossless modes record at a lower bit depth than RAWI states; scale the levels down to match.
        var blk = black, wht = white
        if compression == .lj92, let r = vidf.first?.ref, let p = Self.probe(r) {
            let maxv = (1 << p.precision) - 1
            while wht > maxv + maxv / 16 && wht > 0 { wht >>= 1; blk >>= 1 }
        }
        if wht <= blk { wht = blk + 1 }
        blackLevel = blk
        whiteLevel = wht

        // Audio: AUDF payloads in frame-number order, played back to back from the clip's start.
        if audioClass != 0, channels > 0, rate > 0, abits == 16 {
            audf.sort { $0.num < $1.num }
            var chunks: [(FrameRef, Int64)] = []
            var bytes: Int64 = 0
            for a in audf { chunks.append((a.ref, bytes)); bytes += Int64(a.ref.size) }
            audioChunks = chunks
            audioByteCount = bytes
            audioChannels = channels
            audioSampleRate = rate
            audioBitsPerSample = abits
        } else {
            audioChunks = []; audioByteCount = 0; audioChannels = 0; audioSampleRate = 0; audioBitsPerSample = 0
        }

        cameraName = camera; cameraSerial = serial; lensName = lens; focalLength = focal; self.aperture = aperture
        self.iso = iso; shutterMicroseconds = shutter; self.wbMode = wbMode; wbKelvin = kelvin; self.recorded = recorded
        versionString = version; sensorSize = sensor; self.binning = binning
        if Self.debug {
            NSLog("mlv: %dx%d %d-bit %@ black %d white %d, %d frames (%d blocks) @ %.3f, audio %d ch %d Hz %lld bytes, %d chunk(s)",
                  width, height, bpp, compression.rawValue, blackLevel, whiteLevel, frameCount, vidf.count, frameRate,
                  audioChannels, audioSampleRate, audioByteCount, chunkCount)
        }
    }

    deinit { for fd in fds { Darwin.close(fd) } }

    /// Duration in seconds.
    var duration: Double { Double(frameCount) / frameRate }

    private static func probe(_ r: FrameRef) -> lp_lj92_info? {
        var head = [UInt8](repeating: 0, count: min(r.size, 4096))
        guard pread(r.file, &head, head.count, off_t(r.offset)) == head.count else { return nil }
        var info = lp_lj92_info()
        return lp_lj92_probe(head, head.count, &info) == 0 ? info : nil
    }

    // MARK: Frames

    /// Reads and decodes timeline frame `index` into `out` (width·height samples, row-major Bayer).
    /// `scratch` is reused between calls by one worker. Any thread.
    func decodeFrame(_ index: Int, into out: UnsafeMutablePointer<UInt16>, scratch: inout [UInt8]) -> Bool {
        guard index >= 0, index < frames.count, let r = frames[index] else { return false }
        if scratch.count < r.size + 8 { scratch = [UInt8](repeating: 0, count: r.size + 64 * 1024) }
        let got = scratch.withUnsafeMutableBytes { pread(r.file, $0.baseAddress, r.size, off_t(r.offset)) }
        guard got == r.size else { return false }
        let count = width * height
        return scratch.withUnsafeBytes { raw -> Bool in
            let p = raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
            switch compression {
            case .lj92:
                var info = lp_lj92_info()
                guard lp_lj92_probe(p, r.size, &info) == 0 else { return false }
                let samples = Int(info.width) * Int(info.height) * Int(info.components)
                if samples == count { return lp_lj92_decode(p, r.size, out, count) == 0 }
                // Unusual shape: decode to a temporary buffer and copy what fits.
                let tmp = UnsafeMutablePointer<UInt16>.allocate(capacity: samples)
                defer { tmp.deallocate() }
                guard lp_lj92_decode(p, r.size, tmp, samples) == 0 else { return false }
                out.update(from: tmp, count: min(samples, count))
                if samples < count { (out + samples).update(repeating: UInt16(blackLevel), count: count - samples) }
                return true
            case .none:
                return lp_mlv_unpack(p, r.size, Int32(bitsPerPixel), out, count) == 0
            }
        }
    }

    // MARK: Audio

    /// Reads interleaved 16-bit samples from sample frame `from` and converts them to Float32. Returns frames read.
    func readAudio(from: Int64, frames count: Int, into out: UnsafeMutablePointer<Float>) -> Int {
        guard audioChannels > 0, count > 0 else { return 0 }
        let frameBytes = Int64(audioChannels * 2)
        var byte = from * frameBytes
        let endByte = min(audioByteCount, byte + Int64(count) * frameBytes)
        guard byte < endByte else { return 0 }
        // First chunk containing `byte` (binary search on start offsets).
        var lo = 0, hi = audioChunks.count - 1
        while lo < hi { let mid = (lo + hi + 1) / 2; if audioChunks[mid].startByte <= byte { lo = mid } else { hi = mid - 1 } }
        var written = 0       // samples (not frames)
        var buf = [Int16](repeating: 0, count: 0)
        var ci = lo
        while byte < endByte && ci < audioChunks.count {
            let c = audioChunks[ci]
            let inChunk = byte - c.startByte
            let n = Int(min(Int64(c.ref.size) - inChunk, endByte - byte))
            if n <= 0 { ci += 1; continue }
            if buf.count < n / 2 + 1 { buf = [Int16](repeating: 0, count: n / 2 + 1) }
            let got = buf.withUnsafeMutableBytes { pread(c.ref.file, $0.baseAddress, n, off_t(c.ref.offset + inChunk)) }
            guard got == n else { break }
            for i in 0..<(n / 2) { out[written + i] = Float(Int16(littleEndian: buf[i])) * (1.0 / 32768.0) }
            written += n / 2
            byte += Int64(n)
            ci += 1
        }
        return written / audioChannels
    }

    // MARK: Little-endian helpers

    private static func u16(_ b: [UInt8], _ o: Int) -> UInt16 { UInt16(b[o]) | UInt16(b[o + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
    }
    private static func u64(_ b: [UInt8], _ o: Int) -> UInt64 { UInt64(u32(b, o)) | UInt64(u32(b, o + 4)) << 32 }
}
