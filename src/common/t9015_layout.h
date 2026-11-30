/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Shared T9015 codec DAI snd_soc_pcm_stream .data layout constants.
 * Used by both src/kernel/t9015rate.c (kernel helper) and
 * src/patcher/elf_patcher.c (on-device .data offset discovery).
 */
#ifndef ONN_T9015_LAYOUT_H
#define ONN_T9015_LAYOUT_H

#define T9015_OLD_RATES        0x7feU             /* SNDRV_PCM_RATE_8000_96000 */
#define T9015_NEW_RATES        0x1ffeU            /* SNDRV_PCM_RATE_8000_192000 */
#define T9015_STOCK_FORMATS    0x1000000445ULL

#define T9015_STOCK_PLAY_OFF   0x140U             /* &playback.formats */
#define T9015_CAP_DELTA        0x30U              /* &capture.formats - &playback.formats */
#define T9015_STOCK_CAP_OFF    (T9015_STOCK_PLAY_OFF + T9015_CAP_DELTA)

#define T9015_OFF_FORMATS      0U
#define T9015_OFF_RATES        8U
#define T9015_OFF_CH_MIN       20U
#define T9015_OFF_CH_MAX       24U
#define T9015_STREAM_TAIL_END  28U                /* byte past channels_max */
#define T9015_PAIR_SIZE        (T9015_CAP_DELTA + T9015_STREAM_TAIL_END)

#define T9015_CH_MIN           2U
#define T9015_PLAY_CH_MAX      8U
#define T9015_CAP_CH_MAX       16U

#endif /* ONN_T9015_LAYOUT_H */
