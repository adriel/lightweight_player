// Magic Lantern raw frame decoding: lossless JPEG (LJ92) and ML's bit-packed uncompressed raw.
//
// The lossless-JPEG decoder is written for speed on one core (frames are decoded in parallel, one per core):
// a 64-bit MSB-first bit buffer refilled 8 bytes at a time when there's no 0xFF byte in them, and a 12-bit lookup
// table that resolves most Huffman codes *and* their difference bits in one step.
#include "lp_mlvdecode.h"
#include <string.h>

#define LUTB 12
#define FULL (1u << 5)

typedef struct {
    uint32_t lut[1 << LUTB];    // see build_table
    int32_t maxcode[18];        // per code length (slow path for codes longer than LUTB), -1 = none
    int32_t valptr[17];
    int32_t mincode[17];
    uint8_t huffval[256];
    int present;
} ht;

typedef struct {
    const uint8_t *p, *end;
    uint64_t buf;               // next bits at the top
    int n;                      // valid bits in buf
} br;

static inline void fill(br *b) {
    if (b->n > 56) return;
    if (b->p + 8 <= b->end) {
        uint64_t w;
        memcpy(&w, b->p, 8);
        uint64_t x = ~w;        // a zero byte in x = a 0xFF byte in w
        if (!((x - 0x0101010101010101ULL) & ~x & 0x8080808080808080ULL)) {
            w = __builtin_bswap64(w);
            int k = (64 - b->n) >> 3;                       // whole bytes that fit (1…8)
            b->buf |= (w >> (64 - 8 * k)) << (64 - b->n - 8 * k);
            b->p += k;
            b->n += 8 * k;
            return;
        }
    }
    while (b->n <= 56) {
        uint8_t c = 0;
        if (b->p < b->end) {
            c = *b->p;
            if (c == 0xFF) {
                if (b->p + 1 < b->end && b->p[1] == 0x00) b->p += 2;   // stuffed 0xFF
                else c = 0;                                           // a marker: feed zeros from here on
            } else {
                b->p++;
            }
        }
        b->buf |= (uint64_t)c << (56 - b->n);
        b->n += 8;
    }
}

static inline void consume(br *b, int k) { b->buf <<= k; b->n -= k; }

static inline int extend(int v, int s) { return v < (1 << (s - 1)) ? v - (1 << s) + 1 : v; }

/// LUT entry: bits 0–4 = bits consumed; FULL set → bits 16–31 hold the finished difference (signed); otherwise
/// bits 8–12 hold SSSS and only the code was consumed. 0 = code longer than LUTB (slow path).
static int build_table(ht *t, const uint8_t *bits /* [16] */, const uint8_t *vals, int nvals) {
    memset(t, 0, sizeof *t);
    if (nvals > 256) return -1;
    memcpy(t->huffval, vals, (size_t)nvals);
    int code = 0, k = 0;
    for (int len = 1; len <= 16; len++) {
        int cnt = bits[len - 1];
        t->valptr[len] = k;
        t->mincode[len] = code;
        for (int i = 0; i < cnt; i++, k++, code++) {
            if (k >= nvals) return -1;
            if (len > LUTB) continue;
            int s = vals[k];
            if (s > 16) return -1;
            int span = LUTB - len, base = code << span;
            for (int j = 0; j < (1 << span); j++) {
                uint32_t e;
                if (s == 0) e = FULL | (uint32_t)len;
                else if (s < 16 && len + s <= LUTB) {
                    int v = (j >> (span - s)) & ((1 << s) - 1);
                    e = ((uint32_t)(uint16_t)(int16_t)extend(v, s) << 16) | FULL | (uint32_t)(len + s);
                } else e = ((uint32_t)s << 8) | (uint32_t)len;
                t->lut[base + j] = e;
            }
        }
        t->maxcode[len] = cnt ? code - 1 : -1;
        if (code > (1 << len)) return -1;
        code <<= 1;
    }
    t->maxcode[17] = 0x7FFFFFFF;
    t->present = 1;
    return 0;
}

static inline int decode_diff(br *b, const ht *t, int *err) {
    if (b->n < 32) fill(b);
    uint32_t e = t->lut[b->buf >> (64 - LUTB)];
    if (e & FULL) { consume(b, e & 31); return (int32_t)e >> 16; }
    int len, s;
    if (e) { len = e & 31; s = (e >> 8) & 31; }
    else {
        len = LUTB + 1;
        int32_t code = (int32_t)(b->buf >> (64 - len));
        while (len <= 16 && code > t->maxcode[len]) { len++; code = (int32_t)(b->buf >> (64 - len)); }
        if (len > 16) { *err = 1; return 0; }
        s = t->huffval[t->valptr[len] + code - t->mincode[len]];
    }
    consume(b, len);
    if (s == 0) return 0;
    if (s == 16) return 32768;
    int v = (int)(b->buf >> (64 - s));
    consume(b, s);
    return extend(v, s);
}

typedef struct {
    lp_lj92_info info;
    int pt, predictor, ncomp;
    int tableFor[4];            // scan component -> table index
    ht tables[4];
    const uint8_t *scan;        // entropy-coded data
} lj92;

static inline int rd16(const uint8_t *p) { return (p[0] << 8) | p[1]; }

static int parse(const uint8_t *d, size_t size, lj92 *j, int wantTables) {
    if (size < 4 || d[0] != 0xFF || d[1] != 0xD8) return -1;
    size_t i = 2;
    int haveSOF = 0;
    while (i + 4 <= size) {
        if (d[i] != 0xFF) return -2;
        int m = d[i + 1];
        if (m == 0xFF) { i++; continue; }
        size_t len = (size_t)rd16(d + i + 2);
        if (len < 2 || i + 2 + len > size) return -3;
        const uint8_t *s = d + i + 4;
        size_t sl = len - 2;
        if (m == 0xC3) {
            if (sl < 6) return -4;
            j->info.precision = s[0];
            j->info.height = rd16(s + 1);
            j->info.width = rd16(s + 3);
            j->info.components = s[5];
            if (j->info.components < 1 || j->info.components > 4 || j->info.precision < 2 || j->info.precision > 16) return -4;
            haveSOF = 1;
            if (!wantTables) return 0;
        } else if (m == 0xC0 || m == 0xC1 || m == 0xC2 || (m >= 0xC5 && m <= 0xCF && m != 0xC8 && m != 0xCC)) {
            return -5;                                       // not lossless Huffman
        } else if (m == 0xC4 && wantTables) {
            size_t k = 0;
            while (k + 17 <= sl) {
                int tc = s[k] & 15;
                const uint8_t *bits = s + k + 1;
                int n = 0;
                for (int b = 0; b < 16; b++) n += bits[b];
                if (tc > 3 || k + 17 + (size_t)n > sl) return -6;
                if (build_table(&j->tables[tc], bits, s + k + 17, n)) return -6;
                k += 17 + (size_t)n;
            }
        } else if (m == 0xDD) {
            if (sl >= 2 && rd16(s) != 0) return -7;          // restart intervals: never written by ML / DNG LJ92
        } else if (m == 0xDA) {
            if (!haveSOF || sl < 1) return -8;
            int ns = s[0];
            if (ns != j->info.components || sl < (size_t)(1 + 2 * ns + 3)) return -8;
            for (int c = 0; c < ns; c++) {
                int td = s[2 + 2 * c] >> 4;
                if (td > 3 || !j->tables[td].present) return -8;
                j->tableFor[c] = td;
            }
            j->predictor = s[1 + 2 * ns];
            j->pt = s[3 + 2 * ns] & 15;
            j->ncomp = ns;
            if (j->predictor < 1 || j->predictor > 7) return -8;
            j->scan = s + sl;
            return 0;
        }
        i += 2 + len;
    }
    return haveSOF && !wantTables ? 0 : -9;
}

int lp_lj92_probe(const uint8_t *data, size_t size, lp_lj92_info *info) {
    lj92 j;
    memset(&j, 0, sizeof j);
    int r = parse(data, size, &j, 0);
    if (r == 0) *info = j.info;
    return r;
}

int lp_lj92_decode(const uint8_t *data, size_t size, uint16_t *out, size_t count) {
    static __thread lj92 j;      // ~70 KB of tables: per thread, not on the stack
    memset(&j.info, 0, sizeof j.info);
    for (int t = 0; t < 4; t++) j.tables[t].present = 0;
    int r = parse(data, size, &j, 1);
    if (r) return r;
    const int nc = j.ncomp, X = j.info.width, Y = j.info.height;
    const size_t stride = (size_t)X * nc;
    if (stride * (size_t)Y > count) return -10;
    br b = { j.scan, data + size, 0, 0 };
    int err = 0;
    const ht *tb[4];
    for (int c = 0; c < nc; c++) tb[c] = &j.tables[j.tableFor[c]];
    const int init = 1 << (j.info.precision - j.pt - 1);

    for (int y = 0; y < Y && !err; y++) {
        uint16_t *row = out + (size_t)y * stride;
        const uint16_t *up = row - stride;
        // First sample of each component: the initial value on line 0, the sample above after that.
        for (int c = 0; c < nc; c++) row[c] = (uint16_t)((y == 0 ? init : up[c]) + decode_diff(&b, tb[c], &err));
        if (y == 0 || j.predictor == 1) {
            if (nc == 2) {
                const ht *t0 = tb[0], *t1 = tb[1];
                for (size_t i = 2; i < stride; i += 2) {
                    row[i] = (uint16_t)(row[i - 2] + decode_diff(&b, t0, &err));
                    row[i + 1] = (uint16_t)(row[i - 1] + decode_diff(&b, t1, &err));
                }
            } else {
                for (size_t i = (size_t)nc; i < stride; i++) row[i] = (uint16_t)(row[i - nc] + decode_diff(&b, tb[i % nc], &err));
            }
        } else {
            for (size_t i = (size_t)nc; i < stride; i++) {
                int ra = row[i - nc], rb = up[i], rc = up[i - nc], p;
                switch (j.predictor) {
                case 2: p = rb; break;
                case 3: p = rc; break;
                case 4: p = ra + rb - rc; break;
                case 5: p = ra + ((rb - rc) >> 1); break;
                case 6: p = rb + ((ra - rc) >> 1); break;
                default: p = (ra + rb) >> 1; break;
                }
                row[i] = (uint16_t)(p + decode_diff(&b, tb[i % nc], &err));
            }
        }
    }
    if (err) return -11;
    if (j.pt) {
        size_t n = stride * (size_t)Y;
        for (size_t i = 0; i < n; i++) out[i] = (uint16_t)(out[i] << j.pt);
    }
    return 0;
}

int lp_mlv_unpack(const uint8_t *data, size_t size, int bpp, uint16_t *out, size_t count) {
    if (bpp < 8 || bpp > 16) return -1;
    if ((count * (size_t)bpp + 7) / 8 > size) return -2;
    const size_t nwords = size / 2;
    const uint32_t mask = (1u << bpp) - 1;
    #define W(k) ((uint32_t)data[2 * (k)] | ((uint32_t)data[2 * (k) + 1] << 8))
    if (bpp == 16) { for (size_t i = 0; i < count; i++) out[i] = (uint16_t)W(i); return 0; }
    if (bpp == 14) {
        // 8 samples in 7 words.
        size_t blocks = count / 8, i = 0;
        for (size_t blk = 0; blk < blocks; blk++, i += 8) {
            const size_t w = blk * 7;
            uint64_t hi = ((uint64_t)W(w) << 48) | ((uint64_t)W(w + 1) << 32) | ((uint64_t)W(w + 2) << 16) | W(w + 3);
            uint64_t lo = ((uint64_t)W(w + 4) << 32) | ((uint64_t)W(w + 5) << 16) | W(w + 6);   // 48 bits
            out[i] = (uint16_t)(hi >> 50);
            out[i + 1] = (uint16_t)((hi >> 36) & mask);
            out[i + 2] = (uint16_t)((hi >> 22) & mask);
            out[i + 3] = (uint16_t)((hi >> 8) & mask);
            out[i + 4] = (uint16_t)(((hi & 0xFF) << 6) | (lo >> 42));
            out[i + 5] = (uint16_t)((lo >> 28) & mask);
            out[i + 6] = (uint16_t)((lo >> 14) & mask);
            out[i + 7] = (uint16_t)(lo & mask);
        }
        for (; i < count; i++) {
            size_t p = i * 14, w = p >> 4;
            uint32_t v = (W(w) << 16) | (w + 1 < nwords ? W(w + 1) : 0);
            out[i] = (uint16_t)((v >> (32 - (p & 15) - 14)) & mask);
        }
        return 0;
    }
    for (size_t i = 0; i < count; i++) {
        size_t p = i * (size_t)bpp, w = p >> 4;
        uint32_t v = (W(w) << 16) | (w + 1 < nwords ? W(w + 1) : 0);
        out[i] = (uint16_t)((v >> (32 - (p & 15) - bpp)) & mask);
    }
    #undef W
    return 0;
}
