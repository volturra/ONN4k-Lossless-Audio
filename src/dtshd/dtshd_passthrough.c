/*
 * v16 libHwAudio_dtshd.so replacement - follows the STOCK SoftDCA v2.1.0 ABI (see NOTES.md).
 *
 *   int dca_decoder_process(in, in_size, int *consumed, out_buf, int *out_size0, int *fmt,
 *                           out_buf2, int *out_size1)
 *   out_buf  : PCM carrier (silence), out_size0 bytes, fmt[0]=sample rate, fmt[1]=channels
 *   out_buf2 : IEC61937 burst, out_size1 bytes (wrapper patched: raw ch=8, inner fmt DTS_HD)
 *
 * Every DTS stream (core-only, 96/24, DTS-HD MA, DTS:X, 16-bit BE/LE, 14-bit BE/LE, standalone
 * ExSS) is sent as an IEC61937-5 DTS-HD (type IV) burst on the 8ch HBR link, S16LE carrier words:
 *   F8 72 4E 1F | Pc=<subtype> 11 | Pd=(12+len padded so (Pd & 0xf)==8)
 *   01 00 00 00 00 00 00 00 FE FE | len(BE16) | DTS core+ext access unit | zero pad
 *   (header and big-endian payload words 16-bit byte-swapped into S16LE; little-endian payload
 *    words are already S16LE and copied without double-swapping).
 *
 * Timing is derived from the DTS core header (ETSI TS 102 114):
 *   link rate   : 192000 (48k family) or 176400 (44.1k family)          -> fmt[0]
 *   period      : samples * link*4 / fs  (IEC61937-5 repetition period, 512..16384)
 *   subtype     : log2(period / 512)                                     -> Pc high byte
 *   burst bytes : period * 4    carrier bytes : period
 * Pd is padded so (Pd & 0xf) == 8, as ffmpeg's spdif muxer does ("needed with some receivers").
 *
 * v16 hardening:
 *   - Strictly caps output bursts at BURST_MAX (65536 B, matching libamladecs out_buf2 capacity of
 *     0x10000 verified on-device), eliminating heap-overflow risk while supporting 1024-sample
 *     subtype-5 bursts (65536 B).
 *   - Oversized AU core fallback (matching ffmpeg spdif_header_dts4): when core+ExSS exceeds
 *     burst - 20, packs the core alone inside a single burst while consuming the full AU so
 *     out_size1 == burst and out_size0 == period never desync.
 *   - AU framing: validates ETSI TS 102 114 core + contiguous same-endianness ExSS substreams
 *     with strictly increasing nExtSSIndex (Table 7-1), consuming one AU per call when multiple
 *     AUs share a buffer. Never returns 0 on partial AUs until libamladecs.so partial-consumption
 *     loop semantics are verified.
 *   - Supports 16-bit BE/LE (including odd-length word-aligned or unpadded LE), 14-bit BE/LE,
 *     and standalone ExSS (BE/LE) without double-swapping LE payloads.
 *   - Full null/bounds validation, atomic rate-limited logging, strict-aliasing-clean zeroing.
 */
#include "dtshd_passthrough.h"

#define DTSHD_VER              "v16"
#define BURST_MAX              65536  /* strict 64 KB ceiling; matches libamladecs out_buf2 (0x10000) */
#define BURST_PER_PERIOD       4      /* 4 bytes per IEC 60958 frame */
#define HBR_IEC_FRAME_MULT     4      /* 8 HBR channels / 2 ch per IEC 60958 frame (768k/192k) */
#define DTS_SAMPLES_PER_BLOCK  32     /* ETSI TS 102 114 s5.3.1: 32 PCM samples per block */
#define MIN_PERIOD_SHIFT       9      /* log2(512) for IEC 61937-5 subtype 0 */
#define MIN_PERIOD             (1 << MIN_PERIOD_SHIFT)
#define DEF_PERIOD             8192   /* 512 samples @ 48 kHz -> subtype 4 */
#define LINK_48K               192000
#define LINK_44K1              176400
#define DEF_LINK               LINK_48K
#define PCM_CARRIER_CH         2
#define IEC_PREAMBLE_SIZE      8      /* Pa(2) + Pb(2) + Pc(2) + Pd(2) */
#define IEC_DTSHD_HDR_SIZE     20     /* 8B IEC61937 + 10B DTS-HD start code + 2B len16 */
#define IEC_PD_ALIGN           16     /* (8 + Pd) multiple of 16 -> (Pd & 0xf) == 8 */
#define DTS_SYNC_LEN           4
#define DTS_14B_SYNC_LEN       6      /* 4B sync + 2B word 2 carrying bits 28..31 */
#define DTS_CORE_HDR_16B       10     /* 4B sync + 6B core header */
#define DTS_CORE_HDR_14B       12     /* 4B sync + 8B (4x14-bit words) core header */
#define DTS_EXSS_IDX_LEN       6      /* bytes needed to read nExtSSIndex (bits 40..41) */
#define DTS_EXSS_MIN_HDR_NARROW 9     /* ETSI TS 102 114 Table 7-1: 67 bits */
#define DTS_EXSS_MIN_HDR_WIDE  10     /* ETSI TS 102 114 Table 7-1: 75 bits */
#define DTS_EXSS_HDR_BYTES     10     /* 10 bytes cover both narrow and wide ExSS headers */
#define DTS_EXSS_MAX_IDX       3      /* 2-bit nExtSSIndex range 0..3 */
#define DTS_CORE_NORMAL_SHORT  31     /* ETSI TS 102 114 Table 5-2: SHORT == 31 when FTYPE == 1 */
#define DTS_CORE_MIN_NBLKS     5      /* ETSI TS 102 114 s5.3.1: NBLKS >= 5 */
#define DTS_CORE_MIN_SIZE      96     /* ETSI TS 102 114 s5.3.1: FSIZE >= 95 */
#define ANDROID_LOG_INFO       4
#define INIT_LOG_FRAMES        3
#define MAX_LOG_ENTRIES        16

/* Single source of truth for all 6 syncword first bytes (shared by detect_sync & sync_lead_mask). */
#define SYNC_16BE_0            0x7FU
#define SYNC_16LE_0            0xFEU
#define SYNC_14BE_0            0x1FU
#define SYNC_14LE_0            0xFFU
#define SYNC_EXBE_0            0x64U
#define SYNC_EXLE_0            0x58U

#define LEAD_BIT(b, row)       (((b) >> 3) == (row) ? (uint8_t)(1U << ((b) & 7U)) : 0U)
#define LEAD_ROW(row)          ((uint8_t)(LEAD_BIT(SYNC_16BE_0, (row)) | LEAD_BIT(SYNC_16LE_0, (row)) | \
                                          LEAD_BIT(SYNC_14BE_0, (row)) | LEAD_BIT(SYNC_14LE_0, (row)) | \
                                          LEAD_BIT(SYNC_EXBE_0, (row)) | LEAD_BIT(SYNC_EXLE_0, (row))))

/* ETSI TS 102 114 Table 5-5 valid SFREQ codes: 1..3 (8/16/32k), 6..8 (11/22/44.1k), 11..13 (12/24/48k) */
#define SFREQ_VALID_MASK       0x39CEU

#define NOINLINE               __attribute__((noinline))

enum dts_fmt {
    DTS_FMT_NONE = 0,
    DTS_FMT_16BE,
    DTS_FMT_16LE,
    DTS_FMT_14BE,
    DTS_FMT_14LE,
    DTS_FMT_EXSS_BE,
    DTS_FMT_EXSS_LE
};

enum frame_status {
    FRAME_INVALID   = -1,
    FRAME_TRUNCATED =  0,
    FRAME_COMPLETE  =  1
};

struct au_info {
    int off;          /* start offset in `in` */
    int len;          /* payload byte length to declare in len16 */
    int copy_bytes;   /* exact bytes to copy from `in` (>= len; len+1 for word-aligned odd 16LE) */
    int consume;      /* total bytes consumed from `in` */
    int link;         /* HBR link rate (192000 or 176400) */
    int period;       /* IEC 61937-5 repetition period (512..16384, power of 2) */
    int core_len;     /* core payload length (for oversized-AU core fallback) */
    int core_copy;    /* core copy bytes (for oversized-AU core fallback) */
    int has_core;     /* 1 if core_len/core_copy are valid */
    int is_le;        /* 1 if payload is already in S16LE byte order */
};

static int g_n;
static int g_log_count;
static int g_last_period;
static int g_last_link;
static int g_fallback_logged;

static NOINLINE void reset_log_state(void)
{
    __atomic_store_n(&g_n, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_log_count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_last_period, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_last_link, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&g_fallback_logged, 0, __ATOMIC_RELAXED);
}

int dca_decoder_init(int a, int b)
{
    (void)a;
    (void)b;
    reset_log_state();
    return 0;
}

int dca_decoder_deinit(void)
{
    reset_log_state();
    return 0;
}

int dca_spdif_write_packet(void *a, void *b)
{
    (void)a;
    (void)b;
    return 0;
}

/* DTS core SFREQ code -> HBR link rate and link/fs ratio (0 = no integer HBR mapping, e.g. 32 kHz).
 * Table instead of division: the lib is built -nostdlib, so there is no __aeabi_idiv. */
static const int sfreq_link[16] = {
    0, 0, 0, 0, 0, 0, LINK_44K1, LINK_44K1, LINK_44K1, 0, 0, LINK_48K, LINK_48K, LINK_48K, 0, 0
};
static const uint8_t sfreq_ratio[16] = {  /* 11025 22050 44100 | 12000 24000 48000 */
    0, 0, 0, 0, 0, 0, 16, 8, 4, 0, 0, 16, 8, 4, 0, 0
};

/* 256-bit prefilter table derived at compile time from SYNC_*_0 constants. */
static const uint8_t sync_lead_mask[32] = {
    LEAD_ROW(0),  LEAD_ROW(1),  LEAD_ROW(2),  LEAD_ROW(3),
    LEAD_ROW(4),  LEAD_ROW(5),  LEAD_ROW(6),  LEAD_ROW(7),
    LEAD_ROW(8),  LEAD_ROW(9),  LEAD_ROW(10), LEAD_ROW(11),
    LEAD_ROW(12), LEAD_ROW(13), LEAD_ROW(14), LEAD_ROW(15),
    LEAD_ROW(16), LEAD_ROW(17), LEAD_ROW(18), LEAD_ROW(19),
    LEAD_ROW(20), LEAD_ROW(21), LEAD_ROW(22), LEAD_ROW(23),
    LEAD_ROW(24), LEAD_ROW(25), LEAD_ROW(26), LEAD_ROW(27),
    LEAD_ROW(28), LEAD_ROW(29), LEAD_ROW(30), LEAD_ROW(31)
};

/* Exact floor(x / 7) without division (valid for all x <= 100,000,000; avoids __aeabi_uidiv). */
static uint32_t div7_u32(uint32_t x)
{
    return (uint32_t)(((uint64_t)x * 0x24924925ULL) >> 32);
}

static uint16_t rd16_stream(const uint8_t *p, int is_le)
{
    if (!is_le)
        return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
    return (uint16_t)(((uint16_t)p[1] << 8) | (uint16_t)p[0]);
}

/* Read 6 bytes at `p[0..5]` into a 48-bit big-endian bitstream integer (for BE or S16LE). */
static uint64_t rd48_stream(const uint8_t *p, int is_le)
{
    return ((uint64_t)rd16_stream(p + 0, is_le) << 32) |
           ((uint64_t)rd16_stream(p + 2, is_le) << 16) |
           (uint64_t)rd16_stream(p + 4, is_le);
}

/* Verify sign-extension of a 14-bit DTS word (bits 15..14 must match bit 13). */
static int valid_14b_word(uint16_t w)
{
    uint16_t top = (uint16_t)(w >> 13);
    return top == 0U || top == 7U;
}

static struct au_info make_raw_au(int off, int len, int consume, int link, int period, int is_le)
{
    return (struct au_info){
        .off = off,
        .len = len,
        .copy_bytes = len,
        .consume = consume,
        .link = link,
        .period = period,
        .is_le = is_le
    };
}

/* Caller guarantees avail >= DTS_SYNC_LEN (4). */
static int detect_sync(const uint8_t *p, int avail)
{
    uint8_t b0 = p[0];
    if (b0 == SYNC_16BE_0) {
        if (p[1] == 0xFE && p[2] == 0x80 && p[3] == 0x01)
            return DTS_FMT_16BE;
    } else if (b0 == SYNC_16LE_0) {
        if (p[1] == 0x7F && p[2] == 0x01 && p[3] == 0x80)
            return DTS_FMT_16LE;
    } else if (b0 == SYNC_EXBE_0) {
        if (p[1] == 0x58 && p[2] == 0x20 && p[3] == 0x25)
            return DTS_FMT_EXSS_BE;
    } else if (b0 == SYNC_EXLE_0) {
        if (p[1] == 0x64 && p[2] == 0x25 && p[3] == 0x20)
            return DTS_FMT_EXSS_LE;
    } else if (b0 == SYNC_14BE_0) {
        /* 14-bit BE: word 2 top 6 bits are sign-extended 00_0001 (last 4 bits of 0x7FFE8001). */
        if (avail >= DTS_14B_SYNC_LEN && p[1] == 0xFF && p[2] == 0xE8 && p[3] == 0x00 &&
            (p[4] & 0xFCU) == 0x04U)
            return DTS_FMT_14BE;
    } else if (b0 == SYNC_14LE_0) {
        /* 14-bit LE: word 2 high byte is p[5], top 6 bits == 00_0001. */
        if (avail >= DTS_14B_SYNC_LEN && p[1] == 0x1F && p[2] == 0x00 && p[3] == 0xE8 &&
            (p[5] & 0xFCU) == 0x04U)
            return DTS_FMT_14LE;
    }
    return DTS_FMT_NONE;
}

/* Parse a DTS core header (ETSI TS 102 114 Tables 5-2 & 5-5).
 * Returns 1 if structurally valid, 0 otherwise. */
static int parse_core_header(const uint8_t *p, int avail, int fmt,
                             int *core_size, int *link, int *period)
{
    uint64_t h;
    int is_14 = 0;

    if (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE) {
        if (avail < DTS_CORE_HDR_16B)
            return 0;
        h = rd48_stream(p + DTS_SYNC_LEN, fmt == DTS_FMT_16LE);
    } else if (fmt == DTS_FMT_14BE || fmt == DTS_FMT_14LE) {
        if (avail < DTS_CORE_HDR_14B)
            return 0;
        int is_le = (fmt == DTS_FMT_14LE);
        uint16_t r2 = rd16_stream(p + 4, is_le);
        uint16_t r3 = rd16_stream(p + 6, is_le);
        uint16_t r4 = rd16_stream(p + 8, is_le);
        uint16_t r5 = rd16_stream(p + 10, is_le);
        if (!valid_14b_word(r2) || !valid_14b_word(r3) ||
            !valid_14b_word(r4) || !valid_14b_word(r5))
            return 0;
        uint16_t w2 = r2 & 0x3FFFU;
        uint16_t w3 = r3 & 0x3FFFU;
        uint16_t w4 = r4 & 0x3FFFU;
        uint16_t w5 = r5 & 0x3FFFU;
        /* w2[9:0]=bits 32..41, w3=bits 42..55, w4=bits 56..69, w5[13:4]=bits 70..79 */
        h = ((uint64_t)(w2 & 0x3FFU) << 38) |
            ((uint64_t)w3 << 24) |
            ((uint64_t)w4 << 10) |
            ((uint64_t)w5 >> 4);
        is_14 = 1;
    } else {
        return 0;
    }

    /* Post-sync bits: FTYPE(1) SHORT(5) CPF(1) NBLKS(7) FSIZE(14) AMODE(6) SFREQ(4) RATE(5) FIXEDBIT(1) */
    int ftype = (int)((h >> 47) & 1U);
    int short_s = (int)((h >> 42) & 0x1FU);
    int nblks = (int)((h >> 34) & 0x7FU);
    int fsize = (int)((h >> 20) & 0x3FFFU);
    int sfreq = (int)((h >> 10) & 0x0FU);
    int fixedbit = (int)((h >> 4) & 1U);

    if ((ftype == 1 && short_s != DTS_CORE_NORMAL_SHORT) || nblks < DTS_CORE_MIN_NBLKS ||
        fsize < DTS_CORE_MIN_SIZE - 1 || fixedbit != 0 ||
        ((SFREQ_VALID_MASK >> sfreq) & 1U) == 0U)
        return 0;

    int raw_size = fsize + 1;
    /* 14-bit container packs 8*raw_size bits at 14 bits per 2-byte word = ceil(raw_size*4/7)*2 B. */
    *core_size = is_14 ? (int)(div7_u32((uint32_t)(raw_size * 4 + 6)) * 2U) : raw_size;

    *link = sfreq_link[sfreq] ? sfreq_link[sfreq] : DEF_LINK;
    *period = DEF_PERIOD;
    if (sfreq_link[sfreq]) {
        int per = (nblks + 1) * DTS_SAMPLES_PER_BLOCK * (int)sfreq_ratio[sfreq] * HBR_IEC_FRAME_MULT;
        if (per >= MIN_PERIOD && per <= BURST_MAX / BURST_PER_PERIOD && (per & (per - 1)) == 0)
            *period = per;
    }
    return 1;
}

/* Parse a DTS ExSS header body (caller already verified 4-byte syncword).
 * ETSI TS 102 114 Table 7-1:
 *   SYNCEXTSSH(32) UserDefinedBits(8) nExtSSIndex(2) bHeaderSizeType(1)
 *   nuExtSSHeaderSize(8 or 12) nuExSSFrameSize(16 or 20)
 * Returns exact ExSS frame byte size if header is structurally valid (even if > avail), else 0. */
static NOINLINE int parse_exss_header(const uint8_t *p, int avail, int is_le, int *ext_idx)
{
    if (avail < DTS_EXSS_HDR_BYTES)
        return 0;

    uint64_t x = rd48_stream(p + DTS_SYNC_LEN, is_le);
    int wide = (int)((x >> 37) & 1U);
    int min_hdr = wide ? DTS_EXSS_MIN_HDR_WIDE : DTS_EXSS_MIN_HDR_NARROW;
    int hdr_size = (int)(wide ? ((x >> 25) & 0xFFFU) : ((x >> 29) & 0xFFU)) + 1;
    int exss_size = (int)(wide ? ((x >> 5) & 0xFFFFFU) : ((x >> 13) & 0xFFFFU)) + 1;

    if (hdr_size < min_hdr || exss_size < hdr_size)
        return 0;
    *ext_idx = (int)((x >> 38) & 3U);
    return exss_size;
}

/* Compute stream byte count to copy/consume for a component of declared bitstream length `raw_len`.
 * Standard 16-bit LE streams store 16-bit word-aligned frames (even bytes, final word [0x00, b_last]).
 * If the caller passed an unpadded odd LE buffer (avail == raw_len), keep copy_bytes == raw_len. */
static int le_word_size(int raw_len, int avail, int is_le)
{
    if (is_le && (raw_len & 1) && raw_len < avail)
        return raw_len + 1;
    return raw_len;
}

/* Attach contiguous same-endianness ExSS substreams with strictly increasing nExtSSIndex > prev_idx
 * (bounded naturally by the 2-bit nExtSSIndex range 0..3).
 * - If a validated header has ex_idx > prev_idx and ex_sz > rem, it provably belongs to this AU
 *   (whether Core+ExSS or standalone ExSS), so we consume `in_size` to avoid an orphaned burst.
 * - If only a 4..9 B prefix remains (`rem < DTS_EXSS_HDR_BYTES`), we consume it only when
 *   `consume_short_tail` is set (Core+ExSS) AND either:
 *     - `rem >= 6` and `peek_idx > prev_idx`, or
 *     - `rem < 6` and `prev_idx < 0` (immediately after a bare core, before any ExSS was attached). */
static NOINLINE void attach_exss_chain(const uint8_t *in, int in_size, int off, int is_le,
                                       int prev_idx, int consume_short_tail,
                                       int *out_cur, int *out_len, int *out_consume)
{
    int want_exss = is_le ? DTS_FMT_EXSS_LE : DTS_FMT_EXSS_BE;
    int cur = *out_cur;
    int au_len = *out_len;
    int consume = *out_consume;

    while (prev_idx < DTS_EXSS_MAX_IDX && cur <= in_size - DTS_SYNC_LEN) {
        int rem = in_size - cur;
        if (detect_sync(in + cur, rem) != want_exss)
            break;
        if (rem < DTS_EXSS_HDR_BYTES) {
            if (consume_short_tail) {
                if (rem >= DTS_EXSS_IDX_LEN) {
                    int peek_idx = (int)((rd16_stream(in + cur + DTS_SYNC_LEN, is_le) >> 6) & 3U);
                    if (peek_idx > prev_idx)
                        consume = in_size;
                } else if (prev_idx < 0) {
                    consume = in_size;
                }
            }
            break;
        }
        int ex_idx = 0;
        int ex_sz = parse_exss_header(in + cur, rem, is_le, &ex_idx);
        if (ex_sz <= 0 || ex_idx <= prev_idx)
            break;
        if (ex_sz > rem) {
            consume = in_size;
            break;
        }
        int step = le_word_size(ex_sz, rem, is_le);
        cur += step;
        au_len = (cur - off) - (step - ex_sz);
        consume = cur;
        prev_idx = ex_idx;
    }

    *out_cur = cur;
    *out_len = au_len;
    *out_consume = consume;
}

/* Try to frame an AU starting at `in + off` (caller guarantees avail >= 4 and fmt != DTS_FMT_NONE).
 * Populates `*au` on both FRAME_COMPLETE and FRAME_TRUNCATED so scan_au never needs to re-parse. */
static NOINLINE enum frame_status try_frame_at(const uint8_t *in, int in_size, int off, int fmt,
                                               struct au_info *au)
{
    int avail = in_size - off;

    if (fmt == DTS_FMT_EXSS_BE || fmt == DTS_FMT_EXSS_LE) {
        int is_le = (fmt == DTS_FMT_EXSS_LE);
        int first_idx = 0;
        int ex_sz = 0;
        if (avail >= DTS_EXSS_HDR_BYTES) {
            ex_sz = parse_exss_header(in + off, avail, is_le, &first_idx);
            if (ex_sz <= 0)
                return FRAME_INVALID;
        } else if (off != 0) {
            return FRAME_INVALID;
        }
        if (ex_sz == 0 || ex_sz > avail) {
            *au = make_raw_au(off, avail, in_size, DEF_LINK, DEF_PERIOD, is_le);
            return FRAME_TRUNCATED;
        }

        int cur = off + le_word_size(ex_sz, avail, is_le);
        int total_len = ex_sz;
        int consume = cur;
        if (first_idx < DTS_EXSS_MAX_IDX && cur <= in_size - DTS_SYNC_LEN) {
            /* Do not consume unparsed 4..9 B tails after standalone ExSS: they may start the next AU. */
            attach_exss_chain(in, in_size, off, is_le, first_idx, 0,
                              &cur, &total_len, &consume);
        }

        *au = (struct au_info){
            .off = off,
            .len = total_len,
            .copy_bytes = cur - off,
            .consume = consume,
            .link = DEF_LINK,
            .period = DEF_PERIOD,
            .is_le = is_le
        };
        return FRAME_COMPLETE;
    }

    int is_le = (fmt == DTS_FMT_16LE || fmt == DTS_FMT_14LE);
    int is_16 = (fmt == DTS_FMT_16BE || fmt == DTS_FMT_16LE);
    int min_hdr = is_16 ? DTS_CORE_HDR_16B : DTS_CORE_HDR_14B;

    if (avail < min_hdr) {
        if (off != 0)
            return FRAME_INVALID;
        *au = make_raw_au(0, avail, in_size, DEF_LINK, DEF_PERIOD, is_le);
        return FRAME_TRUNCATED;
    }

    int core_size = 0, link = DEF_LINK, period = DEF_PERIOD;
    if (!parse_core_header(in + off, avail, fmt, &core_size, &link, &period))
        return FRAME_INVALID;

    if (core_size > avail) {
        *au = make_raw_au(off, avail, in_size, link, period, is_le);
        return FRAME_TRUNCATED;
    }

    int core_copy = is_16 ? le_word_size(core_size, avail, is_le) : core_size;
    int cur = off + core_copy;
    int au_len = core_size;
    int consume = cur;

    if (is_16 && cur <= in_size - DTS_SYNC_LEN)
        attach_exss_chain(in, in_size, off, is_le, -1, 1, &cur, &au_len, &consume);

    *au = (struct au_info){
        .off = off,
        .len = au_len,
        .copy_bytes = cur - off,
        .consume = consume,
        .link = link,
        .period = period,
        .core_len = core_size,
        .core_copy = core_copy,
        .has_core = 1,
        .is_le = is_le
    };
    return FRAME_COMPLETE;
}

/* Cold fallback linear resync scan when `in[0..3]` does not start a complete AU.
 * If `have_trunc` is non-zero, `*au` already holds an offset-0 truncated candidate fallback. */
static NOINLINE void scan_au(const uint8_t *in, int in_size, struct au_info *au, int have_trunc)
{
    struct au_info trunc_cand = have_trunc ? *au : make_raw_au(0, in_size, in_size, DEF_LINK, DEF_PERIOD, 0);

    for (int off = 1; off <= in_size - DTS_SYNC_LEN; off++) {
        uint8_t b = in[off];
        if ((sync_lead_mask[b >> 3] & (uint8_t)(1U << (b & 7U))) == 0U)
            continue;
        int avail = in_size - off;
        int fmt = detect_sync(in + off, avail);
        if (fmt == DTS_FMT_NONE)
            continue;

        struct au_info cand;
        enum frame_status res = try_frame_at(in, in_size, off, fmt, &cand);
        if (res == FRAME_COMPLETE) {
            *au = cand;
            return;
        }
        if (res == FRAME_TRUNCATED && !have_trunc) {
            have_trunc = 1;
            trunc_cand = cand;
        }
    }

    *au = trunc_cand;
}

/* Locate and frame one DTS/DTS-HD access unit in `in[0..in_size)`.
 * Hot path: O(1) for a complete AU at offset 0. Never sets consume == 0 (conservative until
 * libamladecs.so partial-consumption loop behavior is verified on-device). */
static void parse_au(const uint8_t *in, int in_size, struct au_info *au)
{
    int have_trunc = 0;
    if (in_size >= DTS_SYNC_LEN) {
        int fmt = detect_sync(in, in_size);
        if (fmt != DTS_FMT_NONE) {
            enum frame_status res = try_frame_at(in, in_size, 0, fmt, au);
            if (res == FRAME_COMPLETE)
                return;
            if (res == FRAME_TRUNCATED)
                have_trunc = 1;
        }
    }
    scan_au(in, in_size, au, have_trunc);
}

/* Strict-aliasing-clean zeroing without calling libc memset/__aeabi_memclr.
 * Marked noinline to avoid duplicating NEON zeroing loops inside dca_decoder_process. */
static NOINLINE void zero_buf(uint8_t *dst, int n)
{
    for (int i = 0; i < n; i++)
        dst[i] = 0;
}

/* Copy `n` big-endian bytes into S16LE words (16-bit byte-swap).
 * If `n` is odd, the final lone byte goes into dst[n] (MSB of the final S16LE word)
 * and dst[n - 1] is zeroed, returning the even byte count written (n + 1). */
static NOINLINE int copy_swap16(uint8_t *restrict dst, const uint8_t *restrict src, int n)
{
    int i = 0;
    for (; i + 1 < n; i += 2) {
        dst[i] = src[i + 1];
        dst[i + 1] = src[i];
    }
    if (i < n) {
        dst[i] = 0;
        dst[i + 1] = src[i];
        return n + 1;
    }
    return n;
}

/* Copy `n` S16LE bytes without swapping. If `n` is odd (unpadded odd LE buffer), place the final
 * lone byte in dst[n] (MSB of the final S16LE word) and zero dst[n - 1], returning n + 1. */
static NOINLINE int copy_plain_le(uint8_t *restrict dst, const uint8_t *restrict src, int n)
{
    int even = n & ~1;
    for (int i = 0; i < even; i++)
        dst[i] = src[i];
    if (n & 1) {
        dst[even] = 0;
        dst[even + 1] = src[even];
        return n + 1;
    }
    return n;
}

int dca_decoder_process(const uint8_t *in, int in_size, int *consumed,
                        uint8_t *out_buf, int *out_size0, int *fmt,
                        uint8_t *out_buf2, int *out_size1)
{
    if (out_size0)
        *out_size0 = 0;
    if (out_size1)
        *out_size1 = 0;
    if (!in || in_size <= 0 || !out_buf || !out_buf2 || !out_size0 || !out_size1 || !fmt) {
        if (consumed)
            *consumed = 0;
        return 0;
    }

    struct au_info au;
    parse_au(in, in_size, &au);

    int link = au.link;
    int period = au.period;
    int burst = period * BURST_PER_PERIOD;
    int subtype = __builtin_ctz((unsigned)period) - MIN_PERIOD_SHIFT; /* log2(period / 512) */

    int max_payload = burst - IEC_DTSHD_HDR_SIZE;      /* even, <= BURST_MAX - 20 (65516) */
    int len = au.len;
    int copy_bytes = au.copy_bytes;
    int core_fallback = 0;
    if (len > max_payload) {
        if (au.has_core && au.core_len > 0 && au.core_len <= max_payload) {
            /* Oversized AU (e.g. huge MA ExSS): fall back to core inside this burst while still
             * consuming the whole AU so out_size1 == burst and out_size0 == period stay in lock. */
            len = au.core_len;
            copy_bytes = au.core_copy;
            core_fallback = 1;
        } else {
            len = max_payload;
            copy_bytes = max_payload;
        }
    }
    if (copy_bytes > max_payload)
        copy_bytes = max_payload;

    /* Pd = 12 (10B start code + 2B len16) + len, padded so (Pd & 0xf) == 8.
     * Since burst is a multiple of 16 and len <= burst - 20, 8 + pd <= burst always holds. */
    int pd = ((IEC_DTSHD_HDR_SIZE + len + IEC_PD_ALIGN - 1) & ~(IEC_PD_ALIGN - 1)) - IEC_PREAMBLE_SIZE;

    /* Write the 20-byte IEC61937-5 type IV + DTS-HD header directly in S16LE byte order. */
    uint8_t *s = out_buf2;
    s[0]  = 0x72; s[1]  = 0xF8;                         /* Pa = 0xF872 */
    s[2]  = 0x1F; s[3]  = 0x4E;                         /* Pb = 0x4E1F */
    s[4]  = 0x11; s[5]  = (uint8_t)subtype;             /* Pc = (subtype << 8) | 0x11 */
    s[6]  = (uint8_t)pd; s[7]  = (uint8_t)(pd >> 8);    /* Pd (bytes) */
    s[8]  = 0x00; s[9]  = 0x01;                         /* DTS-HD sync: 01 00 00 00 00 00 00 00 FE FE */
    s[10] = 0x00; s[11] = 0x00;
    s[12] = 0x00; s[13] = 0x00;
    s[14] = 0x00; s[15] = 0x00;
    s[16] = 0xFE; s[17] = 0xFE;
    s[18] = (uint8_t)len; s[19] = (uint8_t)(len >> 8);  /* len16 */

    /* Single-pass copy (+ 16-bit byte-swap for BE only; LE payloads are already S16LE).
     * Because copy_bytes <= max_payload (even), written <= max_payload, so dst_pos <= burst. */
    int written = au.is_le ? copy_plain_le(s + IEC_DTSHD_HDR_SIZE, in + au.off, copy_bytes)
                           : copy_swap16(s + IEC_DTSHD_HDR_SIZE, in + au.off, copy_bytes);
    int dst_pos = IEC_DTSHD_HDR_SIZE + written;

    /* Zero only the remaining tail of the burst (never byte-swap trailing zeros). */
    if (dst_pos < burst)
        zero_buf(s + dst_pos, burst - dst_pos);

    /* PCM carrier silence, same duration as burst. */
    zero_buf(out_buf, period);

    *out_size0 = period;
    *out_size1 = burst;
    fmt[0] = link;
    fmt[1] = PCM_CARRIER_CH;

    int n_seen = __atomic_load_n(&g_n, __ATOMIC_RELAXED);
    int last_p = __atomic_load_n(&g_last_period, __ATOMIC_RELAXED);
    int last_l = __atomic_load_n(&g_last_link, __ATOMIC_RELAXED);
    int need_log = (n_seen < INIT_LOG_FRAMES) || (period != last_p) || (link != last_l) ||
                   (core_fallback && !__atomic_load_n(&g_fallback_logged, __ATOMIC_RELAXED));
    if (need_log) {
        if (__atomic_load_n(&g_log_count, __ATOMIC_RELAXED) < MAX_LOG_ENTRIES &&
            __atomic_fetch_add(&g_log_count, 1, __ATOMIC_RELAXED) < MAX_LOG_ENTRIES) {
            __android_log_print(ANDROID_LOG_INFO, "DtsHdPT",
                                DTSHD_VER " in=%d consume=%d len=%d link=%d period=%d subtype=%d burst=%d pd=%d fb=%d",
                                in_size, au.consume, len, link, period, subtype, burst, pd, core_fallback);
        }
        if (core_fallback)
            __atomic_store_n(&g_fallback_logged, 1, __ATOMIC_RELAXED);
        if (n_seen < INIT_LOG_FRAMES)
            __atomic_fetch_add(&g_n, 1, __ATOMIC_RELAXED);
        if (period != last_p)
            __atomic_store_n(&g_last_period, period, __ATOMIC_RELAXED);
        if (link != last_l)
            __atomic_store_n(&g_last_link, link, __ATOMIC_RELAXED);
    }

    if (consumed)
        *consumed = au.consume;
    return au.consume;
}
