/* RIR8: 8-byte instruction records for the rvm experiment.
 *
 * The header and sections are the RIR2 ones; only the record stride and
 * packing change.  A record is one little-endian uint64 with an 8-bit
 * opcode followed by per-opcode-width fields a, b, c, d.
 *
 * Fast path: normal records use four signed 12-bit fields packed as
 *   w0 = op(8) | a<<8 | b<<20,  w1 = c | d<<12.
 * Bit 7 of the on-disk opcode marks the rare wide forms; branch targets are
 * PC-relative in [-2048,2047] (per-function code is <= IR_MAX), so all
 * branches stay in the fast normal layout.  csc and rvm share this header.
 */
#ifndef TINYOS_SCRIPT_RIR8_H
#define TINYOS_SCRIPT_RIR8_H

#include <stdint.h>

#define RIR8_MAGIC 0x38524952u   /* "RIR8" little-endian */

static inline uint32_t rir8_mask(int w)
{
    return (w >= 32) ? 0xffffffffu : ((w <= 0) ? 0u : ((1u << w) - 1u));
}

static inline int rir8_wide(int op)
{
    switch (op) {
    case R_CONST:
    case R_ADDI: case R_SUBI: case R_MULI:
    case R_JLT_I: case R_JGE_I: case R_JGT_I:
    case R_JLE_I: case R_JEQ_I: case R_JNE_I:
    case R_LOADA: case R_STOREA: case R_STOREA_I:
    case R_BOUNDS:
    case R_NATIVE: case R_NATIVER: case R_NATIVEC:
        return 1;
    default:
        return 0;
    }
}

/* Field widths and signed-field mask (bit0=a, bit1=b, bit2=c, bit3=d). */
static inline void rir8_layout(int op, int *wa, int *wb, int *wc, int *wd,
                               unsigned *signmask)
{
    if (!rir8_wide(op)) {
        *wa = *wb = *wc = *wd = 12;
        *signmask = 1 | 2 | 4 | 8;     /* signed 12-bit fields */
        return;
    }
    *wa = *wb = *wc = *wd = 0;
    *signmask = 0;
    switch (op) {
    case R_CONST:
        *wa = 32; *wd = 5; *signmask = 1;
        break;
    case R_ADDI: case R_SUBI: case R_MULI:
        *wa = 5; *wb = 32; *wd = 5; *signmask = 2;
        break;
    case R_JLT_I: case R_JGE_I: case R_JGT_I:
    case R_JLE_I: case R_JEQ_I: case R_JNE_I:
        *wa = 5; *wb = 32; *wc = 12; *signmask = 2 | 4;
        break;
    case R_LOADA:
        *wa = 12; *wb = 5; *wc = 16; *wd = 5;
        break;
    case R_STOREA:
        *wa = 12; *wb = 5; *wc = 5; *wd = 16;
        break;
    case R_STOREA_I:
        *wa = 12; *wb = 5; *wc = 16; *wd = 16; *signmask = 4;
        break;
    case R_BOUNDS:
        *wa = 5; *wb = 16;
        break;
    case R_NATIVE:
        *wa = 6; *wb = 5; *wc = 5; *wd = 5; *signmask = 2 | 4 | 8;
        break;
    case R_NATIVER:
        *wa = 6; *wb = 5; *wc = 5; *wd = 5; *signmask = 2 | 4;
        break;
    case R_NATIVEC:
        *wa = 6; *wb = 5; *signmask = 2;
        break;
    default:
        break;
    }
}

static inline int rir8_fits(int v, int w, int sign)
{
    if (sign) {
        long long lo, hi;
        if (w == 32) {
            lo = -2147483648LL;
            hi = 2147483647LL;
        } else {
            lo = -(1LL << (w - 1));
            hi = (1LL << (w - 1)) - 1;
        }
        return v >= lo && v <= hi;
    }
    if (v < 0)
        return 0;
    if (w >= 32)
        return 1;
    return (long long)v <= (1LL << w) - 1;
}

/* Returns 0 on success, -1 when an operand does not fit the compact layout. */
static inline int rir8_pack(int op, int a, int b, int c, int d,
                            uint32_t *w0, uint32_t *w1)
{
    int fa[4], wa, wb, wc, wd, i;
    unsigned sm;
    uint64_t bits = (uint64_t)(((op & 0x7f) | (rir8_wide(op) ? 0x80 : 0)) & 0xff);
    int shift = 8;

    rir8_layout(op, &wa, &wb, &wc, &wd, &sm);
    fa[0] = a; fa[1] = b; fa[2] = c; fa[3] = d;
    {
        int widths[4];
        widths[0] = wa; widths[1] = wb; widths[2] = wc; widths[3] = wd;
        for (i = 0; i < 4; i++) {
            int w = widths[i];
            int sign = (int)((sm >> i) & 1u);
            if (!rir8_fits(fa[i], w, sign))
                return -1;
            if (w > 0) {
                bits |= ((uint64_t)(uint32_t)fa[i] & rir8_mask(w)) << shift;
                shift += w;
            }
        }
    }
    if (shift > 64)
        return -1;
    *w0 = (uint32_t)bits;
    *w1 = (uint32_t)(bits >> 32);
    return 0;
}

static inline void rir8_unpack(uint32_t w0, uint32_t w1,
                               int *op, int *a, int *b, int *c, int *d)
{
    int wa, wb, wc, wd, o;
    unsigned sm;
    uint64_t bits = ((uint64_t)w1 << 32) | (uint64_t)w0;
    int widths[4], out[4];
    int i;

    o = (int)(bits & 0x7fu);
    bits >>= 8;
    rir8_layout(o, &wa, &wb, &wc, &wd, &sm);
    widths[0] = wa; widths[1] = wb; widths[2] = wc; widths[3] = wd;
    for (i = 0; i < 4; i++) {
        int w = widths[i];
        uint32_t v = 0;
        if (w > 0) {
            v = (uint32_t)bits & rir8_mask(w);
            bits >>= w;
            if (((sm >> i) & 1u) && w < 32 && (v & (1u << (w - 1))))
                v |= ~rir8_mask(w);
        }
        out[i] = (int)v;
    }
    *op = o;
    *a = out[0];
    *b = out[1];
    *c = out[2];
    *d = out[3];
}

#endif /* TINYOS_SCRIPT_RIR8_H */
