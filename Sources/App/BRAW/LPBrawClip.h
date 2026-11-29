#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// Decode resolution relative to the clip (BRAW decodes at reduced size natively, which is much cheaper).
typedef NS_ENUM(NSInteger, LPBrawScale) {
    LPBrawScaleFull = 1,
    LPBrawScaleHalf = 2,
    LPBrawScaleQuarter = 4,
    LPBrawScaleEighth = 8,
};

/// How frames are rendered from the raw data.
typedef NS_ENUM(NSInteger, LPBrawLook) {
    /// The clip's own look with its built-in LUT applied (as recorded when it has no LUT). SDR, 8-bit BGRA, BT.709.
    LPBrawLookLUT = 0,
    /// The clip's gamma / gamut without a LUT (e.g. Blackmagic Film log). SDR, 8-bit BGRA, BT.709.
    LPBrawLookLog = 1,
    /// Rendered for HDR: Rec.2100 PQ, Rec.2020 primaries, no LUT. 10-bit 4:2:0 ('x420'), tagged PQ / BT.2020.
    LPBrawLookHDR = 2,
};

/// One Blackmagic RAW clip, decoded with Blackmagic's BlackmagicRawAPI.framework on the GPU (Metal).
///
/// The framework isn't shipped with LightPlayer: it's loaded at run time from an installed Blackmagic RAW Player,
/// DaVinci Resolve or the Blackmagic RAW SDK (the newest 3.x–5.x copy found). Frames come out as IOSurface-backed
/// pixel buffers from recycling pools, processed with the clip's white balance / exposure / ISO and the chosen
/// `look`: 32BGRA tagged BT.709 for the SDR looks, 10-bit 4:2:0 tagged PQ / BT.2020 for HDR.
@interface LPBrawClip : NSObject

/// Folder that holds the BlackmagicRawAPI.framework in use; nil if none is installed.
@property (class, nonatomic, readonly, nullable) NSString *frameworkDirectory;
/// "5.1 (Blackmagic RAW Player)".
@property (class, nonatomic, readonly, nullable) NSString *frameworkDescription;

- (nullable instancetype)initWithPath:(NSString *)path error:(NSError **)error NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// Full-resolution output size (orientation from the clip's metadata already applied).
@property (nonatomic, readonly) NSInteger width;
@property (nonatomic, readonly) NSInteger height;
@property (nonatomic, readonly) double frameRate;
@property (nonatomic, readonly) int64_t frameCount;
@property (nonatomic, readonly, copy) NSString *cameraType;
@property (nonatomic, readonly, copy) NSString *gamma;
@property (nonatomic, readonly, copy) NSString *gamut;
/// "Embedded: <LUT name>", "Sidecar: <name>" or "" (none / disabled).
@property (nonatomic, readonly, copy) NSString *lut;
/// Title of the LUT built into the clip (or its .sidecar), even when the camera recorded it as disabled; nil if none.
@property (nonatomic, readonly, copy, nullable) NSString *lutName;
/// Look for frames decoded from now on. Starts as the clip's metadata says (LUT if the camera applied one, else Log).
@property (atomic) LPBrawLook look;
/// This clip's colour science offers Rec.2100 PQ output.
@property (nonatomic, readonly) BOOL hdrAvailable;
@property (nonatomic, readonly, copy) NSString *startTimecode;
/// GPU (or "CPU") the SDK decodes on.
@property (nonatomic, readonly, copy) NSString *deviceName;
@property (nonatomic, readonly) BOOL usesGPU;
@property (nonatomic, readonly) BOOL hasSidecar;
/// Clip metadata (ISO, shutter, lens, white balance…), values as display strings.
@property (nonatomic, readonly, copy) NSDictionary<NSString *, NSString *> *metadata;

@property (nonatomic, readonly) NSInteger audioChannels;      // 0: no audio
@property (nonatomic, readonly) NSInteger audioSampleRate;
@property (nonatomic, readonly) NSInteger audioBitDepth;
@property (nonatomic, readonly) int64_t audioSampleCount;

/// Output size at a decode scale.
- (CGSize)sizeForScale:(LPBrawScale)scale;

/// Decodes one frame asynchronously. `completion` runs on a decoder thread with the frame (nil on failure);
/// retain the buffer to keep it beyond the block.
- (void)decodeFrame:(int64_t)index scale:(LPBrawScale)scale completion:(void (^)(CVPixelBufferRef _Nullable frame, int64_t index))completion;

/// Blocking decode (thumbnails). Don't call from a completion block.
- (nullable CVPixelBufferRef)copyFrame:(int64_t)index scale:(LPBrawScale)scale CF_RETURNS_RETAINED;

/// Reads interleaved Float32 audio starting at sample frame `start`; returns the number of frames read.
- (NSInteger)readAudioFrom:(int64_t)start frames:(NSInteger)count into:(float *)buffer;

/// Waits for decodes in flight and frees the decoder; later decodes complete with nil.
- (void)close;

@end

NS_ASSUME_NONNULL_END
