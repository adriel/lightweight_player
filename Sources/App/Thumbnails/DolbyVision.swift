import CoreGraphics
import CoreVideo
import Foundation

/// Dolby Vision profile 5 → SDR for seek-bar thumbnails.
///
/// Profile 5 frames are IPTPQc2 plus a per-frame RPU (reshaping curves and colour matrices), not Y'CbCr. VideoToolbox
/// decodes them and attaches the RPU (`DolbyVisionRPUData`), but only the screen's display path applies it: pixel
/// transfer sessions and Core Image convert the frame as if it were BT.2020 (green/purple). So this parses the RPU
/// (the profile 5 subset of FFmpeg's dovi_rpudec.c, whose parser isn't exported) and applies it the way libplacebo
/// does: reshape each component, IPT → L'M'S', PQ → linear LMS, LMS → BT.2020, then tone-map to BT.709 SDR.
enum DolbyVision {
    struct Curve {
        var pivots: [Double] = [0, 1]               // normalised to the base layer's code range
        var pieces: [Piece] = [.poly([0, 1])]       // identity
        enum Piece { case poly([Double]), mmr(constant: Double, coef: [[Double]]) }
    }
    struct RPU {
        var curves = [Curve(), Curve(), Curve()]
        // Standard profile 5 values (used when the RPU has no colour metadata).
        var yccToRGB: [Double] = [1, 0.0975689, 0.205226, 1, -0.1138760, 0.133217, 1, 0.0326151, -0.676887]
        var offset: [Double] = [0, 0.5, 0.5]
        var rgbToLMS: [Double] = [1.0425415, -0.0213013, -0.0213013, -0.0213013, 1.0425415, -0.0213013, -0.0213013, -0.0213013, 1.0425415]
    }

    // MARK: RPU parsing

    private struct Bits {
        let b: [UInt8]; var pos = 0
        var left: Int { b.count * 8 - pos }
        mutating func u(_ n: Int) throws -> UInt64 {
            guard n <= left else { throw CocoaError(.coderReadCorrupt) }
            var v: UInt64 = 0
            for _ in 0..<n { v = v << 1 | UInt64(b[pos >> 3] >> (7 - UInt8(pos & 7)) & 1); pos += 1 }
            return v
        }
        mutating func flag() throws -> Bool { try u(1) == 1 }
        mutating func ue() throws -> UInt64 {
            var zeros = 0
            while try u(1) == 0 { zeros += 1; guard zeros < 32 else { throw CocoaError(.coderReadCorrupt) } }
            return (1 << UInt64(zeros)) - 1 + (try u(zeros))
        }
        mutating func se() throws -> Int64 { let v = Int64(try ue()); return v & 1 == 1 ? (v + 1) / 2 : -(v / 2) }
        mutating func s(_ n: Int) throws -> Int64 { let v = Int64(try u(n)); return v >= 1 << (n - 1) ? v - (1 << n) : v }
    }

    /// `data`: the frame's DolbyVisionRPUData attachment (RPU payload, optionally with the 0x19 prefix).
    static func parse(_ data: Data) -> RPU? {
        var raw = [UInt8](data)
        // Drop emulation-prevention bytes (00 00 03) in case they're still there.
        var clean: [UInt8] = []; clean.reserveCapacity(raw.count)
        var zeros = 0
        for x in raw { if zeros >= 2 && x == 3 { zeros = 0; continue }; clean.append(x); zeros = x == 0 ? zeros + 1 : 0 }
        raw = clean
        if raw.first == 0x19 { raw.removeFirst() }
        var g = Bits(b: raw)
        do {
            guard try g.u(6) == 2 else { return nil }                   // rpu_type
            let format = try g.u(11)
            _ = try g.u(4); _ = try g.u(4)                              // vdr_rpu_profile, level
            guard try g.flag() else { return nil }                         // vdr_seq_info_present: needed (no earlier state)
            _ = try g.flag()                                            // chroma_resampling_explicit_filter_flag
            let coefType = try g.u(2)
            guard coefType <= 1 else { return nil }
            let log2Denom = coefType == 0 ? Int(try g.ue()) : 32
            guard coefType == 1 || (13...32).contains(log2Denom) else { return nil }
            _ = try g.u(2); _ = try g.flag()                            // vdr_rpu_normalized_idc, bl_video_full_range_flag
            var blDepth = 10
            if format & 0x700 == 0 {
                blDepth = Int(try g.ue()) + 8
                _ = try g.ue(); _ = try g.ue()                          // el / vdr bit depth
                _ = try g.flag(); _ = try g.u(3); _ = try g.flag(); _ = try g.flag()
            }
            guard (8...16).contains(blDepth) else { return nil }
            let dmPresent = try g.flag()
            guard try !g.flag() else { return nil }                     // use_prev_vdr_rpu: nothing to go on
            _ = try g.ue()                                              // vdr_rpu_id
            _ = try g.ue(); _ = try g.ue()                              // mapping colour space, chroma format
            func coef() throws -> Double {
                if coefType == 1 { return Double(Float(bitPattern: UInt32(try g.u(32)))) }
                let i = try g.se(), f = try g.u(log2Denom)
                return Double(i) + Double(f) / Double(UInt64(1) << UInt64(log2Denom))
            }
            var rpu = RPU()
            let maxCode = Double((1 << blDepth) - 1)
            for c in 0..<3 {
                let n = Int(try g.ue()) + 2
                guard n <= 9 else { return nil }
                var p = 0, piv: [Double] = []
                for _ in 0..<n { p += Int(try g.u(blDepth)); piv.append(Double(min(p, 65535)) / maxCode) }
                rpu.curves[c].pivots = piv
            }
            // Profile 5 has no enhancement layer, so no NLQ data.
            _ = try g.ue(); _ = try g.ue()                              // num_x/y_partitions_minus1
            for c in 0..<3 {
                var pieces: [Curve.Piece] = []
                for _ in 0..<(rpu.curves[c].pivots.count - 1) {
                    switch try g.ue() {
                    case 0:                                             // polynomial
                        let order = Int(try g.ue()) + 1
                        guard order <= 2 else { return nil }
                        if order == 1, try g.flag() { return nil }      // linear_interp_flag: not supported
                        pieces.append(.poly(try (0...order).map { _ in try coef() }))
                    case 1:                                             // MMR
                        let order = Int(try g.u(2)) + 1
                        guard order <= 3 else { return nil }
                        let k = try coef()
                        pieces.append(.mmr(constant: k, coef: try (0..<order).map { _ in try (0..<7).map { _ in try coef() } }))
                    default: return nil
                    }
                }
                rpu.curves[c].pieces = pieces
            }
            if dmPresent {
                _ = try g.ue(); _ = try g.ue(); _ = try g.ue()          // affected / current dm id, scene_refresh_flag
                rpu.yccToRGB = try (0..<9).map { _ in Double(try g.s(16)) / 8192 }
                rpu.offset = try (0..<3).map { _ in Double(try g.u(32)) / Double(1 << 28) }
                rpu.rgbToLMS = try (0..<9).map { _ in Double(try g.s(16)) / 16384 }
            }
            return rpu
        } catch {
            return nil
        }
    }

    // MARK: Conversion

    private static func reshape(_ curve: Curve, _ v: Double, _ a: Double, _ b: Double, _ c: Double) -> Double {
        let piv = curve.pivots
        let x = min(max(v, piv.first!), piv.last!)
        var i = 0
        while i < curve.pieces.count - 1 && x >= piv[i + 1] { i += 1 }
        switch curve.pieces[i] {
        case .poly(let k):
            var r = 0.0, p = 1.0
            for q in k { r += q * p; p *= x }
            return min(max(r, 0), 1)
        case .mmr(let k, let coef):
            // Terms a, b, c, ab, ac, bc, abc, each raised to the order (libplacebo's packing).
            let ab = a * b, ac = a * c, bc = b * c, abc = ab * c
            var r = k
            var p0 = 1.0, p1 = 1.0, p2 = 1.0, p3 = 1.0, p4 = 1.0, p5 = 1.0, p6 = 1.0
            for row in coef {
                p0 *= a; p1 *= b; p2 *= c; p3 *= ab; p4 *= ac; p5 *= bc; p6 *= abc
                r += row[0] * p0 + row[1] * p1 + row[2] * p2 + row[3] * p3 + row[4] * p4 + row[5] * p5 + row[6] * p6
            }
            return min(max(r, 0), 1)
        }
    }

    /// A curve that depends only on its own component (no MMR piece) as a table over the 10-bit codes.
    private static func table(_ curve: Curve) -> [Double]? {
        guard !curve.pieces.contains(where: { if case .mmr = $0 { return true }; return false }) else { return nil }
        return (0..<1024).map { reshape(curve, Double($0) / 1023, 0, 0, 0) }
    }

    /// PQ signal → nits, tabulated (4097 points, linear interpolation in between).
    private static let pqTable: [Double] = (0...4096).map { k in
        let p = pow(Double(k) / 4096, 1 / 78.84375)
        return 10000 * pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578)
    }
    private static func pq(_ e: Double) -> Double {
        let x = min(max(e, 0), 1) * 4096, i = min(Int(x), 4095), f = x - Double(i)
        return pqTable[i] + (pqTable[i + 1] - pqTable[i]) * f
    }
    /// Linear 0…1 → 8-bit sRGB, tabulated.
    private static let srgbTable: [UInt8] = (0...4096).map { k in
        let c = Double(k) / 4096
        return UInt8((c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055) * 255 + 0.5)
    }
    private static func srgb(_ v: Double) -> UInt8 { srgbTable[Int(min(max(v, 0), 1) * 4096 + 0.5)] }

    private static let lmsToRGB: [Double] = [3.06441879, -2.16597676, 0.10155818,
                                              -0.65612108, 1.78554118, -0.12943749,
                                              0.01736321, -0.04725154, 1.03004253]

    private static func multiply(_ a: [Double], _ b: [Double]) -> [Double] {
        (0..<9).map { k in let r = k / 3, c = k % 3; return a[r * 3] * b[c] + a[r * 3 + 1] * b[3 + c] + a[r * 3 + 2] * b[6 + c] }
    }

    private static func invert(_ m: [Double]) -> [Double] {
        let (a, b, c, d, e, f, g, h, i) = (m[0], m[1], m[2], m[3], m[4], m[5], m[6], m[7], m[8])
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g
        let det = a * A + b * B + c * C
        guard abs(det) > 1e-12 else { return [1, 0, 0, 0, 1, 0, 0, 0, 1] }
        return [A, -(b * i - c * h), b * f - c * e,
                B, a * i - c * g, -(a * f - c * d),
                C, -(a * h - b * g), a * e - b * d].map { $0 / det }
    }

    /// `frame`: full-range 10-bit 4:4:4 bi-planar ('xf44'), already at thumbnail size, a plain copy of the decoded
    /// IPT samples. Returns an sRGB image.
    static func image(from frame: CVPixelBuffer, rpu: RPU?) -> CGImage? {
        let rpu = rpu ?? RPU()
        let w = CVPixelBufferGetWidth(frame), h = CVPixelBufferGetHeight(frame)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(frame, 0), let cBase = CVPixelBufferGetBaseAddressOfPlane(frame, 1) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 0), cStride = CVPixelBufferGetBytesPerRowOfPlane(frame, 1)
        // The RPU's rgb_to_lms is the crosstalk part only; LMS → BT.2020 is fixed (libplacebo's pl_ipt_lms2rgb).
        let n = rpu.yccToRGB, off = rpu.offset, lin = multiply(lmsToRGB, invert(rpu.rgbToLMS))
        let tables = rpu.curves.map(table)
        var out = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h {
            let yRow = (yBase + y * yStride).assumingMemoryBound(to: UInt16.self)
            let cRow = (cBase + y * cStride).assumingMemoryBound(to: UInt16.self)
            for x in 0..<w {
                // 10 significant bits in the high bits of each 16-bit sample, full range.
                let c0 = Int(yRow[x] >> 6), c1 = Int(cRow[2 * x] >> 6), c2 = Int(cRow[2 * x + 1] >> 6)
                let s0 = Double(c0) / 1023, s1 = Double(c1) / 1023, s2 = Double(c2) / 1023
                let i = (tables[0]?[c0] ?? reshape(rpu.curves[0], s0, s0, s1, s2)) - off[0]
                let p = (tables[1]?[c1] ?? reshape(rpu.curves[1], s1, s0, s1, s2)) - off[1]
                let t = (tables[2]?[c2] ?? reshape(rpu.curves[2], s2, s0, s1, s2)) - off[2]
                // I'P'T' → L'M'S' → linear LMS (nits) → BT.2020 RGB
                let l = pq(n[0] * i + n[1] * p + n[2] * t)
                let m = pq(n[3] * i + n[4] * p + n[5] * t)
                let s = pq(n[6] * i + n[7] * p + n[8] * t)
                var r = lin[0] * l + lin[1] * m + lin[2] * s
                var g = lin[3] * l + lin[4] * m + lin[5] * s
                var b = lin[6] * l + lin[7] * m + lin[8] * s
                // 100 nits (Dolby Vision's SDR target) → 1.0; linear up to 0.6, then highlights roll off smoothly
                // towards 1, scaled on the brightest channel so hues don't shift.
                r /= 100; g /= 100; b /= 100
                let peak = max(r, g, b)
                if peak > 0.6 {
                    let k = (0.6 + 0.4 * (1 - exp(-(peak - 0.6) / 0.4))) / peak
                    r *= k; g *= k; b *= k
                }
                // BT.2020 → BT.709 primaries
                let r7 = 1.6605 * r - 0.5876 * g - 0.0728 * b
                let g7 = -0.1246 * r + 1.1329 * g - 0.0083 * b
                let b7 = -0.0182 * r - 0.1006 * g + 1.1187 * b
                let o = (y * w + x) * 4
                out[o] = srgb(r7); out[o + 1] = srgb(g7); out[o + 2] = srgb(b7)
            }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
