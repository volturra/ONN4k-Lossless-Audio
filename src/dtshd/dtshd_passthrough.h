#ifndef DTSHD_PASSTHROUGH_H
#define DTSHD_PASSTHROUGH_H

#include <stdint.h>

#if !defined(__GNUC__) && !defined(__clang__)
#error "dtshd_passthrough requires GCC or Clang (visibility, format, atomic, and ctz builtins)"
#endif

#define DTSHD_EXPORT __attribute__((visibility("default")))

/* Stock SoftDCA v2.1.0 ABI (see src/dtshd/NOTES.md). */
DTSHD_EXPORT int dca_decoder_init(int a, int b);
DTSHD_EXPORT int dca_decoder_deinit(void);
DTSHD_EXPORT int dca_spdif_write_packet(void *a, void *b);
DTSHD_EXPORT int dca_decoder_process(const uint8_t *in, int in_size, int *consumed,
                                     uint8_t *out_buf, int *out_size0, int *fmt,
                                     uint8_t *out_buf2, int *out_size1);

/* Provided by Android liblog.so on-device (or stubbed in host tests). */
extern DTSHD_EXPORT __attribute__((format(printf, 3, 4)))
int __android_log_print(int prio, const char *tag, const char *fmt, ...);

#endif /* DTSHD_PASSTHROUGH_H */
