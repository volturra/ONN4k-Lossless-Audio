/*
 * On-device ELF binary patcher & offset discovery toolbox for onn 4K Pro Lossless Audio.
 *
 * Subcommands:
 *   check-hal <hal.so>                       Validate audio.primary.amlogic.so ("stock" or "patched")
 *   patch-hal <in.so> <out.so>               Patch stock audio.primary.amlogic.so for DTS-HD passthrough
 *   check-amladecs <lib.so>                  Validate libamladecs.so ("stock" or "patched")
 *   patch-amladecs <in.so> <out.so>          Patch stock libamladecs.so for DTS-HD HBR output
 *   find-t9015-offset <ko> [sections_data]   Find T9015 .data playback offset (or adjusted 64-bit data_base)
 *
 * Exit codes:
 *   0  success
 *   1  validation / input read / incompatibility error
 *   2  CLI usage error
 *   3  input binary is already patched (patch-hal / patch-amladecs; no output created)
 *   4  audio HAL lacks the TrueHD passthrough property string (check-hal / patch-hal)
 *   5  output file write error (patch-hal / patch-amladecs)
 *
 * Dual build:
 *   - Android ARMv7 static binary: compile with -DPATCHER_NOSTDLIB -nostdlib -static (zero libc/NDK deps)
 *   - Host test/ASan/UBSan binary: compile normally against host libc
 */

#include <stddef.h>
#include <stdint.h>

#define MAX_FILE_SIZE        (32U * 1024U * 1024U)
#define MAX_PT_LOAD          32U
#define MAX_PHNUM            256U
#define MAX_SHNUM            4096U

#define FILE_MODE_CREATE     0600U
#define FILE_MODE_FINAL      0644U

#define EXIT_OK              0
#define EXIT_ERR             1
#define EXIT_USAGE           2
#define EXIT_ALREADY_PATCHED 3
#define EXIT_NO_TRUEHD_PROP  4
#define EXIT_WRITE_ERR       5

/* ELF constants and header field offsets */
#define ELF_CLASS_32         1U
#define ELF_CLASS_64         2U
#define ELF_DATA_LSB         1U
#define ELF_VER_CURRENT      1U
#define ELF_ET_REL           1U
#define ELF_ET_DYN           3U
#define ELF_EM_ARM           40U
#define ELF_EM_AARCH64       183U
#define ELF_PT_LOAD          1U
#define ELF_PF_X             1U
#define ELF_PF_R             4U
#define ELF_SHT_PROGBITS     1U
#define ELF_SHT_STRTAB       3U
#define ELF_SHF_WRITE_ALLOC  0x3ULL /* SHF_WRITE | SHF_ALLOC */

#define ELF32_EHDR_SIZE      52U
#define ELF32_PHDR_SIZE      32U
#define ELF64_EHDR_SIZE      64U
#define ELF64_SHDR_SIZE      64U
#define ELF64_SH_NAME_OFF    0U
#define ELF64_SH_TYPE_OFF    4U
#define ELF64_SH_FLAGS_OFF   8U
#define ELF64_SH_OFFSET_OFF  24U
#define ELF64_SH_SIZE_OFF    32U

/* Common Thumb / Thumb-2 opcodes (LE words/halfwords) */
#define THUMB_NOP            0xBF00U
#define THUMB_MOV_R0_R4      0x4620U
#define THUMB_MOV_R2_R6      0x4632U
#define THUMB_ADD_R0_R4      0x4420U
#define THUMB_ADD_R2_PC      0x447AU
#define THUMB_ADD_R11_R0     0x4483U
#define THUMB_CBZ_R0_P14     0xB150U
#define THUMB2_MOVW_R1_0X100 0x7180F44FU /* mov.w r1, #0x100 */
#define THUMB2_MOVW_R1_NEG1  0x31FFF04FU /* mov.w r1, #-1 */
#define THUMB2_ADD_R0_R10_11 0x000BEB0AU /* add.w r0, r10, r11 */
#define THUMB_ADD_R2_R3_PC   0x447B447AU /* add r2, pc; add r3, pc */

#include "../common/t9015_layout.h"

/* Canonical AArch64 kernel VA floor (valid for both 39-bit and 48-bit ARM64 Linux) */
#define ARM64_KERNEL_VA_MIN  0xFFFF800000000000ULL

#define STR_HELPER(x)        #x
#define XSTR(x)              STR_HELPER(x)

/* =========================================================================
 * Platform / Syscall Abstraction
 * ========================================================================= */

#if defined(PATCHER_NOSTDLIB)

#if !defined(__arm__)
#error "PATCHER_NOSTDLIB only supports ARMv7 Linux EABI"
#endif

#define SYS_read        3
#define SYS_write       4
#define SYS_close       6
#define SYS_munmap      91
#define SYS_fchmod      94
#define SYS_mmap2       192
#define SYS_fstat64     197
#define SYS_exit_group  248
#define SYS_openat      322
#define SYS_unlinkat    328

#define AT_FDCWD        (-100)
#define O_RDONLY        00000000
#define O_WRONLY        00000001
#define O_CREAT         00000100
#define O_EXCL          00000200
#define O_NOCTTY        00000400
#define O_NONBLOCK      00004000
#define O_NOFOLLOW      00100000 /* ARM32 Linux O_NOFOLLOW */
#define O_CLOEXEC       02000000

#define PROT_READ       1
#define PROT_WRITE      2
#define MAP_PRIVATE     0x02
#define MAP_ANONYMOUS   0x20

#define S_IFMT          0170000U
#define S_IFREG         0100000U

#define EINTR           4
#define MMAP_ERR_MIN    0xFFFFF001U /* Linux syscall -MAX_ERRNO (-4095) */

/* Linux ARM32 EABI struct stat64 (arch/arm/include/uapi/asm/stat.h) */
struct arm_stat64 {
	uint64_t st_dev;
	uint8_t  __pad0[4];
	uint32_t __st_ino;
	uint32_t st_mode;
	uint32_t st_nlink;
	uint32_t st_uid;
	uint32_t st_gid;
	uint64_t st_rdev;
	uint8_t  __pad3[4];
	uint32_t __pad_align;
	int64_t  st_size;
	uint32_t st_blksize;
	uint32_t __pad_blocks;
	uint64_t st_blocks;
	uint32_t st_atime_sec;
	uint32_t st_atime_nsec;
	uint32_t st_mtime_sec;
	uint32_t st_mtime_nsec;
	uint32_t st_ctime_sec;
	uint32_t st_ctime_nsec;
	uint64_t st_ino;
};

_Static_assert(sizeof(struct arm_stat64) == 104U, "arm_stat64 size mismatch");
_Static_assert(offsetof(struct arm_stat64, st_mode) == 16U, "arm_stat64 st_mode offset");
_Static_assert(offsetof(struct arm_stat64, st_size) == 48U, "arm_stat64 st_size offset");

static inline int32_t arm_syscall1(int32_t nr, int32_t a0) {
	register int32_t r7 __asm__("r7") = nr;
	register int32_t r0 __asm__("r0") = a0;
	__asm__ volatile("svc #0" : "+r"(r0) : "r"(r7) : "memory");
	return r0;
}

static inline int32_t arm_syscall2(int32_t nr, int32_t a0, int32_t a1) {
	register int32_t r7 __asm__("r7") = nr;
	register int32_t r0 __asm__("r0") = a0;
	register int32_t r1 __asm__("r1") = a1;
	__asm__ volatile("svc #0" : "+r"(r0) : "r"(r7), "r"(r1) : "memory");
	return r0;
}

static inline int32_t arm_syscall3(int32_t nr, int32_t a0, int32_t a1, int32_t a2) {
	register int32_t r7 __asm__("r7") = nr;
	register int32_t r0 __asm__("r0") = a0;
	register int32_t r1 __asm__("r1") = a1;
	register int32_t r2 __asm__("r2") = a2;
	__asm__ volatile("svc #0" : "+r"(r0) : "r"(r7), "r"(r1), "r"(r2) : "memory");
	return r0;
}

static inline int32_t arm_syscall4(int32_t nr, int32_t a0, int32_t a1, int32_t a2, int32_t a3) {
	register int32_t r7 __asm__("r7") = nr;
	register int32_t r0 __asm__("r0") = a0;
	register int32_t r1 __asm__("r1") = a1;
	register int32_t r2 __asm__("r2") = a2;
	register int32_t r3 __asm__("r3") = a3;
	__asm__ volatile("svc #0" : "+r"(r0) : "r"(r7), "r"(r1), "r"(r2), "r"(r3) : "memory");
	return r0;
}

static inline int32_t arm_syscall6(int32_t nr, int32_t a0, int32_t a1, int32_t a2,
                                   int32_t a3, int32_t a4, int32_t a5) {
	register int32_t r7 __asm__("r7") = nr;
	register int32_t r0 __asm__("r0") = a0;
	register int32_t r1 __asm__("r1") = a1;
	register int32_t r2 __asm__("r2") = a2;
	register int32_t r3 __asm__("r3") = a3;
	register int32_t r4 __asm__("r4") = a4;
	register int32_t r5 __asm__("r5") = a5;
	__asm__ volatile("svc #0"
	                 : "+r"(r0)
	                 : "r"(r7), "r"(r1), "r"(r2), "r"(r3), "r"(r4), "r"(r5)
	                 : "memory");
	return r0;
}

#define RETRY_EINTR(expr) ({ int32_t _r; do { _r = (expr); } while (_r == -EINTR); _r; })

static int32_t sys_open_ro(const char *path) {
	return RETRY_EINTR(arm_syscall4(SYS_openat, AT_FDCWD, (int32_t)(uintptr_t)path,
	                                O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC, 0));
}

static int32_t sys_open_wo_excl(const char *path, uint32_t mode) {
	return RETRY_EINTR(arm_syscall4(SYS_openat, AT_FDCWD, (int32_t)(uintptr_t)path,
	                                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
	                                (int32_t)mode));
}

static int32_t sys_read(int32_t fd, void *buf, size_t len) {
	return RETRY_EINTR(arm_syscall3(SYS_read, fd, (int32_t)(uintptr_t)buf, (int32_t)len));
}

static int32_t sys_write(int32_t fd, const void *buf, size_t len) {
	return RETRY_EINTR(arm_syscall3(SYS_write, fd, (int32_t)(uintptr_t)buf, (int32_t)len));
}

static int32_t sys_close(int32_t fd) {
	return arm_syscall1(SYS_close, fd);
}

static int32_t sys_fchmod(int32_t fd, uint32_t mode) {
	return RETRY_EINTR(arm_syscall2(SYS_fchmod, fd, (int32_t)mode));
}

static void sys_unlink(const char *path) {
	(void)arm_syscall3(SYS_unlinkat, AT_FDCWD, (int32_t)(uintptr_t)path, 0);
}

static int sys_fstat_reg_size(int32_t fd, uint64_t *size) {
	struct arm_stat64 st;
	if (arm_syscall2(SYS_fstat64, fd, (int32_t)(uintptr_t)&st) < 0) {
		return -1;
	}
	if ((st.st_mode & S_IFMT) != S_IFREG || st.st_size < 0) {
		return -1;
	}
	*size = (uint64_t)st.st_size;
	return 0;
}

static uint8_t *sys_alloc_buf(size_t size) {
	int32_t r = arm_syscall6(SYS_mmap2, 0, (int32_t)size,
	                         PROT_READ | PROT_WRITE,
	                         MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	if ((uint32_t)r >= MMAP_ERR_MIN) {
		return NULL;
	}
	return (uint8_t *)(uintptr_t)(uint32_t)r;
}

static void sys_free_buf(uint8_t *buf, size_t size) {
	if (buf != NULL && size > 0) {
		(void)arm_syscall2(SYS_munmap, (int32_t)(uintptr_t)buf, (int32_t)size);
	}
}

/* Minimal freestanding primitives (noinline avoids SROA byte-scalarization on small structs). */
__attribute__((noinline))
void *memcpy(void *dst, const void *src, size_t n) {
	uint8_t *d = (uint8_t *)dst;
	const uint8_t *s = (const uint8_t *)src;
	for (size_t i = 0; i < n; i++) {
		d[i] = s[i];
		__asm__ volatile("" ::: "memory");
	}
	return dst;
}

__attribute__((noinline))
void *memset(void *dst, int c, size_t n) {
	uint8_t *d = (uint8_t *)dst;
	uint8_t v = (uint8_t)c;
	for (size_t i = 0; i < n; i++) {
		d[i] = v;
		__asm__ volatile("" ::: "memory");
	}
	return dst;
}

void __aeabi_memclr(void *dst, size_t n)  { (void)memset(dst, 0, n); }
void __aeabi_memclr4(void *dst, size_t n) { (void)memset(dst, 0, n); }
void __aeabi_memclr8(void *dst, size_t n) { (void)memset(dst, 0, n); }
void __aeabi_memcpy(void *dst, const void *src, size_t n)  { (void)memcpy(dst, src, n); }
void __aeabi_memcpy4(void *dst, const void *src, size_t n) { (void)memcpy(dst, src, n); }
void __aeabi_memcpy8(void *dst, const void *src, size_t n) { (void)memcpy(dst, src, n); }

int memcmp(const void *a, const void *b, size_t n) {
	const uint8_t *pa = (const uint8_t *)a;
	const uint8_t *pb = (const uint8_t *)b;
	for (size_t i = 0; i < n; i++) {
		if (pa[i] != pb[i]) {
			return (int)pa[i] - (int)pb[i];
		}
	}
	return 0;
}

#else /* Host libc build (for ASan / UBSan testing) */

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define RETRY_LIBC(expr) ({ ssize_t _r; do { _r = (expr); } while (_r < 0 && errno == EINTR); (_r < 0) ? -errno : (int32_t)_r; })

static int32_t sys_open_ro(const char *path) {
	return RETRY_LIBC(open(path, O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC));
}

static int32_t sys_open_wo_excl(const char *path, uint32_t mode) {
	return RETRY_LIBC(open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
	                       (mode_t)mode));
}

static int32_t sys_read(int32_t fd, void *buf, size_t len) {
	return RETRY_LIBC(read(fd, buf, len));
}

static int32_t sys_write(int32_t fd, const void *buf, size_t len) {
	return RETRY_LIBC(write(fd, buf, len));
}

static int32_t sys_close(int32_t fd) {
	return (close(fd) < 0) ? -errno : 0;
}

static int32_t sys_fchmod(int32_t fd, uint32_t mode) {
	return RETRY_LIBC(fchmod(fd, (mode_t)mode));
}

static void sys_unlink(const char *path) {
	(void)unlink(path);
}

static int sys_fstat_reg_size(int32_t fd, uint64_t *size) {
	struct stat st;
	if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0) {
		return -1;
	}
	*size = (uint64_t)st.st_size;
	return 0;
}

static uint8_t *sys_alloc_buf(size_t size) {
	void *p = mmap(NULL, size, PROT_READ | PROT_WRITE,
	               MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
	return (p == MAP_FAILED) ? NULL : (uint8_t *)p;
}

static void sys_free_buf(uint8_t *buf, size_t size) {
	if (buf != NULL && size > 0) {
		(void)munmap(buf, size);
	}
}

#endif /* PATCHER_NOSTDLIB */

/* =========================================================================
 * Basic Helpers
 * ========================================================================= */

static size_t cstr_len(const char *s) {
	size_t n = 0;
	while (s[n] != '\0') {
		n++;
	}
	return n;
}

static int cstr_eq(const char *a, const char *b) {
	while (*a != '\0' && *a == *b) {
		a++;
		b++;
	}
	return (*a == '\0' && *b == '\0') ? 1 : 0;
}

static int write_all(int32_t fd, const void *buf, size_t len) {
	const uint8_t *p = (const uint8_t *)buf;
	size_t off = 0;
	while (off < len) {
		int32_t n = sys_write(fd, p + off, len - off);
		if (n <= 0) {
			return -1;
		}
		off += (size_t)n;
	}
	return 0;
}

static int write_str(int32_t fd, const char *s) {
	return write_all(fd, s, cstr_len(s));
}

static void err_msg(const char *s) {
	static const char prefix[] = "elf_patcher: ";
	char line[192];
	size_t plen = sizeof(prefix) - 1U;
	size_t slen = cstr_len(s);
	if (plen + slen + 1U <= sizeof(line)) {
		memcpy(line, prefix, plen);
		memcpy(line + plen, s, slen);
		line[plen + slen] = '\n';
		(void)write_all(2, line, plen + slen + 1U);
	} else {
		(void)write_str(2, prefix);
		(void)write_str(2, s);
		(void)write_str(2, "\n");
	}
}

static int write_hex_u64(int32_t fd, uint64_t val, int min_digits) {
	static const char hex[] = "0123456789abcdef";
	char buf[20];
	char rev[16];
	int pos = 0;
	int n = 0;

	do {
		rev[n++] = hex[val & 0xFU];
		val >>= 4;
	} while (val != 0 && n < 16);

	while (n < min_digits && n < 16) {
		rev[n++] = '0';
	}

	buf[pos++] = '0';
	buf[pos++] = 'x';
	while (n > 0) {
		buf[pos++] = rev[--n];
	}
	buf[pos++] = '\n';
	return write_all(fd, buf, (size_t)pos);
}

static int parse_hex_u64(const char *s, uint64_t *out) {
	uint64_t v = 0;
	size_t digits = 0;
	if (s == NULL || s[0] != '0' || (s[1] != 'x' && s[1] != 'X')) {
		return -1;
	}
	s += 2;
	if (*s == '\0') {
		return -1;
	}
	while (*s != '\0') {
		uint64_t d;
		char c = *s++;
		if (c >= '0' && c <= '9') {
			d = (uint64_t)(c - '0');
		} else if (c >= 'a' && c <= 'f') {
			d = (uint64_t)(c - 'a' + 10);
		} else if (c >= 'A' && c <= 'F') {
			d = (uint64_t)(c - 'A' + 10);
		} else {
			return -1;
		}
		if (digits >= 16U) {
			return -1;
		}
		v = (v << 4) | d;
		digits++;
	}
	*out = v;
	return 0;
}

static uint16_t rd_u16(const uint8_t *p) {
	return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t rd_u32(const uint8_t *p) {
	return (uint32_t)p[0] |
	       ((uint32_t)p[1] << 8) |
	       ((uint32_t)p[2] << 16) |
	       ((uint32_t)p[3] << 24);
}

static uint64_t rd_u64(const uint8_t *p) {
	return (uint64_t)rd_u32(p) | ((uint64_t)rd_u32(p + 4) << 32);
}

static void wr_u16(uint8_t *p, uint16_t v) {
	p[0] = (uint8_t)(v & 0xFFU);
	p[1] = (uint8_t)((v >> 8) & 0xFFU);
}

static void wr_u32(uint8_t *p, uint32_t v) {
	p[0] = (uint8_t)(v & 0xFFU);
	p[1] = (uint8_t)((v >> 8) & 0xFFU);
	p[2] = (uint8_t)((v >> 16) & 0xFFU);
	p[3] = (uint8_t)((v >> 24) & 0xFFU);
}

static int ranges_overlap_u64(uint64_t a0, uint64_t a1, uint64_t b0, uint64_t b1) {
	return (a0 < b1 && b0 < a1) ? 1 : 0;
}

/* =========================================================================
 * File Buffer I/O
 * ========================================================================= */

struct file_buf {
	uint8_t *data;
	size_t   size;
};

static int read_entire_file(const char *path, struct file_buf *fb) {
	int32_t fd = -1;
	uint64_t fsize = 0;
	uint8_t *buf = NULL;
	size_t off = 0;
	uint8_t extra = 0;
	int rc = -1;

	fb->data = NULL;
	fb->size = 0;

	fd = sys_open_ro(path);
	if (fd < 0) {
		err_msg("failed to open input file");
		goto cleanup;
	}
	if (sys_fstat_reg_size(fd, &fsize) != 0) {
		err_msg("input is not a regular file");
		goto cleanup;
	}
	if (fsize == 0 || fsize > MAX_FILE_SIZE) {
		err_msg("input file size out of bounds");
		goto cleanup;
	}

	buf = sys_alloc_buf((size_t)fsize);
	if (buf == NULL) {
		err_msg("out of memory");
		goto cleanup;
	}

	while (off < (size_t)fsize) {
		int32_t n = sys_read(fd, buf + off, (size_t)fsize - off);
		if (n <= 0) {
			err_msg("short read on input file");
			goto cleanup;
		}
		off += (size_t)n;
	}

	/* Fail if file grew concurrently while reading. */
	if (sys_read(fd, &extra, 1) != 0) {
		err_msg("input file changed while reading");
		goto cleanup;
	}

	fb->data = buf;
	fb->size = (size_t)fsize;
	buf = NULL;
	rc = 0;

cleanup:
	if (buf != NULL) {
		sys_free_buf(buf, (size_t)fsize);
	}
	if (fd >= 0) {
		(void)sys_close(fd);
	}
	return rc;
}

static void free_file_buf(struct file_buf *fb) {
	sys_free_buf(fb->data, fb->size);
	fb->data = NULL;
	fb->size = 0;
}

/* Always create output atomically with O_CREAT|O_EXCL|O_NOFOLLOW (mode 0600 -> 0644). */
static int write_entire_file(const char *path, const uint8_t *data, size_t size) {
	int32_t fd = sys_open_wo_excl(path, FILE_MODE_CREATE);
	if (fd < 0) {
		err_msg("failed to create output file (must not already exist)");
		return -1;
	}

	if (write_all(fd, data, size) != 0 || sys_fchmod(fd, FILE_MODE_FINAL) != 0) {
		(void)sys_close(fd);
		sys_unlink(path);
		err_msg("failed to write output file");
		return -1;
	}

	if (sys_close(fd) != 0) {
		sys_unlink(path);
		err_msg("failed to close output file");
		return -1;
	}
	return 0;
}

/* =========================================================================
 * Common ELF Header Validation & ELF32 PT_LOAD Mapping
 * ========================================================================= */

#define ELF_STATE_NONE    0
#define ELF_STATE_STOCK   1
#define ELF_STATE_PATCHED 2

static int validate_elf_header(const uint8_t *buf, size_t size, size_t min_size,
                               uint8_t want_class, uint16_t want_type, uint16_t want_machine) {
	static const uint8_t magic[4] = { 0x7f, 'E', 'L', 'F' };
	if (size < min_size || memcmp(buf, magic, 4) != 0) {
		err_msg("not an ELF file");
		return -1;
	}
	if (buf[4] != want_class || buf[5] != ELF_DATA_LSB || buf[6] != ELF_VER_CURRENT) {
		err_msg(want_class == ELF_CLASS_32 ? "not a little-endian ELF32 file"
		                                   : "not a little-endian ELF64 file");
		return -1;
	}
	if (rd_u16(buf + 16) != want_type ||
	    rd_u16(buf + 18) != want_machine ||
	    rd_u32(buf + 20) != ELF_VER_CURRENT) {
		err_msg(want_class == ELF_CLASS_32 ? "not an ARM ELF32 shared object"
		                                   : "not an AArch64 relocatable kernel module");
		return -1;
	}
	return 0;
}

struct elf32_seg {
	uint32_t off;
	uint32_t vaddr;
	uint32_t filesz;
	uint32_t flags;
};

struct elf32_img {
	const uint8_t   *buf;
	size_t           size;
	uint32_t         phoff;
	uint32_t         ph_end;
	struct elf32_seg segs[MAX_PT_LOAD];
	uint32_t         nsegs;
};

static int elf32_range_hits_headers(const struct elf32_img *img, uint32_t off, uint32_t len) {
	uint64_t r0 = off;
	uint64_t r1 = (uint64_t)off + len;
	return ranges_overlap_u64(r0, r1, 0ULL, ELF32_EHDR_SIZE) ||
	       ranges_overlap_u64(r0, r1, img->phoff, img->ph_end);
}

static int parse_elf32_arm_so(const uint8_t *buf, size_t size, struct elf32_img *img) {
	uint16_t e_phentsize, e_phnum;
	uint32_t e_phoff;
	uint64_t ph_end;

	img->buf = buf;
	img->size = size;
	img->phoff = 0;
	img->ph_end = 0;
	img->nsegs = 0;

	if (validate_elf_header(buf, size, ELF32_EHDR_SIZE,
	                        ELF_CLASS_32, ELF_ET_DYN, ELF_EM_ARM) != 0) {
		return -1;
	}

	e_phoff     = rd_u32(buf + 28);
	e_phentsize = rd_u16(buf + 42);
	e_phnum     = rd_u16(buf + 44);

	if (e_phentsize != ELF32_PHDR_SIZE || e_phnum == 0U || e_phnum > MAX_PHNUM) {
		err_msg("invalid ELF32 program header table");
		return -1;
	}
	ph_end = (uint64_t)e_phoff + (uint64_t)e_phnum * (uint64_t)e_phentsize;
	if (ph_end > (uint64_t)size) {
		err_msg("ELF32 program headers exceed file size");
		return -1;
	}
	img->phoff = e_phoff;
	img->ph_end = (uint32_t)ph_end;

	for (uint32_t i = 0; i < e_phnum; i++) {
		const uint8_t *ph = buf + e_phoff + i * ELF32_PHDR_SIZE;
		uint32_t p_type   = rd_u32(ph + 0);
		uint32_t p_offset = rd_u32(ph + 4);
		uint32_t p_vaddr  = rd_u32(ph + 8);
		uint32_t p_filesz = rd_u32(ph + 16);
		uint32_t p_memsz  = rd_u32(ph + 20);
		uint32_t p_flags  = rd_u32(ph + 24);

		if (p_type != ELF_PT_LOAD || p_filesz == 0U) {
			continue;
		}
		if (p_filesz > p_memsz ||
		    (uint64_t)p_offset + (uint64_t)p_filesz > (uint64_t)size ||
		    (uint64_t)p_vaddr + (uint64_t)p_memsz > 0x100000000ULL) {
			err_msg("ELF32 PT_LOAD out of bounds");
			return -1;
		}
		if ((p_flags & ELF_PF_X) != 0U && (p_vaddr & 1U) != 0U) {
			err_msg("unaligned executable PT_LOAD vaddr");
			return -1;
		}
		for (uint32_t j = 0; j < img->nsegs; j++) {
			if (ranges_overlap_u64(p_vaddr, (uint64_t)p_vaddr + p_filesz,
			                       img->segs[j].vaddr,
			                       (uint64_t)img->segs[j].vaddr + img->segs[j].filesz) ||
			    ranges_overlap_u64(p_offset, (uint64_t)p_offset + p_filesz,
			                       img->segs[j].off,
			                       (uint64_t)img->segs[j].off + img->segs[j].filesz)) {
				err_msg("overlapping ELF32 PT_LOAD segments");
				return -1;
			}
		}
		if (img->nsegs >= MAX_PT_LOAD) {
			err_msg("too many ELF32 PT_LOAD segments");
			return -1;
		}
		img->segs[img->nsegs].off    = p_offset;
		img->segs[img->nsegs].vaddr  = p_vaddr;
		img->segs[img->nsegs].filesz = p_filesz;
		img->segs[img->nsegs].flags  = p_flags;
		img->nsegs++;
	}

	if (img->nsegs == 0U) {
		err_msg("ELF32 has no PT_LOAD segments");
		return -1;
	}
	return 0;
}

static int elf32_va_to_file(const struct elf32_img *img, uint32_t va,
                            uint32_t len, uint32_t req_flags, uint32_t *out_off) {
	for (uint32_t i = 0; i < img->nsegs; i++) {
		const struct elf32_seg *s = &img->segs[i];
		if ((s->flags & req_flags) != req_flags) {
			continue;
		}
		if (va >= s->vaddr && len <= s->filesz && (va - s->vaddr) <= (s->filesz - len)) {
			*out_off = s->off + (va - s->vaddr);
			return 0;
		}
	}
	return -1;
}

/* Boyer-Moore-Horspool count of needle (1..255 B) across PT_LOAD segments, capped at max_count. */
static uint32_t bmh_count_ptload(const struct elf32_img *img,
                                 const uint8_t *needle, uint32_t nlen,
                                 uint32_t req_flags, uint32_t max_count) {
	uint8_t skip[256];
	uint32_t count = 0;

	if (nlen == 0U || nlen > 255U) {
		return 0U;
	}
	memset(skip, (int)nlen, sizeof(skip));
	for (uint32_t k = 0; k + 1U < nlen; k++) {
		skip[needle[k]] = (uint8_t)(nlen - 1U - k);
	}

	for (uint32_t s = 0; s < img->nsegs; s++) {
		const struct elf32_seg *seg = &img->segs[s];
		if ((seg->flags & req_flags) != req_flags || seg->filesz < nlen) {
			continue;
		}
		const uint8_t *base = img->buf + seg->off;
		uint32_t limit = seg->filesz - nlen;
		uint32_t i = 0;
		uint8_t last = needle[nlen - 1U];

		while (i <= limit) {
			uint8_t tail = base[i + nlen - 1U];
			if (tail == last && memcmp(base + i, needle, nlen - 1U) == 0) {
				count++;
				if (count >= max_count) {
					return count;
				}
				i += 1U;
			} else {
				i += (uint32_t)skip[tail];
			}
		}
	}
	return count;
}

/* =========================================================================
 * Thumb / Thumb-2 Instruction Decoders & Encoders
 * ========================================================================= */

static int decode_thumb_b(uint16_t hw, uint32_t from_va, uint32_t *out_va) {
	int32_t imm11;
	int64_t target;
	if ((hw & 0xF800U) != 0xE000U) {
		return -1;
	}
	imm11 = (int32_t)(hw & 0x07FFU);
	if ((imm11 & 0x0400) != 0) {
		imm11 -= 0x0800;
	}
	target = (int64_t)from_va + 4 + ((int64_t)imm11 * 2);
	if (target < 0 || target > 0xFFFFFFFFLL) {
		return -1;
	}
	*out_va = (uint32_t)target;
	return 0;
}

static int encode_thumb_b(uint32_t from_va, uint32_t to_va, uint16_t *out_hw) {
	int64_t off = (int64_t)to_va - ((int64_t)from_va + 4);
	if (off < -2048 || off > 2046 || (off & 1) != 0) {
		return -1;
	}
	*out_hw = (uint16_t)(0xE000U | (uint32_t)(((uint64_t)off >> 1) & 0x07FFULL));
	return 0;
}

static int encode_thumb_cbz(uint8_t rn, uint32_t from_va, uint32_t to_va, uint16_t *out_hw) {
	int64_t off = (int64_t)to_va - ((int64_t)from_va + 4);
	uint32_t i_bit, imm5;
	if (rn >= 8U || off < 0 || off > 126 || (off & 1) != 0) {
		return -1;
	}
	i_bit = (uint32_t)((off >> 6) & 1);
	imm5  = (uint32_t)((off >> 1) & 0x1F);
	*out_hw = (uint16_t)(0xB100U | (i_bit << 9) | (imm5 << 3) | (uint32_t)rn);
	return 0;
}

static int encode_thumb2_ldrb_w(uint8_t rt, uint8_t rn, uint16_t imm12,
                                uint16_t *hw1, uint16_t *hw2) {
	if (rt >= 15U || rn >= 15U || imm12 >= 4096U) {
		return -1;
	}
	*hw1 = (uint16_t)(0xF890U | (uint32_t)rn);
	*hw2 = (uint16_t)(((uint32_t)rt << 12) | (uint32_t)imm12);
	return 0;
}

static int decode_thumb_ldr_pc(uint16_t hw, uint8_t expected_rt,
                               uint32_t from_va, uint32_t *out_pool_va) {
	uint64_t aligned_pc, pool;
	if ((hw & 0xF800U) != 0x4800U || ((hw >> 8) & 7U) != expected_rt) {
		return -1;
	}
	aligned_pc = ((uint64_t)from_va + 4ULL) & ~3ULL;
	pool = aligned_pc + (uint64_t)(hw & 0xFFU) * 4ULL;
	if (pool > 0xFFFFFFFCULL) {
		return -1;
	}
	*out_pool_va = (uint32_t)pool;
	return 0;
}

static int encode_thumb_ldr_pc(uint8_t rt, uint32_t from_va,
                               uint32_t pool_va, uint16_t *out_hw) {
	uint64_t aligned_pc = ((uint64_t)from_va + 4ULL) & ~3ULL;
	uint64_t off;
	if (rt >= 8U || (uint64_t)pool_va < aligned_pc) {
		return -1;
	}
	off = (uint64_t)pool_va - aligned_pc;
	if (off >= 1024ULL || (off & 3ULL) != 0ULL) {
		return -1;
	}
	*out_hw = (uint16_t)(0x4800U | ((uint32_t)rt << 8) | (uint32_t)(off >> 2));
	return 0;
}

/* Resolve `ldr rt, [pc, #imm]` + `add rt, pc` to target VA, pool VA, and pool file offset. */
static int resolve_pc_rel_pool_va(const struct elf32_img *img,
                                  uint16_t ldr_hw, uint8_t rt,
                                  uint32_t ldr_va, uint32_t add_pc_va,
                                  uint32_t *out_pool_va, uint32_t *out_pool_off,
                                  uint32_t *out_target_va) {
	uint32_t pool_va = 0, pool_foff = 0;
	if (decode_thumb_ldr_pc(ldr_hw, rt, ldr_va, &pool_va) != 0 ||
	    elf32_va_to_file(img, pool_va, 4U, ELF_PF_R, &pool_foff) != 0) {
		return -1;
	}
	if (out_pool_va != NULL) {
		*out_pool_va = pool_va;
	}
	if (out_pool_off != NULL) {
		*out_pool_off = pool_foff;
	}
	*out_target_va = (add_pc_va + 4U) + rd_u32(img->buf + pool_foff);
	return 0;
}

static int decode_thumb2_bl_or_blx(uint16_t hw1, uint16_t hw2, uint32_t from_va,
                                   int is_blx, uint32_t *out_va) {
	uint32_t S, J1, J2, I1, I2, imm10, uoff;
	int64_t off, base, target;

	if ((hw1 & 0xF800U) != 0xF000U) {
		return -1;
	}
	if (is_blx) {
		if ((hw2 & 0xD001U) != 0xC000U) {
			return -1;
		}
	} else {
		if ((hw2 & 0xD000U) != 0xD000U) {
			return -1;
		}
	}

	S     = (hw1 >> 10) & 1U;
	imm10 = hw1 & 0x03FFU;
	J1    = (hw2 >> 13) & 1U;
	J2    = (hw2 >> 11) & 1U;
	I1    = (~(J1 ^ S)) & 1U;
	I2    = (~(J2 ^ S)) & 1U;

	if (is_blx) {
		uint32_t imm10L = (hw2 >> 1) & 0x03FFU;
		uoff = (S << 24) | (I1 << 23) | (I2 << 22) | (imm10 << 12) | (imm10L << 2);
		base = (int64_t)(((uint64_t)from_va + 4ULL) & ~3ULL);
	} else {
		uint32_t imm11 = hw2 & 0x07FFU;
		uoff = (S << 24) | (I1 << 23) | (I2 << 22) | (imm10 << 12) | (imm11 << 1);
		base = (int64_t)from_va + 4;
	}

	off = (S != 0U) ? ((int64_t)uoff - (1LL << 25)) : (int64_t)uoff;
	target = base + off;
	if (target < 0 || target > 0xFFFFFFFFLL) {
		return -1;
	}
	*out_va = (uint32_t)target;
	return 0;
}

static int encode_thumb2_bl_or_blx(uint32_t from_va, uint32_t to_va, int is_blx,
                                   uint16_t *hw1, uint16_t *hw2) {
	int64_t base = is_blx
		? (int64_t)(((uint64_t)from_va + 4ULL) & ~3ULL)
		: ((int64_t)from_va + 4);
	int64_t off = (int64_t)to_va - base;
	uint32_t S, abs_off, imm10, I1, I2, J1, J2;

	if (is_blx) {
		if ((off & 3) != 0 || off < -(1LL << 24) || off > ((1LL << 24) - 4)) {
			return -1;
		}
	} else {
		if ((off & 1) != 0 || off < -(1LL << 24) || off > ((1LL << 24) - 2)) {
			return -1;
		}
	}

	S = (off < 0) ? 1U : 0U;
	abs_off = (off >= 0) ? (uint32_t)off : (uint32_t)(off + (1LL << 25));
	imm10 = (abs_off >> 12) & 0x03FFU;
	I1 = (abs_off >> 23) & 1U;
	I2 = (abs_off >> 22) & 1U;
	J1 = (~(I1 ^ S)) & 1U;
	J2 = (~(I2 ^ S)) & 1U;

	*hw1 = (uint16_t)(0xF000U | (S << 10) | imm10);
	if (is_blx) {
		uint32_t imm10L = (abs_off >> 2) & 0x03FFU;
		*hw2 = (uint16_t)(0xC000U | (J1 << 13) | (J2 << 11) | (imm10L << 1));
	} else {
		uint32_t imm11 = (abs_off >> 1) & 0x07FFU;
		*hw2 = (uint16_t)(0xD000U | (J1 << 13) | (J2 << 11) | imm11);
	}
	return 0;
}

/* =========================================================================
 * Audio HAL Analysis & Patching (check-hal / patch-hal)
 * ========================================================================= */

#define PATCH1_PRE_LEN      0x16U
#define PATCH1B_OFF_LDR_S   0x12U
#define PATCH1B_OFF_LDR_P   0x16U
#define PATCH1B_OFF_ADD_PC  0x18U
#define PATCH1B_OFF_B_END   0x20U
#define PATCH1A_LEN         31U /* sizeof("[%s:%d] atmos = %d, keys: [%s]") including NUL */
#define PATCH1B_LEN         34U
#define PATCH2_PRE_BYTES    4U
#define PATCH2_POST_BYTES   0x1CU /* 28 bytes from gate through trailing strb.w */
#define PATCH2_LEN          2U

static const char PATCH1A_STOCK[PATCH1A_LEN] = "[%s:%d] atmos = %d, keys: [%s]";
static const uint8_t PATCH1A_PATCHED[PATCH1A_LEN] = {
	'd', 't', 's', 'h', 'd', ';', 0,
	0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
};
static const char TRUEHD_PROP_STR[] = "ro.vendor.platform.is.aml_truehd_passthrough";

struct p1_cand {
	int      state;
	uint32_t b_off;
	uint32_t b_va;
	uint32_t str_off;
	uint32_t pool_va;
	uint32_t pool_off;
	uint32_t strlen_va;
	uint32_t snprintf_va;
	uint32_t ret_va;
	uint32_t ret_off;
};

struct hal_plan {
	int      state; /* ELF_STATE_STOCK or ELF_STATE_PATCHED */
	uint32_t p1a_off;
	uint32_t p1b_off;
	uint32_t p1b_va;
	uint8_t  p1b_code[PATCH1B_LEN];
	uint32_t p2_off;
};

static int build_patch1b_code(uint32_t b_va, uint16_t dts_cap_off,
                              uint32_t strlen_va, uint32_t snprintf_va,
                              uint32_t pool_va, uint32_t ret_va,
                              uint8_t out[PATCH1B_LEN]) {
	uint16_t hw1, hw2, hw;

	/* +0x00: ldrb.w r0, [r5, #dts_cap_off] */
	if (encode_thumb2_ldrb_w(0, 5, dts_cap_off, &hw1, &hw2) != 0) {
		return -1;
	}
	wr_u16(out + 0x00, hw1);
	wr_u16(out + 0x02, hw2);

	/* +0x04: cbz r0, B+0x20 */
	if (encode_thumb_cbz(0, b_va + 0x04U, b_va + PATCH1B_OFF_B_END, &hw) != 0) {
		return -1;
	}
	wr_u16(out + 0x04, hw);

	/* +0x06: mov r0, r4 */
	wr_u16(out + 0x06, THUMB_MOV_R0_R4);

	/* +0x08: mov.w r1, #0x100 */
	wr_u32(out + 0x08, THUMB2_MOVW_R1_0X100);

	/* +0x0c: blx __strlen_chk */
	if (encode_thumb2_bl_or_blx(b_va + 0x0CU, strlen_va, 1, &hw1, &hw2) != 0) {
		return -1;
	}
	wr_u16(out + 0x0C, hw1);
	wr_u16(out + 0x0E, hw2);

	/* +0x10: add r0, r4 */
	wr_u16(out + 0x10, THUMB_ADD_R0_R4);

	/* +0x12: mov.w r1, #-1 */
	wr_u32(out + 0x12, THUMB2_MOVW_R1_NEG1);

	/* +0x16: ldr r2, [pool_va] */
	if (encode_thumb_ldr_pc(2, b_va + PATCH1B_OFF_LDR_P, pool_va, &hw) != 0) {
		return -1;
	}
	wr_u16(out + PATCH1B_OFF_LDR_P, hw);

	/* +0x18: add r2, pc */
	wr_u16(out + PATCH1B_OFF_ADD_PC, THUMB_ADD_R2_PC);

	/* +0x1a: bl snprintf */
	if (encode_thumb2_bl_or_blx(b_va + 0x1AU, snprintf_va, 0, &hw1, &hw2) != 0) {
		return -1;
	}
	wr_u16(out + 0x1A, hw1);
	wr_u16(out + 0x1C, hw2);

	/* +0x1e: b RET */
	if (encode_thumb_b(b_va + 0x1EU, ret_va, &hw) != 0) {
		return -1;
	}
	wr_u16(out + 0x1E, hw);

	/* +0x20: b RET (skip target) */
	if (encode_thumb_b(b_va + PATCH1B_OFF_B_END, ret_va, &hw) != 0) {
		return -1;
	}
	wr_u16(out + PATCH1B_OFF_B_END, hw);
	return 0;
}

static int elf32_match_cstr_va(const struct elf32_img *img, uint32_t va,
                               const char *expected, uint32_t exp_len) {
	uint32_t foff = 0;
	if (elf32_va_to_file(img, va, exp_len + 1U, ELF_PF_R, &foff) != 0) {
		return 0;
	}
	return memcmp(img->buf + foff, expected, exp_len + 1U) == 0;
}

/* Cold Patch 2 verifier (marked noinline to keep analyze_hal's hot scan loop register-light). */
__attribute__((noinline))
static int probe_patch2(const struct elf32_img *img, const uint8_t *base,
                        uint32_t p2_va, uint32_t i, uint16_t *out_cap_off,
                        uint32_t *out_pool1_off, uint32_t *out_pool2_off) {
	uint16_t gate, strb_hw2;
	uint32_t bl_va, tmp_foff, str_r2_va, str_r3_va, pool1_off = 0, pool2_off = 0;
	int st;

	if (rd_u32(base + i + 0x0AU) != THUMB2_MOVW_R1_NEG1 ||
	    rd_u32(base + i + 0x0EU) != THUMB_ADD_R2_R3_PC) {
		return ELF_STATE_NONE;
	}
	/* ldr.w r0, [r9, #imm12] (survives struct aml_audio_device offset shifts) */
	if (rd_u16(base + i - 0x04U) != 0xF8D9U ||
	    (rd_u16(base + i - 0x02U) & 0xF000U) != 0x0000U) {
		return ELF_STATE_NONE;
	}
	gate = rd_u16(base + i);
	if (gate == THUMB_CBZ_R0_P14) {
		st = ELF_STATE_STOCK;
	} else if (gate == THUMB_NOP) {
		st = ELF_STATE_PATCHED;
	} else {
		return ELF_STATE_NONE;
	}
	if (rd_u16(base + i + 0x16U) != THUMB_ADD_R11_R0 ||
	    rd_u16(base + i + 0x18U) != 0xF886U) { /* strb.w r7, [r6, #imm12] */
		return ELF_STATE_NONE;
	}
	strb_hw2 = rd_u16(base + i + 0x1AU);
	if ((strb_hw2 & 0xF000U) != 0x7000U) {
		return ELF_STATE_NONE;
	}
	if (decode_thumb2_bl_or_blx(rd_u16(base + i + 0x12U), rd_u16(base + i + 0x14U),
	                            p2_va + 0x12U, 0, &bl_va) != 0 ||
	    elf32_va_to_file(img, bl_va, 2U, ELF_PF_X, &tmp_foff) != 0) {
		return ELF_STATE_NONE;
	}
	if (resolve_pc_rel_pool_va(img, rd_u16(base + i + 0x02U), 2,
	                           p2_va + 0x02U, p2_va + 0x0EU, NULL, &pool1_off, &str_r2_va) != 0 ||
	    resolve_pc_rel_pool_va(img, rd_u16(base + i + 0x04U), 3,
	                           p2_va + 0x04U, p2_va + 0x10U, NULL, &pool2_off, &str_r3_va) != 0) {
		return ELF_STATE_NONE;
	}
	if (!elf32_match_cstr_va(img, str_r2_va, "|%s", 3U) ||
	    !elf32_match_cstr_va(img, str_r3_va, "AUDIO_FORMAT_DTS_HD", 19U)) {
		return ELF_STATE_NONE;
	}
	*out_cap_off = strb_hw2 & 0x0FFFU;
	*out_pool1_off = pool1_off;
	*out_pool2_off = pool2_off;
	return st;
}

/* Check Patch 1a literal-pool string target for either stock or patched Patch 1b slot. */
static int match_p1_pool_str(const struct elf32_img *img, uint32_t b_off, uint32_t b_va,
                             uint32_t ldr_slot, const uint8_t *want_str,
                             uint32_t *out_pool_va, uint32_t *out_pool_off,
                             uint32_t *out_str_off) {
	uint32_t pool_va = 0, pool_off = 0, str_va = 0, str_off = 0;
	if (resolve_pc_rel_pool_va(img, rd_u16(img->buf + b_off + ldr_slot), 2,
	                           b_va + ldr_slot, b_va + PATCH1B_OFF_ADD_PC,
	                           &pool_va, &pool_off, &str_va) != 0) {
		return 0;
	}
	if (elf32_va_to_file(img, str_va, PATCH1A_LEN, ELF_PF_R, &str_off) != 0 ||
	    memcmp(img->buf + str_off, want_str, PATCH1A_LEN) != 0) {
		return 0;
	}
	*out_pool_va = pool_va;
	if (out_pool_off != NULL) {
		*out_pool_off = pool_off;
	}
	*out_str_off = str_off;
	return 1;
}

/* Cold Patch 1 verifier (marked noinline to keep analyze_hal's hot scan loop register-light). */
__attribute__((noinline))
static int probe_patch1(const struct elf32_img *img, const struct elf32_seg *seg,
                        const uint8_t *base, uint32_t i, struct p1_cand *out) {
	uint32_t pre_va, b_off, b_va, strlen_va, snprintf_va, ret_va, ret_off = 0, tmp_foff;
	uint32_t pool_va = 0, pool_off = 0, str_off = 0;
	uint16_t mov_hw1, mov_hw2;
	int st;

	if (rd_u16(base + i) != THUMB_MOV_R0_R4 ||
	    rd_u16(base + i + 0x0AU) != THUMB_ADD_R0_R4 ||
	    rd_u32(base + i + 0x0CU) != THUMB2_MOVW_R1_NEG1 ||
	    rd_u16(base + i + 0x10U) != THUMB_MOV_R2_R6) {
		return ELF_STATE_NONE;
	}

	pre_va = seg->vaddr + i;
	if (decode_thumb2_bl_or_blx(rd_u16(base + i + 0x06U), rd_u16(base + i + 0x08U),
	                            pre_va + 0x06U, 1, &strlen_va) != 0 ||
	    decode_thumb2_bl_or_blx(rd_u16(base + i + 0x12U), rd_u16(base + i + 0x14U),
	                            pre_va + 0x12U, 0, &snprintf_va) != 0 ||
	    elf32_va_to_file(img, strlen_va, 4U, ELF_PF_X, &tmp_foff) != 0 ||
	    elf32_va_to_file(img, snprintf_va, 2U, ELF_PF_X, &tmp_foff) != 0) {
		return ELF_STATE_NONE;
	}

	b_off = seg->off + i + PATCH1_PRE_LEN;
	b_va  = pre_va + PATCH1_PRE_LEN;

	if (rd_u16(img->buf + b_off + PATCH1B_OFF_ADD_PC) != THUMB_ADD_R2_PC ||
	    decode_thumb_b(rd_u16(img->buf + b_off + PATCH1B_OFF_B_END),
	                   b_va + PATCH1B_OFF_B_END, &ret_va) != 0 ||
	    elf32_va_to_file(img, ret_va, 2U, ELF_PF_X, &ret_off) != 0 ||
	    rd_u16(img->buf + ret_off) != THUMB_MOV_R0_R4) {
		return ELF_STATE_NONE;
	}

	/*
	 * Stock: ldrb.w r0, [r5, #imm12]; followed by 4-byte __LINE__ load into r1
	 * (either Thumb-2 T3 MOVW r1, #imm16 or T2 MOV.W r1, #const); ... ldr r2 at B+0x12.
	 */
	mov_hw1 = rd_u16(img->buf + b_off + 0x04U);
	mov_hw2 = rd_u16(img->buf + b_off + 0x06U);
	if (rd_u16(img->buf + b_off + 0x00U) == 0xF895U &&
	    (rd_u16(img->buf + b_off + 0x02U) & 0xF000U) == 0x0000U &&
	    ((mov_hw1 & 0xFBF0U) == 0xF240U || (mov_hw1 & 0xFBFFU) == 0xF04FU) &&
	    (mov_hw2 & 0x8F00U) == 0x0100U &&
	    match_p1_pool_str(img, b_off, b_va, PATCH1B_OFF_LDR_S,
	                      (const uint8_t *)PATCH1A_STOCK, &pool_va, &pool_off, &str_off)) {
		st = ELF_STATE_STOCK;
	} else if (match_p1_pool_str(img, b_off, b_va, PATCH1B_OFF_LDR_P,
	                             PATCH1A_PATCHED, &pool_va, &pool_off, &str_off)) {
		st = ELF_STATE_PATCHED;
	} else {
		return ELF_STATE_NONE;
	}

	out->state       = st;
	out->b_off       = b_off;
	out->b_va        = b_va;
	out->str_off     = str_off;
	out->pool_va     = pool_va;
	out->pool_off    = pool_off;
	out->strlen_va   = strlen_va;
	out->snprintf_va = snprintf_va;
	out->ret_va      = ret_va;
	out->ret_off     = ret_off;
	return st;
}

/*
 * Single-pass, single-load scan over PF_X segments for both Patch 1 and Patch 2.
 * Returns EXIT_OK on success, EXIT_NO_TRUEHD_PROP if TrueHD property is absent, or EXIT_ERR.
 */
static int analyze_hal(const struct elf32_img *img, struct hal_plan *plan) {
	uint32_t p1_matches = 0;
	uint32_t p2_matches = 0;
	uint32_t p2_off = 0, p2_pool1_off = 0, p2_pool2_off = 0;
	int p2_state = ELF_STATE_NONE;
	uint16_t dts_cap_off = 0;
	struct p1_cand p1;

	memset(&p1, 0, sizeof(p1));

	for (uint32_t s = 0; s < img->nsegs; s++) {
		const struct elf32_seg *seg = &img->segs[s];
		if ((seg->flags & ELF_PF_X) == 0U || seg->filesz < 6U) {
			continue;
		}
		const uint8_t *base = img->buf + seg->off;
		uint32_t limit = seg->filesz - 4U;
		for (uint32_t pos = 2U; pos <= limit; pos += 2U) {
			uint32_t w = rd_u32(base + pos);
			if (w == THUMB2_ADD_R0_R10_11) {
				if (pos >= (PATCH2_PRE_BYTES + 6U)) {
					uint32_t i = pos - 6U;
					if (i + PATCH2_POST_BYTES <= seg->filesz) {
						uint16_t cap = 0;
						uint32_t pool1 = 0, pool2 = 0;
						int st2 = probe_patch2(img, base, seg->vaddr + i, i,
						                       &cap, &pool1, &pool2);
						if (st2 != ELF_STATE_NONE) {
							p2_matches++;
							p2_off = seg->off + i;
							p2_pool1_off = pool1;
							p2_pool2_off = pool2;
							p2_state = st2;
							dts_cap_off = cap;
							if (p2_matches > 1U) {
								err_msg("HAL Patch 2 signature is ambiguous");
								return EXIT_ERR;
							}
						}
					}
				}
			} else if (w == THUMB2_MOVW_R1_0X100) {
				uint32_t i = pos - 2U;
				if (i + PATCH1_PRE_LEN + PATCH1B_LEN <= seg->filesz) {
					struct p1_cand cand;
					if (probe_patch1(img, seg, base, i, &cand) != ELF_STATE_NONE) {
						p1_matches++;
						p1 = cand;
						if (p1_matches > 1U) {
							err_msg("HAL Patch 1 signature is ambiguous");
							return EXIT_ERR;
						}
					}
				}
			}
		}
	}

	if (p2_matches != 1U) {
		err_msg("HAL Patch 2 signature not found");
		return EXIT_ERR;
	}
	if (p1_matches != 1U) {
		err_msg("HAL Patch 1 signature not found");
		return EXIT_ERR;
	}
	if (p1.state != p2_state) {
		err_msg("HAL patches are in an inconsistent/mixed state");
		return EXIT_ERR;
	}

	if (build_patch1b_code(p1.b_va, dts_cap_off, p1.strlen_va, p1.snprintf_va,
	                       p1.pool_va, p1.ret_va, plan->p1b_code) != 0) {
		err_msg("HAL Patch 1b target out of Thumb-2 branch/pool range");
		return EXIT_ERR;
	}
	if (p1.state == ELF_STATE_PATCHED &&
	    memcmp(img->buf + p1.b_off, plan->p1b_code, PATCH1B_LEN) != 0) {
		err_msg("HAL Patch 1b bytes do not match expected patched code");
		return EXIT_ERR;
	}

	/*
	 * Reject crafted ELFs whose mutated sites overlap ELF headers, each other,
	 * or any read-only slot referenced by Patch 1 / Patch 2 verification.
	 */
	const struct { uint32_t off; uint32_t len; } mutated[3] = {
		{ p1.str_off, PATCH1A_LEN },
		{ p1.b_off,   PATCH1B_LEN },
		{ p2_off,     PATCH2_LEN  }
	};
	const struct { uint32_t off; uint32_t len; } referenced[4] = {
		{ p1.pool_off,  4U },
		{ p1.ret_off,   2U },
		{ p2_pool1_off, 4U },
		{ p2_pool2_off, 4U }
	};
	for (size_t a = 0; a < 3; a++) {
		if (elf32_range_hits_headers(img, mutated[a].off, mutated[a].len)) {
			err_msg("HAL patch site overlaps ELF headers");
			return EXIT_ERR;
		}
		for (size_t b = a + 1; b < 3; b++) {
			if (ranges_overlap_u64(mutated[a].off, (uint64_t)mutated[a].off + mutated[a].len,
			                       mutated[b].off, (uint64_t)mutated[b].off + mutated[b].len)) {
				err_msg("HAL patch sites overlap each other");
				return EXIT_ERR;
			}
		}
		for (size_t r = 0; r < 4; r++) {
			if (ranges_overlap_u64(mutated[a].off, (uint64_t)mutated[a].off + mutated[a].len,
			                       referenced[r].off, (uint64_t)referenced[r].off + referenced[r].len)) {
				err_msg("HAL patch site overlaps literal pool or return target");
				return EXIT_ERR;
			}
		}
	}

	if (p1.state == ELF_STATE_STOCK) {
		if (bmh_count_ptload(img, (const uint8_t *)PATCH1A_STOCK, PATCH1A_LEN, 0U, 2U) != 1U) {
			err_msg("HAL Patch 1a target string is not unique");
			return EXIT_ERR;
		}
	}

	if (bmh_count_ptload(img, (const uint8_t *)TRUEHD_PROP_STR,
	                     (uint32_t)(sizeof(TRUEHD_PROP_STR) - 1U), 0U, 1U) == 0U) {
		err_msg("audio HAL has no TrueHD passthrough switch");
		return EXIT_NO_TRUEHD_PROP;
	}

	plan->state = p1.state;
	plan->p1a_off = p1.str_off;
	plan->p1b_off = p1.b_off;
	plan->p1b_va  = p1.b_va;
	plan->p2_off  = p2_off;
	return EXIT_OK;
}

static int load_and_analyze_hal(const char *path, struct file_buf *fb,
                                struct elf32_img *img, struct hal_plan *plan) {
	int rc;
	if (read_entire_file(path, fb) != 0) {
		return EXIT_ERR;
	}
	if (parse_elf32_arm_so(fb->data, fb->size, img) != 0) {
		free_file_buf(fb);
		return EXIT_ERR;
	}
	rc = analyze_hal(img, plan);
	if (rc != EXIT_OK) {
		free_file_buf(fb);
		return rc;
	}
	return EXIT_OK;
}

static int cmd_check_hal(const char *path) {
	struct file_buf fb;
	struct elf32_img img;
	struct hal_plan plan;
	int rc = load_and_analyze_hal(path, &fb, &img, &plan);
	if (rc != EXIT_OK) {
		return rc;
	}
	rc = (write_str(1, (plan.state == ELF_STATE_STOCK) ? "stock\n" : "patched\n") == 0)
	         ? EXIT_OK : EXIT_ERR;
	free_file_buf(&fb);
	return rc;
}

static int cmd_patch_hal(const char *in_path, const char *out_path) {
	struct file_buf fb;
	struct elf32_img img;
	struct hal_plan plan;
	uint32_t verify_pool_va = 0, verify_str_off = 0;
	int rc = load_and_analyze_hal(in_path, &fb, &img, &plan);
	if (rc != EXIT_OK) {
		return rc;
	}
	if (plan.state != ELF_STATE_STOCK) {
		err_msg("input HAL is already patched (expected stock HAL)");
		rc = EXIT_ALREADY_PATCHED;
		goto cleanup;
	}

	/* Apply Patch 1a (31 B), Patch 1b (34 B), Patch 2 (2 B). */
	memcpy(fb.data + plan.p1a_off, PATCH1A_PATCHED, PATCH1A_LEN);
	memcpy(fb.data + plan.p1b_off, plan.p1b_code, PATCH1B_LEN);
	wr_u16(fb.data + plan.p2_off, THUMB_NOP);

	/* O(1) round-trip self-verification of patched Patch 1b's literal-pool -> Patch 1a string link. */
	if (!match_p1_pool_str(&img, plan.p1b_off, plan.p1b_va, PATCH1B_OFF_LDR_P,
	                       PATCH1A_PATCHED, &verify_pool_va, NULL, &verify_str_off) ||
	    verify_str_off != plan.p1a_off) {
		err_msg("internal self-verification failed after HAL patching");
		rc = EXIT_ERR;
		goto cleanup;
	}

	rc = (write_entire_file(out_path, fb.data, fb.size) == 0) ? EXIT_OK : EXIT_WRITE_ERR;

cleanup:
	free_file_buf(&fb);
	return rc;
}

/* =========================================================================
 * libamladecs.so Analysis & Patching (check-amladecs / patch-amladecs)
 * ========================================================================= */

struct byte_patch {
	uint32_t off;
	uint32_t len;
	uint8_t  old_b[6];
	uint8_t  new_b[6];
};

static const struct byte_patch AMLADECS_PATCHES[3] = {
	{ 0x00U, 4U, { 0x4f, 0xf0, 0x30, 0x60 }, { 0x4f, 0xf0, 0x40, 0x60 } },
	{ 0x26U, 2U, { 0x02, 0x21 },             { 0x08, 0x21 } },
	{ 0x2EU, 6U, { 0x18, 0xbf, 0x4b, 0xf6, 0x80, 0x33 },
	             { 0x00, 0xbf, 0x00, 0xbf, 0x00, 0xbf } }
};

#define AMLADECS_NPATCHES (sizeof(AMLADECS_PATCHES) / sizeof(AMLADECS_PATCHES[0]))

static int amladecs_tail_matches(const uint8_t *p, int want_patched) {
	for (size_t k = 1; k < AMLADECS_NPATCHES; k++) {
		const uint8_t *want = want_patched ? AMLADECS_PATCHES[k].new_b : AMLADECS_PATCHES[k].old_b;
		if (memcmp(p + AMLADECS_PATCHES[k].off, want, AMLADECS_PATCHES[k].len) != 0) {
			return 0;
		}
	}
	return 1;
}

static int analyze_amladecs(const struct elf32_img *img, int *out_state, uint32_t *out_off) {
	const uint32_t old_fmt = rd_u32(AMLADECS_PATCHES[0].old_b);
	const uint32_t new_fmt = rd_u32(AMLADECS_PATCHES[0].new_b);
	const uint32_t window  = AMLADECS_PATCHES[AMLADECS_NPATCHES - 1U].off +
	                         AMLADECS_PATCHES[AMLADECS_NPATCHES - 1U].len;
	uint32_t stock_matches = 0;
	uint32_t patched_matches = 0;
	uint32_t match_off = 0;

	for (uint32_t s = 0; s < img->nsegs; s++) {
		const struct elf32_seg *seg = &img->segs[s];
		if ((seg->flags & ELF_PF_X) == 0U || seg->filesz < window) {
			continue;
		}
		const uint8_t *base = img->buf + seg->off;
		for (uint32_t i = 0U; i + window <= seg->filesz; i += 2U) {
			uint32_t w = rd_u32(base + i);
			int is_patched;
			if (w == old_fmt) {
				is_patched = 0;
			} else if (w == new_fmt) {
				is_patched = 1;
			} else {
				continue;
			}
			if (amladecs_tail_matches(base + i, is_patched)) {
				uint32_t *cnt = is_patched ? &patched_matches : &stock_matches;
				(*cnt)++;
				match_off = seg->off + i;
				if (*cnt > 1U) {
					err_msg("libamladecs.so patch signature is ambiguous");
					return -1;
				}
			}
		}
	}

	if ((stock_matches == 1U && patched_matches == 0U) ||
	    (stock_matches == 0U && patched_matches == 1U)) {
		if (elf32_range_hits_headers(img, match_off, window)) {
			err_msg("libamladecs.so patch site overlaps ELF headers");
			return -1;
		}
		*out_state = (stock_matches == 1U) ? ELF_STATE_STOCK : ELF_STATE_PATCHED;
		*out_off = match_off;
		return 0;
	}
	err_msg((stock_matches == 0U && patched_matches == 0U)
	        ? "libamladecs.so patch signature not found"
	        : "libamladecs.so patch signature is ambiguous");
	return -1;
}

static int load_and_analyze_amladecs(const char *path, struct file_buf *fb,
                                     struct elf32_img *img, int *state, uint32_t *match_off) {
	if (read_entire_file(path, fb) != 0) {
		return -1;
	}
	if (parse_elf32_arm_so(fb->data, fb->size, img) != 0 ||
	    analyze_amladecs(img, state, match_off) != 0) {
		free_file_buf(fb);
		return -1;
	}
	return 0;
}

static int cmd_check_amladecs(const char *path) {
	struct file_buf fb;
	struct elf32_img img;
	int state = ELF_STATE_NONE;
	uint32_t match_off = 0;
	int rc;

	if (load_and_analyze_amladecs(path, &fb, &img, &state, &match_off) != 0) {
		return EXIT_ERR;
	}
	rc = (write_str(1, (state == ELF_STATE_STOCK) ? "stock\n" : "patched\n") == 0)
	         ? EXIT_OK : EXIT_ERR;
	free_file_buf(&fb);
	return rc;
}

static int cmd_patch_amladecs(const char *in_path, const char *out_path) {
	struct file_buf fb;
	struct elf32_img img;
	int state = ELF_STATE_NONE;
	uint32_t match_off = 0;
	int rc = EXIT_ERR;

	if (load_and_analyze_amladecs(in_path, &fb, &img, &state, &match_off) != 0) {
		return EXIT_ERR;
	}
	if (state != ELF_STATE_STOCK) {
		err_msg("libamladecs.so is already patched");
		rc = EXIT_ALREADY_PATCHED;
		goto cleanup;
	}

	for (size_t k = 0; k < AMLADECS_NPATCHES; k++) {
		memcpy(fb.data + match_off + AMLADECS_PATCHES[k].off,
		       AMLADECS_PATCHES[k].new_b, AMLADECS_PATCHES[k].len);
	}

	rc = (write_entire_file(out_path, fb.data, fb.size) == 0) ? EXIT_OK : EXIT_WRITE_ERR;

cleanup:
	free_file_buf(&fb);
	return rc;
}

/* =========================================================================
 * ELF64 (AArch64 Kernel Module) .data Offset Finder (find-t9015-offset)
 * ========================================================================= */

static int t9015_stream_matches(const uint8_t *p, uint32_t ch_max) {
	return rd_u64(p + T9015_OFF_FORMATS) == T9015_STOCK_FORMATS &&
	       rd_u32(p + T9015_OFF_RATES)   == T9015_OLD_RATES &&
	       rd_u32(p + T9015_OFF_CH_MIN)  == T9015_CH_MIN &&
	       rd_u32(p + T9015_OFF_CH_MAX)  == ch_max;
}

static int find_t9015_in_ko(const uint8_t *buf, size_t size, uint64_t *out_play_off) {
	uint16_t e_shentsize, e_shnum, e_shstrndx;
	uint64_t e_shoff;
	const uint8_t *shstr_hdr;
	uint32_t shstr_type;
	uint64_t shstr_off, shstr_size;
	uint32_t data_sections = 0;
	uint32_t data_off = 0, data_size = 0;
	uint32_t matches = 0;
	uint32_t found_off = 0;

	if (validate_elf_header(buf, size, ELF64_EHDR_SIZE,
	                        ELF_CLASS_64, ELF_ET_REL, ELF_EM_AARCH64) != 0) {
		return -1;
	}

	e_shoff     = rd_u64(buf + 40);
	e_shentsize = rd_u16(buf + 58);
	e_shnum     = rd_u16(buf + 60);
	e_shstrndx  = rd_u16(buf + 62);

	if (e_shentsize != ELF64_SHDR_SIZE || e_shnum == 0U || e_shnum > MAX_SHNUM ||
	    e_shstrndx >= e_shnum) {
		err_msg("invalid ELF64 section header table");
		return -1;
	}
	if (e_shoff > (uint64_t)size ||
	    (uint64_t)e_shnum * ELF64_SHDR_SIZE > (uint64_t)size - e_shoff) {
		err_msg("ELF64 section headers exceed file size");
		return -1;
	}

	shstr_hdr  = buf + e_shoff + (uint64_t)e_shstrndx * ELF64_SHDR_SIZE;
	shstr_type = rd_u32(shstr_hdr + ELF64_SH_TYPE_OFF);
	shstr_off  = rd_u64(shstr_hdr + ELF64_SH_OFFSET_OFF);
	shstr_size = rd_u64(shstr_hdr + ELF64_SH_SIZE_OFF);
	if (shstr_type != ELF_SHT_STRTAB || shstr_size == 0ULL ||
	    shstr_off > (uint64_t)size || shstr_size > (uint64_t)size - shstr_off) {
		err_msg("invalid ELF64 .shstrtab section");
		return -1;
	}

	for (uint32_t i = 0; i < e_shnum; i++) {
		const uint8_t *sh = buf + e_shoff + (uint64_t)i * ELF64_SHDR_SIZE;
		uint32_t sh_name  = rd_u32(sh + ELF64_SH_NAME_OFF);
		uint32_t sh_type  = rd_u32(sh + ELF64_SH_TYPE_OFF);
		uint64_t sh_flags = rd_u64(sh + ELF64_SH_FLAGS_OFF);
		uint64_t sh_off   = rd_u64(sh + ELF64_SH_OFFSET_OFF);
		uint64_t sh_sz    = rd_u64(sh + ELF64_SH_SIZE_OFF);

		if (sh_type != ELF_SHT_PROGBITS ||
		    (sh_flags & ELF_SHF_WRITE_ALLOC) != ELF_SHF_WRITE_ALLOC ||
		    (uint64_t)sh_name >= shstr_size) {
			continue;
		}
		if (shstr_size - (uint64_t)sh_name >= 6ULL &&
		    memcmp(buf + shstr_off + sh_name, ".data", 6) == 0) {
			if (sh_off > (uint64_t)size || sh_sz > (uint64_t)size - sh_off) {
				err_msg("ELF64 .data section out of bounds");
				return -1;
			}
			data_sections++;
			data_off = (uint32_t)sh_off;
			data_size = (uint32_t)sh_sz;
		}
	}

	if (data_sections != 1U) {
		err_msg(data_sections == 0U ? "ELF64 .data section not found"
		                            : "multiple ELF64 .data sections found");
		return -1;
	}
	if (data_size < T9015_PAIR_SIZE) {
		err_msg("T9015 .data section too small");
		return -1;
	}

	for (uint32_t off = 0; off + T9015_PAIR_SIZE <= data_size; off += 8U) {
		const uint8_t *p = buf + data_off + off;
		if (t9015_stream_matches(p, T9015_PLAY_CH_MAX) &&
		    t9015_stream_matches(p + T9015_CAP_DELTA, T9015_CAP_CH_MAX)) {
			matches++;
			found_off = off;
			if (matches > 1U) {
				err_msg("T9015 stream struct match is ambiguous in .data");
				return -1;
			}
		}
	}

	if (matches != 1U) {
		err_msg("T9015 playback/capture stream struct not found in .data");
		return -1;
	}
	*out_play_off = found_off;
	return 0;
}

static int cmd_find_t9015_offset(const char *ko_path, const char *base_hex) {
	struct file_buf fb;
	uint64_t play_off = 0;

	if (read_entire_file(ko_path, &fb) != 0) {
		return EXIT_ERR;
	}
	if (find_t9015_in_ko(fb.data, fb.size, &play_off) != 0) {
		free_file_buf(&fb);
		return EXIT_ERR;
	}
	free_file_buf(&fb);

	if (base_hex == NULL) {
		return (write_hex_u64(1, play_off, 1) == 0) ? EXIT_OK : EXIT_ERR;
	}

	uint64_t base = 0;
	uint64_t adj = 0;
	if (parse_hex_u64(base_hex, &base) != 0 ||
	    base < ARM64_KERNEL_VA_MIN || (base & 7ULL) != 0ULL) {
		err_msg("invalid 64-bit aligned AArch64 kernel VA for sections/.data");
		return EXIT_ERR;
	}
	if (play_off >= (uint64_t)T9015_STOCK_PLAY_OFF) {
		uint64_t delta = play_off - (uint64_t)T9015_STOCK_PLAY_OFF;
		if (base > UINT64_MAX - delta) {
			err_msg("adjusted data_base overflow");
			return EXIT_ERR;
		}
		adj = base + delta;
	} else {
		uint64_t delta = (uint64_t)T9015_STOCK_PLAY_OFF - play_off;
		if (base - ARM64_KERNEL_VA_MIN < delta) {
			err_msg("adjusted data_base underflow below kernel VA space");
			return EXIT_ERR;
		}
		adj = base - delta;
	}
	if (adj > UINT64_MAX - ((uint64_t)T9015_STOCK_PLAY_OFF + T9015_PAIR_SIZE)) {
		err_msg("adjusted data_base pointer range overflow");
		return EXIT_ERR;
	}

	return (write_hex_u64(1, adj, 16) == 0) ? EXIT_OK : EXIT_ERR;
}

/* =========================================================================
 * CLI Entrypoint
 * ========================================================================= */

static int usage_error(void) {
	(void)write_str(2,
	          "usage:\n"
	          "  elf_patcher check-hal <hal.so>\n"
	          "  elf_patcher patch-hal <in.so> <out.so>\n"
	          "  elf_patcher check-amladecs <lib.so>\n"
	          "  elf_patcher patch-amladecs <in.so> <out.so>\n"
	          "  elf_patcher find-t9015-offset <ko> [sections_data_hex]\n");
	return EXIT_USAGE;
}

int patcher_main(int argc, char **argv) {
	if (argc < 2 || argv == NULL || argv[1] == NULL) {
		return usage_error();
	}
	if (cstr_eq(argv[1], "check-hal")) {
		return (argc == 3) ? cmd_check_hal(argv[2]) : usage_error();
	}
	if (cstr_eq(argv[1], "patch-hal")) {
		return (argc == 4) ? cmd_patch_hal(argv[2], argv[3]) : usage_error();
	}
	if (cstr_eq(argv[1], "check-amladecs")) {
		return (argc == 3) ? cmd_check_amladecs(argv[2]) : usage_error();
	}
	if (cstr_eq(argv[1], "patch-amladecs")) {
		return (argc == 4) ? cmd_patch_amladecs(argv[2], argv[3]) : usage_error();
	}
	if (cstr_eq(argv[1], "find-t9015-offset")) {
		return (argc == 3 || argc == 4)
			? cmd_find_t9015_offset(argv[2], (argc == 4) ? argv[3] : NULL)
			: usage_error();
	}
	return usage_error();
}

#if defined(PATCHER_NOSTDLIB)

__attribute__((naked, noreturn)) void _start(void) {
	__asm__ volatile(
		"ldr r0, [sp]\n"
		"add r1, sp, #4\n"
		"bic sp, sp, #7\n"
		"bl patcher_main\n"
		"mov r7, #" XSTR(SYS_exit_group) "\n"
		"svc #0\n"
		"udf #0\n"
	);
}

#else

int main(int argc, char **argv) {
	return patcher_main(argc, argv);
}

#endif
