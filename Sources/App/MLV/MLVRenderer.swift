import Foundation
import Metal
import CoreVideo

/// Develops Magic Lantern Bayer frames on the GPU in one compute pass: black / white level, white balance with
/// neutral highlight clipping, Malvar–He–Cutler demosaic (or 2×2 binning at half size), the camera's colour matrix
/// to Rec.709, a filmic highlight roll-off, and the result written straight into a pooled IOSurface pixel buffer as
/// 8-bit 4:2:0 Y'CbCr (full range, BT.709) — 1.5 bytes per pixel, the same kind of frame a hardware video decoder
/// hands the display layer. Each thread develops one 2×2 output block, so the chroma average is free.
final class MLVRenderer {
    struct Params {
        var dims: SIMD4<UInt32>      // raw width, raw height, output width, output height
        var mode: SIMD4<UInt32>      // half size, red x phase, red y phase, -
        var levels: SIMD4<Float>     // black, 1/(white-black), exposure gain, white point of the curve
        var wb: SIMD4<Float>         // white balance multipliers (smallest = 1)
        var m0: SIMD4<Float>         // camera (white-balanced) → linear Rec.709, rows
        var m1: SIMD4<Float>
        var m2: SIMD4<Float>
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache?
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private let lock = NSLock()

    struct InitError: LocalizedError { let errorDescription: String? }

    init() throws {
        let (device, pipeline) = try Self.compiled()
        guard let q = device.makeCommandQueue() else { throw InitError(errorDescription: "No Metal command queue") }
        self.device = device
        self.pipeline = pipeline
        commandQueue = q
        CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
    }

    /// The kernel is compiled from source once per run (~0.2 s) and shared by every renderer (playback, thumbnails).
    private static let compileLock = NSLock()
    private static var compiledPipeline: (MTLDevice, MTLComputePipelineState)?
    static func compiled() throws -> (MTLDevice, MTLComputePipelineState) {
        compileLock.lock(); defer { compileLock.unlock() }
        if let c = compiledPipeline { return c }
        guard let device = MTLCreateSystemDefaultDevice() else { throw InitError(errorDescription: "No Metal device") }
        let lib = try device.makeLibrary(source: source, options: nil)
        guard let fn = lib.makeFunction(name: "mlv_develop") else { throw InitError(errorDescription: "Metal function missing") }
        let c = (device, try device.makeComputePipelineState(function: fn))
        compiledPipeline = c
        return c
    }

    /// Output size for a raw frame (even, so 4:2:0 chroma lines up).
    static func outputSize(width: Int, height: Int, half: Bool) -> (Int, Int) {
        half ? ((width / 4) * 2, (height / 4) * 2) : ((width / 2) * 2, (height / 2) * 2)
    }

    /// Develops `bayer` (width·height UInt16 samples) into a new pixel buffer. Blocks until the GPU is done
    /// (~1 ms); call from a worker thread.
    func develop(_ bayer: MTLBuffer, params: Params) -> CVPixelBuffer? {
        let w = Int(params.dims.z), h = Int(params.dims.w)
        guard let pb = makeBuffer(w, h), let cache = textureCache else { return nil }
        var yTex: CVMetalTexture?, cTex: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .r8Unorm, w, h, 0, &yTex)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, .rg8Unorm, w / 2, h / 2, 1, &cTex)
        guard let yTex, let cTex, let yt = CVMetalTextureGetTexture(yTex), let ct = CVMetalTextureGetTexture(cTex),
              let cb = commandQueue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return nil }
        var p = params
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(bayer, offset: 0, index: 0)
        enc.setBytes(&p, length: MemoryLayout<Params>.stride, index: 1)
        enc.setTexture(yt, index: 0)
        enc.setTexture(ct, index: 1)
        let tw = pipeline.threadExecutionWidth, th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        enc.dispatchThreads(MTLSize(width: w / 2, height: h / 2, depth: 1), threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1))
        enc.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else { return nil }
        withExtendedLifetime((yTex, cTex)) {}
        return pb
    }

    private func makeBuffer(_ w: Int, _ h: Int) -> CVPixelBuffer? {
        lock.lock(); defer { lock.unlock() }
        if pool == nil || poolSize != (w, h) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 2] as CFDictionary, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return pb
    }

    /// Frees pooled output buffers (e.g. when playback is closed).
    func flushPool() {
        lock.lock(); defer { lock.unlock() }
        if let pool { CVPixelBufferPoolFlush(pool, .excessBuffers) }
        if let textureCache { CVMetalTextureCacheFlush(textureCache, 0) }
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        uint4 dims;     // raw w, raw h, out w, out h
        uint4 mode;     // half, red x phase, red y phase
        float4 levels;  // black, 1/(white-black), exposure gain, curve white
        float4 wb;
        float4 m0, m1, m2;
    };

    // Raw sample, black-subtracted and normalised (1 = clipping). Coordinates are mirrored at the edges by an even
    // amount, so the colour filter phase is kept.
    static inline float S(device const ushort *b, constant Params &p, int x, int y) {
        int w = int(p.dims.x), h = int(p.dims.y);
        x = x < 0 ? -x : (x >= w ? 2 * (w - 1) - x : x);
        y = y < 0 ? -y : (y >= h ? 2 * (h - 1) - y : y);
        x = clamp(x, 0, w - 1); y = clamp(y, 0, h - 1);
        return (float(b[y * w + x]) - p.levels.x) * p.levels.y;
    }

    // Malvar-He-Cutler demosaic at one pixel. Returns camera RGB.
    static float3 mhc(device const ushort *b, constant Params &p, int x, int y) {
        float C = S(b, p, x, y);
        float N = S(b, p, x, y - 1), Sx = S(b, p, x, y + 1), E = S(b, p, x + 1, y), W = S(b, p, x - 1, y);
        float N2 = S(b, p, x, y - 2), S2 = S(b, p, x, y + 2), E2 = S(b, p, x + 2, y), W2 = S(b, p, x - 2, y);
        float D = S(b, p, x - 1, y - 1) + S(b, p, x + 1, y - 1) + S(b, p, x - 1, y + 1) + S(b, p, x + 1, y + 1);
        float H1 = E + W, V1 = N + Sx, H2 = E2 + W2, V2 = N2 + S2;
        bool redRow = ((uint(y) + p.mode.z) & 1) == 0;
        bool redCol = ((uint(x) + p.mode.y) & 1) == 0;
        if (redRow && redCol) {           // R
            return float3(C, (4 * C + 2 * (H1 + V1) - (H2 + V2)) / 8, (6 * C + 2 * D - 1.5 * (H2 + V2)) / 8);
        } else if (!redRow && !redCol) {  // B
            return float3((6 * C + 2 * D - 1.5 * (H2 + V2)) / 8, (4 * C + 2 * (H1 + V1) - (H2 + V2)) / 8, C);
        }
        float hc = (5 * C + 4 * H1 - H2 - D + 0.5 * V2) / 8;   // colour of the horizontal neighbours
        float vc = (5 * C + 4 * V1 - V2 - D + 0.5 * H2) / 8;   // colour of the vertical neighbours
        return redRow ? float3(hc, C, vc) : float3(vc, C, hc);
    }

    // 2x2 cell starting at (x, y) -> one RGB pixel.
    static float3 bin(device const ushort *b, constant Params &p, int x, int y) {
        float a = S(b, p, x, y), c = S(b, p, x + 1, y), d = S(b, p, x, y + 1), e = S(b, p, x + 1, y + 1);
        bool redRow = ((uint(y) + p.mode.z) & 1) == 0;
        bool redCol = ((uint(x) + p.mode.y) & 1) == 0;
        // Which of the four is red: (redCol, redRow) at (x,y); blue is diagonal from red.
        if (redRow && redCol) return float3(a, (c + d) * 0.5, e);
        if (redRow) return float3(c, (a + e) * 0.5, d);
        if (redCol) return float3(d, (a + e) * 0.5, c);
        return float3(e, (c + d) * 0.5, a);
    }

    static float3 develop(float3 cam, constant Params &p) {
        // White balance; clipping every channel at 1 keeps blown highlights neutral instead of magenta.
        float3 c = min(max(cam, 0.0) * p.wb.xyz, 1.0);
        float3 lin = max(float3(dot(p.m0.xyz, c), dot(p.m1.xyz, c), dot(p.m2.xyz, c)), 0.0) * p.levels.z;
        // Extended Reinhard per channel: slope 1 at black, clipping (gain × 1) lands exactly on white.
        float w2 = p.levels.w * p.levels.w;
        float3 t = lin * (1 + lin / w2) / (1 + lin);
        // Display-referred light -> video signal for a BT.709-tagged buffer (shown with a 1.961 gamma).
        return pow(clamp(t, 0.0, 1.0), 1.0 / 1.961);
    }

    kernel void mlv_develop(device const ushort *bayer [[buffer(0)]],
                            constant Params &p [[buffer(1)]],
                            texture2d<float, access::write> yPlane [[texture(0)]],
                            texture2d<float, access::write> cPlane [[texture(1)]],
                            uint2 gid [[thread_position_in_grid]]) {
        uint ow = p.dims.z, oh = p.dims.w;
        if (gid.x * 2 >= ow || gid.y * 2 >= oh) return;
        float3 sum = 0;
        for (uint j = 0; j < 2; j++) {
            for (uint i = 0; i < 2; i++) {
                uint ox = gid.x * 2 + i, oy = gid.y * 2 + j;
                float3 cam = p.mode.x != 0 ? bin(bayer, p, int(ox * 2), int(oy * 2)) : mhc(bayer, p, int(ox), int(oy));
                float3 v = develop(cam, p);
                sum += v;
                yPlane.write(float4(dot(v, float3(0.2126, 0.7152, 0.0722))), uint2(ox, oy));
            }
        }
        float3 a = sum * 0.25;
        float Y = dot(a, float3(0.2126, 0.7152, 0.0722));
        cPlane.write(float4((a.z - Y) / 1.8556 + 0.5, (a.x - Y) / 1.5748 + 0.5, 0, 0), gid);
    }
    """
}

/// Colour science for a clip: white balance from the recorded white-balance setting and the camera's colour matrix.
enum MLVColor {
    /// Kelvin the clip was shot with: Kelvin mode as set, presets by their usual temperature.
    static func kelvin(mode: Int, kelvin: Int) -> Double {
        switch mode {
        case 1: return 5200     // daylight
        case 2: return 6000     // cloudy
        case 3: return 3200     // tungsten
        case 4: return 4000     // fluorescent
        case 5: return 6000     // flash
        case 8: return 7000     // shade
        default: return (2000...15000).contains(kelvin) ? Double(kelvin) : 5500   // Kelvin, auto, custom
        }
    }

    /// CIE xy of a white at `t` kelvin: daylight locus above 4000 K, Planckian locus (Kim et al.) below.
    static func xy(kelvin t: Double) -> (Double, Double) {
        let t = min(25000, max(1667, t))
        if t >= 4000 {
            let x = t <= 7000
                ? -4.6070e9 / (t * t * t) + 2.9678e6 / (t * t) + 0.09911e3 / t + 0.244063
                : -2.0064e9 / (t * t * t) + 1.9018e6 / (t * t) + 0.24748e3 / t + 0.237040
            return (x, -3.000 * x * x + 2.870 * x - 0.275)
        }
        let x = -0.2661239e9 / (t * t * t) - 0.2343589e6 / (t * t) + 0.8776956e3 / t + 0.179910
        let y = t <= 2222
            ? -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
            : -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
        return (x, y)
    }

    /// White-balance multipliers (smallest 1) and the camera → linear Rec.709 matrix (rows sum to 1, so a
    /// white-balanced neutral stays neutral), dcraw-style.
    /// `tint`: -1 (greener) … +1 (more magenta), like a raw converter's tint slider.
    static func matrices(colorMatrix cm: [Double], kelvin: Double, tint: Double = 0) -> (wb: SIMD3<Float>, rows: [SIMD3<Float>]) {
        let xyzToRGB: [Double] = [0.412453, 0.357580, 0.180423, 0.212671, 0.715160, 0.072169, 0.019334, 0.119193, 0.950227]
        // camera ← sRGB(linear) = ColorMatrix (cam ← XYZ) · (XYZ ← sRGB)
        var camRGB = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { for k in 0..<3 { camRGB[i * 3 + j] += cm[i * 3 + k] * xyzToRGB[k * 3 + j] } } }
        for i in 0..<3 {
            let s = camRGB[i * 3] + camRGB[i * 3 + 1] + camRGB[i * 3 + 2]
            if abs(s) > 1e-9 { for j in 0..<3 { camRGB[i * 3 + j] /= s } }
        }
        let inv = invert3(camRGB) ?? [1, 0, 0, 0, 1, 0, 0, 0, 1]
        // Camera response to the scene white; its reciprocal makes that white 1,1,1, which the matrix keeps white.
        let (x, y) = xy(kelvin: kelvin)
        let XYZ: [Double] = [x / y, 1, (1 - x - y) / y]
        var neutral = [Double](repeating: 0, count: 3)
        for i in 0..<3 { for k in 0..<3 { neutral[i] += cm[i * 3 + k] * XYZ[k] } }
        var mul = neutral.map { $0 > 1e-6 ? 1 / $0 : 1 }
        mul[1] *= exp(-0.3 * min(1, max(-1, tint)))       // magenta = less green
        let mn = mul.min() ?? 1
        mul = mul.map { $0 / mn }
        let wb = SIMD3<Float>(Float(mul[0]), Float(mul[1]), Float(mul[2]))
        var rows: [SIMD3<Float>] = []
        for i in 0..<3 {
            let r0 = Float(inv[i * 3]), r1 = Float(inv[i * 3 + 1]), r2 = Float(inv[i * 3 + 2])
            rows.append(SIMD3<Float>(r0, r1, r2))
        }
        return (wb, rows)
    }

    private static func invert3(_ m: [Double]) -> [Double]? {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let A: Double = e * i - f * h, B: Double = f * g - d * i, C: Double = d * h - e * g
        let det: Double = a * A + b * B + c * C
        guard abs(det) > 1e-12 else { return nil }
        let r0: [Double] = [A, c * h - b * i, b * f - c * e]
        let r1: [Double] = [B, a * i - c * g, c * d - a * f]
        let r2: [Double] = [C, b * g - a * h, a * e - b * d]
        return (r0 + r1 + r2).map { $0 / det }
    }
}

/// A clip plus its GPU renderer: turns timeline frame numbers into finished pixel buffers. Thread-safe; each call
/// decodes on the calling thread (one core) and develops on the GPU, so callers run several at once for speed.
final class MLVDeveloper {
    let clip: MLVClip
    let renderer: MLVRenderer
    /// White balance the clip was shot with (kelvin; tint 0).
    let asShotKelvin: Double
    /// White balance in use.
    var whiteBalance: (kelvin: Double, tint: Double) { lock.lock(); defer { lock.unlock() }; return wb }
    private var wb: (kelvin: Double, tint: Double)
    private var base: MLVRenderer.Params
    private let lock = NSLock()
    private var spare: [Workspace] = []

    /// One frame's Bayer samples (GPU-visible, written by the decoder) and the compressed-frame read buffer.
    private final class Workspace {
        let bayer: MTLBuffer
        var scratch: [UInt8] = []
        init(_ b: MTLBuffer) { bayer = b }
    }

    /// Exposure: linear gain before the highlight roll-off; raw clipping (1.0 × gain) lands on display white.
    /// 1.6 puts a typical DSLR raw's middle grey (~3 stops below clipping) at ~18% display light.
    static let exposureGain: Float = 1.6

    init(clip: MLVClip) throws {
        self.clip = clip
        renderer = try MLVRenderer()
        asShotKelvin = MLVColor.kelvin(mode: clip.wbMode, kelvin: clip.wbKelvin)
        wb = (asShotKelvin, 0)
        let (mul, rows) = MLVColor.matrices(colorMatrix: clip.colorMatrix, kelvin: asShotKelvin)
        // Position of red in the 2×2 pattern (cfa_pattern bytes: 0 = red, 1 = green, 2 = blue).
        let red = (0..<4).first { (clip.cfaPattern >> (8 * UInt32($0))) & 0xFF == 0 } ?? 0
        let g = Self.exposureGain
        base = MLVRenderer.Params(
            dims: SIMD4(UInt32(clip.width), UInt32(clip.height), 0, 0),
            mode: SIMD4(0, UInt32(red & 1), UInt32(red >> 1), 0),
            levels: SIMD4(Float(clip.blackLevel), 1 / Float(clip.whiteLevel - clip.blackLevel), g, g),
            wb: SIMD4(mul, 0), m0: SIMD4(rows[0], 0), m1: SIMD4(rows[1], 0), m2: SIMD4(rows[2], 0))
    }

    /// Frames developed from now on use this white balance. Any thread.
    func setWhiteBalance(kelvin: Double, tint: Double) {
        let (mul, _) = MLVColor.matrices(colorMatrix: clip.colorMatrix, kelvin: kelvin, tint: tint)
        lock.lock()
        wb = (kelvin, tint)
        base.wb = SIMD4(mul, 0)
        lock.unlock()
    }

    func outputSize(half: Bool) -> CGSize {
        let (w, h) = MLVRenderer.outputSize(width: clip.width, height: clip.height, half: half)
        return CGSize(width: w, height: h)
    }

    /// Decodes and develops timeline frame `index`; nil if the frame can't be read or decoded. Any thread.
    func frame(_ index: Int, half: Bool) -> CVPixelBuffer? {
        guard let ws = workspace() else { return nil }
        defer { lock.lock(); spare.append(ws); lock.unlock() }
        let ok = clip.decodeFrame(index, into: ws.bayer.contents().assumingMemoryBound(to: UInt16.self), scratch: &ws.scratch)
        guard ok else { return nil }
        lock.lock(); var p = base; lock.unlock()
        let (w, h) = MLVRenderer.outputSize(width: clip.width, height: clip.height, half: half)
        p.dims.z = UInt32(w); p.dims.w = UInt32(h)
        p.mode.x = half ? 1 : 0
        return renderer.develop(ws.bayer, params: p)
    }

    private func workspace() -> Workspace? {
        lock.lock()
        if let w = spare.popLast() { lock.unlock(); return w }
        lock.unlock()
        guard let b = renderer.device.makeBuffer(length: clip.width * clip.height * 2, options: .storageModeShared) else { return nil }
        return Workspace(b)
    }

    /// Frees spare decode buffers and pooled output frames.
    func trim() {
        lock.lock(); spare.removeAll(); lock.unlock()
        renderer.flushPool()
    }
}
