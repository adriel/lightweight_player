#import "LPBrawClip.h"
#import <Metal/Metal.h>
#import <CoreVideo/CVMetalTextureCache.h>
#import <VideoToolbox/VideoToolbox.h>
#include <atomic>
#include <mutex>

// Blackmagic's dispatch shim (permissive licence, vendored in Sources/CLibs/BlackmagicRaw): loads
// BlackmagicRawAPI.framework from a folder at run time, so nothing proprietary is linked or shipped.
#include "BlackmagicRawAPI.h"
#include "BlackmagicRawAPIDispatch.cpp"

static NSString *const LPBrawErrorDomain = @"LPBraw";

static NSError *LPBrawError(NSString *message) {
    return [NSError errorWithDomain:LPBrawErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

#pragma mark - Framework discovery

/// Every installed copy of the framework (folder that contains BlackmagicRawAPI.framework, version, owner name).
static const NSInteger LPMaxMajorVersion = 5;

/// Stops added to the clip's exposure for the HDR look (see ReadComplete).
static const float LPHDRExposureLift = 1.5f;

struct LPBrawFramework { NSString *dir; NSString *version; long long build; NSString *owner; };

static LPBrawFramework LPFindFramework(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *env = NSProcessInfo.processInfo.environment[@"LP_BRAW_SDK"];
    if (env.length) [dirs addObject:env];
    if (NSString *own = NSBundle.mainBundle.privateFrameworksPath) [dirs addObject:own];
    // Apps that bundle it: Blackmagic RAW Player / Speed Test, DaVinci Resolve, Blackmagic Camera Setup, third-party
    // BRAW tools… Scan /Applications and one folder level below (Blackmagic installs into sub-folders).
    for (NSString *root in @[@"/Applications", [NSHomeDirectory() stringByAppendingPathComponent:@"Applications"]]) {
        for (NSString *name in [fm contentsOfDirectoryAtPath:root error:nil] ?: @[]) {
            NSString *p = [root stringByAppendingPathComponent:name];
            if ([name.pathExtension isEqualToString:@"app"]) {
                [dirs addObject:[p stringByAppendingPathComponent:@"Contents/Frameworks"]];
            } else {
                BOOL isDir = NO;
                if (![fm fileExistsAtPath:p isDirectory:&isDir] || !isDir) continue;
                for (NSString *sub in [fm contentsOfDirectoryAtPath:p error:nil] ?: @[]) {
                    if ([sub.pathExtension isEqualToString:@"app"])
                        [dirs addObject:[[p stringByAppendingPathComponent:sub] stringByAppendingPathComponent:@"Contents/Frameworks"]];
                }
            }
        }
    }
    [dirs addObject:@"/Applications/Blackmagic RAW/Blackmagic RAW SDK/Mac/Libraries"];

    LPBrawFramework best = {nil, nil, -1, nil};
    for (NSString *dir in dirs) {
        NSString *fw = [dir stringByAppendingPathComponent:@"BlackmagicRawAPI.framework"];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[fw stringByAppendingPathComponent:@"Resources/Info.plist"]];
        if (!info) info = [NSDictionary dictionaryWithContentsOfFile:[fw stringByAppendingPathComponent:@"Versions/A/Resources/Info.plist"]];
        if (!info) continue;
        long long build = [info[@"CFBundleVersion"] longLongValue];
        // The vendored header matches the 3.x–5.x interfaces. 6.0 changed the callback interface (calling it
        // crashes), so newer majors are skipped until the header is updated from a newer SDK.
        NSInteger major = [[info[@"CFBundleShortVersionString"] componentsSeparatedByString:@"."].firstObject integerValue];
        if (major > LPMaxMajorVersion) continue;
        if (env.length && [dir isEqualToString:env]) build = LLONG_MAX;       // explicit choice wins
        if (build <= best.build) continue;
        NSString *owner = @"Blackmagic RAW SDK";
        NSRange r = [dir rangeOfString:@".app/"];
        if (r.location != NSNotFound) owner = [[dir substringToIndex:r.location] lastPathComponent];
        best = {dir, info[@"CFBundleShortVersionString"] ?: @"?", build, owner};
    }
    return best;
}

static const LPBrawFramework &LPFramework(void) {
    static LPBrawFramework fw;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fw = LPFindFramework(); });
    return fw;
}

static IBlackmagicRawFactory *LPFactory(void) {
    static IBlackmagicRawFactory *factory = nullptr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *dir = LPFramework().dir;
        if (dir) factory = CreateBlackmagicRawFactoryInstanceFromPath((__bridge CFStringRef)dir);
    });
    return factory;
}

static BlackmagicRawResolutionScale LPScale(LPBrawScale s) {
    switch (s) {
        case LPBrawScaleHalf: return blackmagicRawResolutionScaleHalf;
        case LPBrawScaleQuarter: return blackmagicRawResolutionScaleQuarter;
        case LPBrawScaleEighth: return blackmagicRawResolutionScaleEighth;
        default: return blackmagicRawResolutionScaleFull;
    }
}

static NSString *LPVariantString(const Variant &v) {
    switch (v.vt) {
        case blackmagicRawVariantTypeU8: return [NSString stringWithFormat:@"%u", (unsigned)v.uiVal & 0xFF];
        case blackmagicRawVariantTypeS16: return [NSString stringWithFormat:@"%d", v.iVal];
        case blackmagicRawVariantTypeU16: return [NSString stringWithFormat:@"%u", v.uiVal];
        case blackmagicRawVariantTypeS32: return [NSString stringWithFormat:@"%d", v.intVal];
        case blackmagicRawVariantTypeU32: return [NSString stringWithFormat:@"%u", v.uintVal];
        case blackmagicRawVariantTypeFloat32: return [NSString stringWithFormat:@"%g", v.fltVal];
        case blackmagicRawVariantTypeString: return v.bstrVal ? [(__bridge NSString *)v.bstrVal copy] : nil;
        default: return nil;
    }
}

#pragma mark - Decoder callback

@class LPBrawClip;

struct LPJob {
    int64_t index;
    BlackmagicRawResolutionScale scale;
    IBlackmagicRawClipProcessingAttributes *attributes;   // look override (not owned), or null = clip metadata
    bool hdr;                                              // half-float PQ output, converted to 10-bit 4:2:0
    void (^completion)(CVPixelBufferRef, int64_t);
    dispatch_group_t group;             // the clip's in-flight group (close() waits on it)
};

/// Hands the frame (or nil) to the caller and ends the job. Never touches the clip object, so it's safe from
/// GPU completion handlers that may outlive it.
static void LPFinish(LPJob *job, CVPixelBufferRef frame) {
    dispatch_group_t group = job->group;
    job->completion(frame, job->index);
    delete job;
    dispatch_group_leave(group);
}

@interface LPBrawClip ()
- (void)processed:(IBlackmagicRawProcessedImage *)image job:(LPJob *)job;
@end

class LPCallback final : public IBlackmagicRawCallback {
public:
    // Unretained: the clip flushes every job in close() (also from dealloc) before it goes away.
    __unsafe_unretained LPBrawClip *owner = nil;

    void ReadComplete(IBlackmagicRawJob *readJob, HRESULT result, IBlackmagicRawFrame *frame) override {
        LPJob *job = nullptr;
        readJob->GetUserData((void **)&job);
        readJob->Release();
        IBlackmagicRawJob *process = nullptr;
        if (result == S_OK) result = frame->SetResolutionScale(job->scale);
        if (result == S_OK) result = frame->SetResourceFormat(job->hdr ? blackmagicRawResourceFormatRGBAF16 : blackmagicRawResourceFormatBGRAU8);
        // HDR: Blackmagic's Rec.2100 rendering sits ~2 stops below its own SDR ones (measured: median 0.045 vs ~0.18
        // of reference white), so it looks dim next to SDR. Lift it 1.5 stops on top of the clip's exposure:
        // midtones then match SDR and highlights go above SDR white (up to ~3× on the SDK sample).
        IBlackmagicRawFrameProcessingAttributes *frameAttrs = nullptr;
        if (result == S_OK && job->hdr && frame->CloneFrameProcessingAttributes(&frameAttrs) == S_OK && frameAttrs) {
            Variant ev; VariantInit(&ev);
            if (frameAttrs->GetFrameAttribute(blackmagicRawFrameProcessingAttributeExposure, &ev) == S_OK && ev.vt == blackmagicRawVariantTypeFloat32) {
                ev.fltVal = std::min(5.0f, ev.fltVal + LPHDRExposureLift);
                frameAttrs->SetFrameAttribute(blackmagicRawFrameProcessingAttributeExposure, &ev);
            }
            VariantClear(&ev);
        }
        if (result == S_OK) result = frame->CreateJobDecodeAndProcessFrame(job->attributes, frameAttrs, &process);
        if (frameAttrs) frameAttrs->Release();
        if (result == S_OK) result = process->SetUserData(job);
        if (result == S_OK) result = process->Submit();
        if (result != S_OK) {
            if (process) process->Release();
            LPFinish(job, nil);
        }
    }

    void ProcessComplete(IBlackmagicRawJob *processJob, HRESULT result, IBlackmagicRawProcessedImage *image) override {
        LPJob *job = nullptr;
        processJob->GetUserData((void **)&job);
        processJob->Release();
        if (result != S_OK) { LPFinish(job, nil); return; }
        [owner processed:image job:job];
    }

    void DecodeComplete(IBlackmagicRawJob *, HRESULT) override {}
    void TrimProgress(IBlackmagicRawJob *, float) override {}
    void TrimComplete(IBlackmagicRawJob *, HRESULT) override {}
    void SidecarMetadataParseWarning(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void SidecarMetadataParseError(IBlackmagicRawClip *, CFStringRef, uint32_t, CFStringRef) override {}
    void PreparePipelineComplete(void *, HRESULT) override {}
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID, LPVOID *) override { return E_NOTIMPL; }
    ULONG STDMETHODCALLTYPE AddRef(void) override { return 1; }
    ULONG STDMETHODCALLTYPE Release(void) override { return 1; }
};

#pragma mark - HDR conversion

static void LPTagPQ(CVPixelBufferRef pb) {
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, kCVAttachmentMode_ShouldPropagate);
}

static void LPTag709(CVPixelBufferRef pb) {
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
}

/// Half-float RGBA (PQ-coded) → 10-bit 4:2:0 on the GPU: the format hardware HDR10 decoding produces, which the
/// display layer shows with extended dynamic range, at ~3 bytes per pixel instead of 8. Same primaries and
/// transfer on both sides, so it's only a matrix + chroma subsampling (no tone mapping). Owned by the GPU
/// completion handlers, not the clip, so it can outlive it.
@interface LPPQConverter : NSObject
- (BOOL)convert:(CVPixelBufferRef)src into:(CVPixelBufferRef)dst;
@end

@implementation LPPQConverter {
    VTPixelTransferSessionRef _session;
    std::mutex _lock;
}
- (instancetype)init {
    if (!(self = [super init])) return nil;
    if (VTPixelTransferSessionCreate(kCFAllocatorDefault, &_session) != noErr) return nil;
    VTSessionSetProperty(_session, kVTPixelTransferPropertyKey_DestinationColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_2020);
    VTSessionSetProperty(_session, kVTPixelTransferPropertyKey_DestinationTransferFunction, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    VTSessionSetProperty(_session, kVTPixelTransferPropertyKey_DestinationYCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_2020);
    return self;
}
- (BOOL)convert:(CVPixelBufferRef)src into:(CVPixelBufferRef)dst {
    std::lock_guard<std::mutex> g(_lock);
    return VTPixelTransferSessionTransferImage(_session, src, dst) == noErr;
}
- (void)dealloc {
    if (_session) { VTPixelTransferSessionInvalidate(_session); CFRelease(_session); }
}
@end

/// A recycling pool of IOSurface pixel buffers of one format, rebuilt when the size changes.
struct LPPool {
    CVPixelBufferPoolRef pool = nil;
    size_t w = 0, h = 0;
    CVPixelBufferRef make(OSType format, size_t width, size_t height) {
        if (!pool || w != width || h != height) {
            if (pool) CVPixelBufferPoolRelease(pool);
            pool = nil;
            NSDictionary *attrs = @{
                (id)kCVPixelBufferPixelFormatTypeKey: @(format),
                (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height),
                (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                (id)kCVPixelBufferMetalCompatibilityKey: @YES,
            };
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, (__bridge CFDictionaryRef)attrs, &pool);
            w = width; h = height;
        }
        CVPixelBufferRef pb = nil;
        if (pool) CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb);
        return pb;
    }
    void clear() { if (pool) CVPixelBufferPoolRelease(pool); pool = nil; }
};

#pragma mark - Clip

@implementation LPBrawClip {
    IBlackmagicRaw *_codec;
    IBlackmagicRawClip *_clip;
    IBlackmagicRawClipAudio *_audio;
    IBlackmagicRawPipelineDevice *_device;
    LPCallback _callback;
    id<MTLCommandQueue> _queue;          // the SDK's own queue: blits run after its processing
    CVMetalTextureCacheRef _textureCache;
    LPPool _sdrPool;                     // BGRA output
    LPPool _halfPool;                    // HDR: the SDK's half-float output (short-lived)
    LPPool _hdrPool;                     // HDR: 10-bit 4:2:0 output
    LPPQConverter *_pq;
    std::mutex _lock;
    std::mutex _audioLock;
    std::atomic<bool> _closed;
    dispatch_group_t _inFlight;
    NSMutableData *_audioScratch;
    // Clip processing settings per look (clones; the clip's own settings stay untouched). Null = clip metadata.
    IBlackmagicRawClipProcessingAttributes *_lutOn;
    IBlackmagicRawClipProcessingAttributes *_lutOff;
    IBlackmagicRawClipProcessingAttributes *_hdrAttrs;
}

+ (NSString *)frameworkDirectory { return LPFramework().dir; }

+ (NSString *)frameworkDescription {
    const LPBrawFramework &fw = LPFramework();
    return fw.dir ? [NSString stringWithFormat:@"%@ (%@)", fw.version, fw.owner] : nil;
}

- (instancetype)initWithPath:(NSString *)path error:(NSError **)error {
    if (!(self = [super init])) return nil;
    _closed = false;
    _inFlight = dispatch_group_create();
    _callback.owner = self;
    IBlackmagicRawFactory *factory = LPFactory();
    if (!factory) {
        if (error) *error = LPBrawError(@"Blackmagic RAW isn't installed. Install the free Blackmagic RAW Player (or DaVinci Resolve) from blackmagicdesign.com to play BRAW files.");
        return nil;
    }
    if (factory->CreateCodec(&_codec) != S_OK) {
        if (error) *error = LPBrawError(@"Couldn't start the Blackmagic RAW decoder.");
        return nil;
    }

    // GPU decode on the Metal device; the CPU pipeline is the fallback.
    IBlackmagicRawConfiguration *config = nullptr;
    _codec->QueryInterface(IID_IBlackmagicRawConfiguration, (void **)&config);
    IBlackmagicRawPipelineDeviceIterator *it = nullptr;
    if (config && factory->CreatePipelineDeviceIterator(blackmagicRawPipelineMetal, blackmagicRawInteropNone, &it) == S_OK && it) {
        if (it->CreateDevice(&_device) == S_OK && _device && config->SetFromDevice(_device) == S_OK) {
            BlackmagicRawPipeline pipeline = 0; void *context = nullptr; void *queue = nullptr;
            if (_device->GetPipeline(&pipeline, &context, &queue) == S_OK && queue) {
                _queue = (__bridge id<MTLCommandQueue>)queue;
                CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, _queue.device, nil, &_textureCache);
            }
            CFStringRef name = nullptr;
            _deviceName = (_device->GetName(&name) == S_OK && name) ? [(__bridge NSString *)name copy] : @"GPU";
        }
        it->Release();
    }
    if (!_queue) {
        if (_device) { _device->Release(); _device = nullptr; }
        if (config) config->SetPipeline(blackmagicRawPipelineCPU, nullptr, nullptr);
        _deviceName = @"CPU";
    }
    _usesGPU = _queue != nil;
    if (config) config->Release();

    HRESULT hr = _codec->OpenClip((__bridge CFStringRef)path, &_clip);
    if (hr != S_OK || !_clip) {
        if (error) *error = LPBrawError([NSString stringWithFormat:@"Blackmagic RAW couldn't open this clip (error 0x%08X). It may be damaged, or need a newer Blackmagic RAW version than %@.", (unsigned)hr, LPFramework().version]);
        _codec->Release(); _codec = nullptr;
        if (_device) { _device->Release(); _device = nullptr; }
        return nil;
    }
    _codec->SetCallback(&_callback);

    uint32_t w = 0, h = 0; float fps = 0; uint64_t n = 0;
    _clip->GetWidth(&w); _clip->GetHeight(&h); _clip->GetFrameRate(&fps); _clip->GetFrameCount(&n);
    _width = w; _height = h; _frameRate = fps; _frameCount = (int64_t)n;

    CFStringRef cam = nullptr;
    _cameraType = (_clip->GetCameraType(&cam) == S_OK && cam) ? [(__bridge NSString *)cam copy] : @"";
    CFStringRef tc = nullptr;
    _startTimecode = (_clip->GetTimecodeForFrame(0, &tc) == S_OK && tc) ? [(__bridge NSString *)tc copy] : @"";
    bool sidecar = false;
    _clip->GetSidecarFileAttached(&sidecar);
    _hasSidecar = sidecar;

    _gamma = @""; _gamut = @""; _lut = @"";
    IBlackmagicRawClipProcessingAttributes *attrs = nullptr;
    if (_clip->QueryInterface(IID_IBlackmagicRawClipProcessingAttributes, (void **)&attrs) == S_OK && attrs) {
        auto get = [&](BlackmagicRawClipProcessingAttribute a) -> NSString * {
            Variant v; VariantInit(&v);
            NSString *s = attrs->GetClipAttribute(a, &v) == S_OK ? LPVariantString(v) : nil;
            VariantClear(&v);
            return s ?: @"";
        };
        _gamma = get(blackmagicRawClipProcessingAttributeGamma);
        _gamut = get(blackmagicRawClipProcessingAttributeGamut);
        NSString *mode = get(blackmagicRawClipProcessingAttributePost3DLUTMode);
        NSString *name = [mode isEqualToString:@"Embedded"] ? get(blackmagicRawClipProcessingAttributeEmbeddedPost3DLUTName)
                       : [mode isEqualToString:@"Sidecar"] ? get(blackmagicRawClipProcessingAttributeSidecarPost3DLUTName) : @"";
        if (name.length) _lut = [NSString stringWithFormat:@"%@: %@", mode, name.stringByDeletingPathExtension];

        // A LUT can be toggled when the clip carries one: the sidecar's (it overrides) or the embedded one, even if
        // the camera recorded "Disabled".
        NSString *sidecarTitle = get(blackmagicRawClipProcessingAttributeSidecarPost3DLUTTitle);
        NSString *sidecarName = get(blackmagicRawClipProcessingAttributeSidecarPost3DLUTName);
        NSString *embeddedTitle = get(blackmagicRawClipProcessingAttributeEmbeddedPost3DLUTTitle);
        NSString *embeddedName = get(blackmagicRawClipProcessingAttributeEmbeddedPost3DLUTName);
        NSString *onMode = nil;
        if ([mode isEqualToString:@"Sidecar"] && sidecarName.length) {
            onMode = @"Sidecar"; _lutName = sidecarTitle.length ? sidecarTitle : sidecarName.stringByDeletingPathExtension;
        } else if (embeddedName.length) {
            onMode = @"Embedded"; _lutName = embeddedTitle.length ? embeddedTitle : embeddedName.stringByDeletingPathExtension;
        } else if (sidecarName.length) {
            onMode = @"Sidecar"; _lutName = sidecarTitle.length ? sidecarTitle : sidecarName.stringByDeletingPathExtension;
        }
        if (onMode) {
            _lutOn = [self cloneAttributes:@{@(blackmagicRawClipProcessingAttributePost3DLUTMode): onMode}];
            if (!_lutOn) _lutName = nil;
        }
        _lutOff = [self cloneAttributes:@{@(blackmagicRawClipProcessingAttributePost3DLUTMode): @"Disabled"}];

        // HDR: Rec.2100 PQ in Rec.2020, when this colour science offers it (Gen 4 / 5 do).
        auto offers = [&](BlackmagicRawClipProcessingAttribute a, NSString *value) {
            Variant list[64]; uint32_t count = 64; bool readOnly = false; BOOL found = NO;
            if (attrs->GetClipAttributeList(a, list, &count, &readOnly) == S_OK) {
                for (uint32_t i = 0; i < count && i < 64; i++) {
                    if ([LPVariantString(list[i]) isEqualToString:value]) found = YES;
                    VariantClear(&list[i]);
                }
            }
            return found;
        };
        if (offers(blackmagicRawClipProcessingAttributeGamma, @"Rec.2100 ST2084 (PQ)") && offers(blackmagicRawClipProcessingAttributeGamut, @"Rec.2020")) {
            _hdrAttrs = [self cloneAttributes:@{@(blackmagicRawClipProcessingAttributePost3DLUTMode): @"Disabled",
                                                @(blackmagicRawClipProcessingAttributeGamma): @"Rec.2100 ST2084 (PQ)",
                                                @(blackmagicRawClipProcessingAttributeGamut): @"Rec.2020"}];
            _pq = _hdrAttrs ? [LPPQConverter new] : nil;
        }
        _hdrAvailable = _hdrAttrs && _pq;
        self.look = [mode isEqualToString:@"Disabled"] || !_lutName ? LPBrawLookLog : LPBrawLookLUT;
        attrs->Release();
    }

    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    IBlackmagicRawMetadataIterator *mi = nullptr;
    if (_clip->GetMetadataIterator(&mi) == S_OK && mi) {
        do {
            CFStringRef key = nullptr; Variant v; VariantInit(&v);
            if (mi->GetKey(&key) == S_OK && key && mi->GetData(&v) == S_OK) {
                NSString *s = LPVariantString(v);
                if (s.length) meta[(__bridge NSString *)key] = s;
            }
            VariantClear(&v);
        } while (mi->Next() == S_OK);
        mi->Release();
    }
    _metadata = meta;

    if (_clip->QueryInterface(IID_IBlackmagicRawClipAudio, (void **)&_audio) == S_OK && _audio) {
        uint32_t bits = 0, ch = 0, rate = 0; uint64_t count = 0; BlackmagicRawAudioFormat fmt = 0;
        _audio->GetAudioFormat(&fmt); _audio->GetAudioBitDepth(&bits); _audio->GetAudioChannelCount(&ch);
        _audio->GetAudioSampleRate(&rate); _audio->GetAudioSampleCount(&count);
        if (fmt == blackmagicRawAudioFormatPCMLittleEndian && ch > 0 && rate > 0 && count > 0 && (bits == 16 || bits == 24 || bits == 32)) {
            _audioChannels = ch; _audioSampleRate = rate; _audioBitDepth = bits; _audioSampleCount = (int64_t)count;
        } else {
            _audio->Release(); _audio = nullptr;
        }
    } else {
        _audio = nullptr;
    }
    return self;
}

- (void)dealloc { [self close]; }

/// A copy of the clip's processing settings with these string attributes changed (nil if any is refused).
- (IBlackmagicRawClipProcessingAttributes *)cloneAttributes:(NSDictionary<NSNumber *, NSString *> *)changes {
    IBlackmagicRawClipProcessingAttributes *a = nullptr;
    if (_clip->CloneClipProcessingAttributes(&a) != S_OK || !a) return nullptr;
    // Gamut before gamma: some gammas are only offered for some gamuts.
    NSArray *order = @[@(blackmagicRawClipProcessingAttributeGamut), @(blackmagicRawClipProcessingAttributeGamma),
                       @(blackmagicRawClipProcessingAttributePost3DLUTMode)];
    for (NSNumber *key in order) {
        NSString *value = changes[key];
        if (!value) continue;
        Variant v; VariantInit(&v);
        v.vt = blackmagicRawVariantTypeString;
        v.bstrVal = CFStringCreateCopy(kCFAllocatorDefault, (__bridge CFStringRef)value);
        HRESULT hr = a->SetClipAttribute((BlackmagicRawClipProcessingAttribute)key.unsignedIntValue, &v);
        VariantClear(&v);
        if (hr != S_OK) { a->Release(); return nullptr; }
    }
    return a;
}

- (CGSize)sizeForScale:(LPBrawScale)scale {
    IBlackmagicRawClipResolutions *res = nullptr;
    CGSize s = CGSizeMake(_width / scale, _height / scale);
    if (_clip && _clip->QueryInterface(IID_IBlackmagicRawClipResolutions, (void **)&res) == S_OK && res) {
        uint32_t w = 0, h = 0;
        if (res->GetClosestResolutionForScale(LPScale(scale), &w, &h) == S_OK && w && h) s = CGSizeMake(w, h);
        res->Release();
    }
    // Same orientation as the full-size output.
    if ((s.width > s.height) != (_width > _height)) s = CGSizeMake(s.height, s.width);
    return s;
}

- (void)decodeFrame:(int64_t)index scale:(LPBrawScale)scale completion:(void (^)(CVPixelBufferRef, int64_t))completion {
    if (_closed || index < 0 || index >= _frameCount) { completion(nil, index); return; }
    LPBrawLook look = self.look;
    if (look == LPBrawLookHDR && !_hdrAvailable) look = LPBrawLookLog;
    IBlackmagicRawClipProcessingAttributes *attributes = look == LPBrawLookHDR ? _hdrAttrs
        : look == LPBrawLookLUT ? (_lutOn ?: nullptr) : _lutOff;
    LPJob *job = new LPJob{index, LPScale(scale), attributes, look == LPBrawLookHDR, [completion copy], _inFlight};
    dispatch_group_enter(_inFlight);
    IBlackmagicRawJob *read = nullptr;
    HRESULT hr = _clip->CreateJobReadFrame((uint64_t)index, &read);
    if (hr == S_OK) hr = read->SetUserData(job);
    if (hr == S_OK) hr = read->Submit();
    if (hr != S_OK) {
        if (read) read->Release();
        LPFinish(job, nil);
    }
}

- (CVPixelBufferRef)copyFrame:(int64_t)index scale:(LPBrawScale)scale {
    __block CVPixelBufferRef out = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [self decodeFrame:index scale:scale completion:^(CVPixelBufferRef frame, int64_t) {
        if (frame) out = CVPixelBufferRetain(frame);
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
    return out;
}

- (CVPixelBufferRef)makeBuffer:(LPPool &)pool format:(OSType)format width:(size_t)w height:(size_t)h {
    std::lock_guard<std::mutex> g(_lock);
    return pool.make(format, w, h);
}

- (void)processed:(IBlackmagicRawProcessedImage *)image job:(LPJob *)job {
    uint32_t w = 0, h = 0, size = 0; void *resource = nullptr; BlackmagicRawResourceType type = 0;
    image->GetWidth(&w); image->GetHeight(&h); image->GetResourceSizeBytes(&size);
    image->GetResource(&resource); image->GetResourceType(&type);
    const bool hdr = job->hdr;
    const size_t bpp = hdr ? 8 : 4;
    CVPixelBufferRef pb = nil, out = nil;
    if (w && h && resource && size >= (size_t)w * h * bpp) {
        if (hdr) {
            pb = [self makeBuffer:_halfPool format:kCVPixelFormatType_64RGBAHalf width:w height:h];
            out = [self makeBuffer:_hdrPool format:kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange width:w height:h];
            if (pb) LPTagPQ(pb);
            if (out) LPTagPQ(out);
            if (!out) { if (pb) CVPixelBufferRelease(pb); pb = nil; }
        } else {
            pb = [self makeBuffer:_sdrPool format:kCVPixelFormatType_32BGRA width:w height:h];
            if (pb) LPTag709(pb);
        }
    }
    if (!pb) { LPFinish(job, nil); return; }
    LPPQConverter *pq = _pq;
    // HDR: convert the half-float image into the 10-bit output buffer (the half-float one goes back to its pool).
    auto finish = [pq](LPJob *job, CVPixelBufferRef pb, CVPixelBufferRef out, bool ok) {
        if (ok && out) ok = [pq convert:pb into:out];
        LPFinish(job, ok ? (out ?: pb) : nil);
        CVPixelBufferRelease(pb);
        if (out) CVPixelBufferRelease(out);
    };

    if (type == blackmagicRawResourceTypeBufferMetal && _textureCache) {
        CVMetalTextureRef tex = nil;
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, _textureCache, pb, nil,
                                                  hdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm, w, h, 0, &tex);
        id<MTLCommandBuffer> cb = tex ? [_queue commandBuffer] : nil;
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        if (!blit) {
            if (tex) CFRelease(tex);
            finish(job, pb, out, false);
            return;
        }
        // GPU → IOSurface copy on the SDK's queue (runs after its processing); the image stays alive until done.
        [blit copyFromBuffer:(__bridge id<MTLBuffer>)resource sourceOffset:0 sourceBytesPerRow:w * bpp sourceBytesPerImage:(NSUInteger)w * h * bpp
                  sourceSize:MTLSizeMake(w, h, 1) toTexture:CVMetalTextureGetTexture(tex) destinationSlice:0 destinationLevel:0
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
        image->AddRef();
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
            image->Release();
            CFRelease(tex);
            finish(job, pb, out, done.status == MTLCommandBufferStatusCompleted);
        }];
        [cb commit];
    } else if (type == blackmagicRawResourceTypeBufferCPU) {
        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *dst = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
        size_t stride = CVPixelBufferGetBytesPerRow(pb);
        const uint8_t *src = (const uint8_t *)resource;
        for (uint32_t y = 0; y < h; y++) memcpy(dst + y * stride, src + (size_t)y * w * bpp, (size_t)w * bpp);
        CVPixelBufferUnlockBaseAddress(pb, 0);
        finish(job, pb, out, true);
    } else {
        finish(job, pb, out, false);
    }
}

- (NSInteger)readAudioFrom:(int64_t)start frames:(NSInteger)count into:(float *)buffer {
    std::lock_guard<std::mutex> g(_audioLock);
    if (!_audio || _closed || count <= 0 || start >= _audioSampleCount) return 0;
    size_t bytesPerSample = (size_t)_audioBitDepth / 8;
    size_t need = (size_t)count * _audioChannels * bytesPerSample;
    if (_audioScratch.length < need) _audioScratch = [NSMutableData dataWithLength:need];
    uint32_t framesRead = 0, bytesRead = 0;
    if (_audio->GetAudioSamples(start, _audioScratch.mutableBytes, (uint32_t)need, (uint32_t)count, &framesRead, &bytesRead) != S_OK) return 0;
    size_t samples = MIN((size_t)framesRead * _audioChannels, bytesRead / bytesPerSample);
    const uint8_t *src = (const uint8_t *)_audioScratch.bytes;
    switch (_audioBitDepth) {
        case 16:
            for (size_t i = 0; i < samples; i++) buffer[i] = ((const int16_t *)src)[i] / 32768.0f;
            break;
        case 24:
            for (size_t i = 0; i < samples; i++) {
                const uint8_t *p = src + i * 3;
                int32_t v = (int32_t)((uint32_t)p[0] << 8 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 24) >> 8;
                buffer[i] = v / 8388608.0f;
            }
            break;
        default:
            for (size_t i = 0; i < samples; i++) buffer[i] = ((const int32_t *)src)[i] / 2147483648.0f;
    }
    return (NSInteger)(samples / _audioChannels);
}

- (void)close {
    if (_closed.exchange(true)) return;
    if (_codec) _codec->FlushJobs();
    // GPU copies still finishing hold processed images that belong to the codec.
    dispatch_group_wait(_inFlight, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    {
        std::lock_guard<std::mutex> g(_audioLock);
        if (_audio) { _audio->Release(); _audio = nullptr; }
    }
    if (_lutOn) { _lutOn->Release(); _lutOn = nullptr; }
    if (_lutOff) { _lutOff->Release(); _lutOff = nullptr; }
    if (_hdrAttrs) { _hdrAttrs->Release(); _hdrAttrs = nullptr; }
    if (_clip) { _clip->Release(); _clip = nullptr; }
    if (_codec) { _codec->Release(); _codec = nullptr; }
    if (_device) { _device->Release(); _device = nullptr; }
    std::lock_guard<std::mutex> g(_lock);
    _sdrPool.clear(); _halfPool.clear(); _hdrPool.clear();
    if (_textureCache) { CFRelease(_textureCache); _textureCache = nil; }
    _queue = nil;
}

@end
