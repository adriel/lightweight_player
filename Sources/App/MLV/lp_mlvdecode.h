// Magic Lantern raw frame decoding (C, called from Swift through the bridging header).
#pragma once
#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Shape of a lossless-JPEG (ITU T.81 process 14, "LJ92", as in DNG) stream.
typedef struct {
    int width;          // samples per line per component (X)
    int height;         // lines (Y)
    int components;     // interleaved components (2 for MLV/DNG Bayer data)
    int precision;      // bits per sample (P)
} lp_lj92_info;

/// Reads the frame header. Returns 0 on success.
int lp_lj92_probe(const uint8_t *data, size_t size, lp_lj92_info *info);

/// Decodes a whole lossless-JPEG image into `out` (row-major, components interleaved: X·components samples per line).
/// `count` is the capacity of `out` in samples (must be ≥ X·Y·components). Returns 0 on success.
int lp_lj92_decode(const uint8_t *data, size_t size, uint16_t *out, size_t count);

/// Unpacks Magic Lantern's uncompressed raw: `bpp`-bit samples (10/12/14/16) packed MSB-first in a stream of
/// little-endian 16-bit words. `size` is the byte length of `data`. Returns 0 on success.
int lp_mlv_unpack(const uint8_t *data, size_t size, int bpp, uint16_t *out, size_t count);

#ifdef __cplusplus
}
#endif
