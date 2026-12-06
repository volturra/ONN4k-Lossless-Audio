#!/usr/bin/env python3
"""Synthetic ELF32 (HAL, libamladecs.so) and ELF64 (t9015.ko) fixture generator for tests."""
import argparse
from pathlib import Path
import re
import struct

AMLADECS_STOCK_SIG = (
    (0x00, bytes.fromhex("4ff03060")),
    (0x26, bytes.fromhex("0221")),
    (0x2E, bytes.fromhex("18bf4bf68033")),
)
AMLADECS_PATCHED_SIG = (
    (0x00, bytes.fromhex("4ff04060")),
    (0x26, bytes.fromhex("0821")),
    (0x2E, bytes.fromhex("00bf00bf00bf")),
)

PATCH1A_STOCK = b"[%s:%d] atmos = %d, keys: [%s]\x00"
PATCH1A_PATCHED = b"dtshd;\x00" + b"\x00" * 24
THUMB_NOP = bytes.fromhex("00bf")
THUMB_ADD_R2_PC = bytes.fromhex("7a44")
THUMB_CBZ_R0_P14 = bytes.fromhex("50b1")
THUMB2_LDRB_R0_R5_C4 = bytes.fromhex("95f8c400")  # ldrb.w r0, [r5, #0xc4]


def _load_t9015_layout():
    hdr = Path(__file__).resolve().parent.parent / "src" / "common" / "t9015_layout.h"
    vals = {}
    for line in hdr.read_text(encoding="utf-8").splitlines():
        m = re.match(r"^\s*#define\s+(T9015_[A-Z0-9_]+)\s+(0x[0-9a-fA-F]+|\d+)[uUlL]*\b", line)
        if m:
            vals[m.group(1)] = int(m.group(2), 0)
    return vals


T9015 = _load_t9015_layout()


def auto_int(val):
    return int(val, 0)


def encode_thumb_b(from_va, to_va):
    off = to_va - (from_va + 4)
    if not (-2048 <= off <= 2046 and off % 2 == 0):
        raise ValueError(f"Thumb B offset out of range: {off}")
    return struct.pack("<H", 0xE000 | ((off >> 1) & 0x7FF))


def encode_thumb_ldr_pc(rt, from_va, pool_va):
    aligned_pc = (from_va + 4) & ~3
    off = pool_va - aligned_pc
    if not (0 <= off < 1024 and off % 4 == 0):
        raise ValueError(f"Thumb LDR [pc] offset out of range: {off}")
    return struct.pack("<H", 0x4800 | ((rt & 7) << 8) | (off >> 2))


def decode_thumb_ldr_pc(hw, from_va):
    return ((from_va + 4) & ~3) + (hw & 0xFF) * 4


def encode_thumb2_bl_or_blx(from_va, to_va, is_blx):
    base = ((from_va + 4) & ~3) if is_blx else (from_va + 4)
    off = to_va - base
    if is_blx:
        if not (off % 4 == 0 and -(1 << 24) <= off <= (1 << 24) - 4):
            raise ValueError(f"Thumb-2 BLX offset out of range: {off}")
    else:
        if not (off % 2 == 0 and -(1 << 24) <= off <= (1 << 24) - 2):
            raise ValueError(f"Thumb-2 BL offset out of range: {off}")
    s = 1 if off < 0 else 0
    u = off if off >= 0 else off + (1 << 25)
    imm10 = (u >> 12) & 0x3FF
    i1 = (u >> 23) & 1
    i2 = (u >> 22) & 1
    j1 = (~(i1 ^ s)) & 1
    j2 = (~(i2 ^ s)) & 1
    hw1 = 0xF000 | (s << 10) | imm10
    if is_blx:
        imm10l = (u >> 2) & 0x3FF
        hw2 = 0xC000 | (j1 << 13) | (j2 << 11) | (imm10l << 1)
    else:
        imm11 = (u >> 1) & 0x7FF
        hw2 = 0xD000 | (j1 << 13) | (j2 << 11) | imm11
    return struct.pack("<HH", hw1, hw2)


def encode_thumb2_movw(rd, imm16):
    """Thumb-2 Encoding T3: MOVW rd, #imm16."""
    i = (imm16 >> 11) & 1
    imm4 = (imm16 >> 12) & 0xF
    imm3 = (imm16 >> 8) & 7
    imm8 = imm16 & 0xFF
    hw1 = 0xF240 | (i << 10) | imm4
    hw2 = (imm3 << 12) | ((rd & 0xF) << 8) | imm8
    return struct.pack("<HH", hw1, hw2)


def pack_elf32_hdr(phnum, phoff=52, e_type=3, e_machine=40):
    return struct.pack(
        "<4sBBBBB7sHHIIIIIHHHHHH",
        b"\x7fELF", 1, 1, 1, 0, 0, b"\x00" * 7,
        e_type, e_machine, 1, 0, phoff, 0, 0, 52, 32, phnum, 0, 0, 0,
    )


def pack_elf32_phdr(off, vaddr, filesz, memsz, flags, p_type=1):
    return struct.pack("<IIIIIIII", p_type, off, vaddr, vaddr, filesz, memsz, flags, 0x1000)


def pack_elf64_hdr(shoff, shnum, shstrndx, e_type=1, e_machine=183):
    return struct.pack(
        "<4sBBBBB7sHHIQQQIHHHHHH",
        b"\x7fELF", 2, 1, 1, 0, 0, b"\x00" * 7,
        e_type, e_machine, 1, 0, 0, shoff, 0, 64, 0, 0, 64, shnum, shstrndx,
    )


def pack_elf64_shdr(name_off, sh_type, sh_flags, sh_off, sh_size, sh_align):
    return struct.pack("<IIQQQQIIQQ", name_off, sh_type, sh_flags, 0, sh_off, sh_size, 0, 0, sh_align, 0)


def build_elf32_two_seg(ro_data, text_data, ro_vaddr=0x0, text_vaddr=0x11000, text_memsz_pad=0):
    """Build a minimal valid ARM ELF32 ET_DYN with 2 PT_LOAD segments (R and R+X)."""
    ro_off = 0x100
    ro_size = len(ro_data)
    text_off = (ro_off + ro_size + 0xFFF) & ~0xFFF
    text_size = len(text_data)
    buf = bytearray(text_off + text_size)

    buf[0:52] = pack_elf32_hdr(2)
    buf[52:84] = pack_elf32_phdr(ro_off, ro_vaddr, ro_size, ro_size, 4)
    buf[84:116] = pack_elf32_phdr(text_off, text_vaddr, text_size, text_size + text_memsz_pad, 5)
    buf[ro_off:ro_off + ro_size] = ro_data
    buf[text_off:text_off + text_size] = text_data
    return buf


def build_stock_p1b_block(b_va, pool_va, b_ret_bytes, line_num=0x1297, line_movw_t2=False):
    blk = bytearray(THUMB_NOP * 17)
    blk[0:4] = THUMB2_LDRB_R0_R5_C4
    if line_movw_t2:
        # Thumb-2 Encoding T2: mov.w r1, #0x12a0 (f44f 5195) as emitted by clang
        blk[4:8] = struct.pack("<HH", 0xF44F, 0x5195)
    else:
        blk[4:8] = encode_thumb2_movw(1, line_num)
    blk[0x12:0x14] = encode_thumb_ldr_pc(2, b_va + 0x12, pool_va)
    blk[0x18:0x1A] = THUMB_ADD_R2_PC
    blk[0x20:0x22] = b_ret_bytes
    return bytes(blk)


def reconstruct_stock_hal(patched_bytes, p1a_off, p1b_off, p1b_va, p2_off):
    """Revert the 67 patched bytes in a real patched HAL binary back to a stock-equivalent image."""
    stock = bytearray(patched_bytes)
    stock[p1a_off:p1a_off + len(PATCH1A_STOCK)] = PATCH1A_STOCK
    (hw_ldr_p,) = struct.unpack_from("<H", patched_bytes, p1b_off + 0x16)
    pool_va = decode_thumb_ldr_pc(hw_ldr_p, p1b_va + 0x16)
    b_ret_bytes = patched_bytes[p1b_off + 0x20:p1b_off + 0x22]
    stock[p1b_off:p1b_off + 34] = build_stock_p1b_block(p1b_va, pool_va, b_ret_bytes)
    stock[p2_off:p2_off + 2] = THUMB_CBZ_R0_P14
    return bytes(stock)


def make_hal(out_path, dts_cap_off=0x74, adev_dts_off=0x6C0, line_num=0x1297,
             line_movw_t2=False, text_vaddr=0x21000, pre_off=0x200, text_memsz_pad=0,
             pool_overlap=False, dup_p1a=False, dup_p1b=False, dup_p2=False,
             bad_p2_str=False, broken_p1=False, truehd_prop=True):
    ro = bytearray(0x400)
    ro_vaddr = 0x1000

    s_atmos_off = 0x40
    ro[s_atmos_off:s_atmos_off + len(PATCH1A_STOCK)] = PATCH1A_STOCK
    if dup_p1a:
        ro[0x80:0x80 + len(PATCH1A_STOCK)] = PATCH1A_STOCK

    s_pipe_off = 0x100
    ro[s_pipe_off:s_pipe_off + 4] = b"|%s\x00"

    s_dtshd_off = 0x120
    s_dtshd = b"AUDIO_FORMAT_DTS_XX\x00" if bad_p2_str else b"AUDIO_FORMAT_DTS_HD\x00"
    ro[s_dtshd_off:s_dtshd_off + len(s_dtshd)] = s_dtshd

    if truehd_prop:
        prop = b"ro.vendor.platform.is.aml_truehd_passthrough\x00"
        ro[0x200:0x200 + len(prop)] = prop

    text = bytearray(0x2000)
    ret_off = 0x040
    struct.pack_into("<H", text, ret_off, 0x4620)  # mov r0, r4
    snprintf_off = 0x080
    struct.pack_into("<H", text, snprintf_off, 0x4770)  # bx lr
    strlen_off = 0x0C0
    struct.pack_into("<I", text, strlen_off, 0xE12FFF1E)  # ARM bx lr (4-byte aligned for BLX)

    def place_p1(p_off, pool_off):
        pre_va = text_vaddr + p_off
        b_off = p_off + 0x16
        b_va = text_vaddr + b_off
        if pool_overlap:
            # Place 4-byte literal pool inside stock Patch 1b (b_off + 0x1C; requires b_va % 4 == 0)
            pool_off = b_off + 0x1C
        pool_va = text_vaddr + pool_off

        # Preceding "ac3;" append block (22 B): mov r0,r4; mov.w r1,#0x100; blx strlen_chk;
        # add r0,r4; mov.w r1,#-1; mov r2,r6; bl snprintf
        pre = bytearray()
        pre += bytes.fromhex("20464ff48071")
        pre += encode_thumb2_bl_or_blx(pre_va + 0x06, text_vaddr + strlen_off, True)
        pre += bytes.fromhex("20444ff0ff313246")
        pre += encode_thumb2_bl_or_blx(pre_va + 0x12, text_vaddr + snprintf_off, False)
        text[p_off:p_off + 0x16] = pre

        if broken_p1:
            text[b_off:b_off + 34] = THUMB_NOP * 17
        else:
            b_ret_bytes = encode_thumb_b(b_va + 0x20, text_vaddr + ret_off)
            text[b_off:b_off + 34] = build_stock_p1b_block(
                b_va, pool_va, b_ret_bytes, line_num=line_num, line_movw_t2=line_movw_t2,
            )

        pool_val = ((ro_vaddr + s_atmos_off) - (b_va + 0x18 + 4)) & 0xFFFFFFFF
        struct.pack_into("<I", text, pool_off, pool_val)

    def place_p2(p2_off, pool_off):
        p2_va = text_vaddr + p2_off
        pool_r2_va = text_vaddr + pool_off
        pool_r3_va = text_vaddr + pool_off + 4

        struct.pack_into("<HH", text, p2_off - 4, 0xF8D9, adev_dts_off & 0xFFF)  # ldr.w r0, [r9, #imm12]
        text[p2_off:p2_off + 2] = THUMB_CBZ_R0_P14  # cbz r0, +0x14
        text[p2_off + 2:p2_off + 4] = encode_thumb_ldr_pc(2, p2_va + 2, pool_r2_va)
        text[p2_off + 4:p2_off + 6] = encode_thumb_ldr_pc(3, p2_va + 4, pool_r3_va)
        # add.w r0,r10,r11; mov.w r1,#-1; add r2,pc; add r3,pc
        text[p2_off + 6:p2_off + 18] = bytes.fromhex("0aeb0b004ff0ff317a447b44")
        text[p2_off + 18:p2_off + 22] = encode_thumb2_bl_or_blx(p2_va + 18, text_vaddr + snprintf_off, False)
        text[p2_off + 22:p2_off + 24] = bytes.fromhex("8344")  # add r11, r0
        struct.pack_into("<HH", text, p2_off + 24, 0xF886, 0x7000 | (dts_cap_off & 0xFFF))  # strb.w r7,[r6,#imm]

        val_r2 = ((ro_vaddr + s_pipe_off) - (p2_va + 0x0E + 4)) & 0xFFFFFFFF
        val_r3 = ((ro_vaddr + s_dtshd_off) - (p2_va + 0x10 + 4)) & 0xFFFFFFFF
        struct.pack_into("<II", text, pool_off, val_r2, val_r3)

    place_p1(pre_off, 0x340)
    if dup_p1b:
        place_p1(0x400, 0x540)

    place_p2(0x800, 0x900)
    if dup_p2:
        place_p2(0xA00, 0xB00)

    buf = build_elf32_two_seg(
        ro, text, ro_vaddr=ro_vaddr, text_vaddr=text_vaddr, text_memsz_pad=text_memsz_pad,
    )
    with open(out_path, "wb") as f:
        f.write(buf)


def make_amladecs(out_path, patch_off=0x200, patched=False, dup=False, empty=False):
    ro = bytearray(0x100)
    text = bytearray(0x1000)

    def write_sig(off, is_patched):
        for rel, blob in (AMLADECS_PATCHED_SIG if is_patched else AMLADECS_STOCK_SIG):
            text[off + rel:off + rel + len(blob)] = blob

    if not empty:
        write_sig(patch_off, patched)
        if dup:
            write_sig(patch_off + 0x100, patched)

    buf = build_elf32_two_seg(ro, text, ro_vaddr=0x0, text_vaddr=0x11000)
    with open(out_path, "wb") as f:
        f.write(buf)


def make_t9015_ko(out_path, play_off=None, data_size=None, dup=False,
                  missing_data=False, empty_data=False):
    if play_off is None:
        play_off = T9015["T9015_STOCK_PLAY_OFF"]
    shstrtab = b"\x00.shstrtab\x00.data\x00.text\x00"
    if data_size is None:
        data_size = max(0x400, play_off + 0x200)
    data_sec = bytearray(data_size)

    # snd_soc_pcm_stream fields loaded from src/common/t9015_layout.h
    def write_stream(off, ch_max):
        struct.pack_into("<Q", data_sec, off + T9015["T9015_OFF_FORMATS"], T9015["T9015_STOCK_FORMATS"])
        struct.pack_into("<I", data_sec, off + T9015["T9015_OFF_RATES"], T9015["T9015_OLD_RATES"])
        struct.pack_into("<I", data_sec, off + T9015["T9015_OFF_CH_MIN"], T9015["T9015_CH_MIN"])
        struct.pack_into("<I", data_sec, off + T9015["T9015_OFF_CH_MAX"], ch_max)

    def write_pair(off):
        write_stream(off, T9015["T9015_PLAY_CH_MAX"])
        write_stream(off + T9015["T9015_CAP_DELTA"], T9015["T9015_CAP_CH_MAX"])

    if not empty_data:
        write_pair(play_off)
        if dup:
            write_pair(play_off + 0x80)

    shstr_off = 0x40
    data_off = 0x80
    shoff = data_off + len(data_sec)
    shnum = 2 if missing_data else 3
    buf = bytearray(shoff + shnum * 64)

    buf[0:64] = pack_elf64_hdr(shoff, shnum, 1)
    buf[shstr_off:shstr_off + len(shstrtab)] = shstrtab
    buf[data_off:data_off + len(data_sec)] = data_sec

    buf[shoff + 64:shoff + 128] = pack_elf64_shdr(1, 3, 0, shstr_off, len(shstrtab), 1)
    if not missing_data:
        name_off = shstrtab.index(b".data\x00")
        buf[shoff + 128:shoff + 192] = pack_elf64_shdr(name_off, 1, 3, data_off, len(data_sec), 8)

    with open(out_path, "wb") as f:
        f.write(buf)


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)

    p_hal = sub.add_parser("hal")
    p_hal.add_argument("out")
    p_hal.add_argument("--dts-cap-off", type=auto_int, default=0x74)
    p_hal.add_argument("--adev-dts-off", type=auto_int, default=0x6C0)
    p_hal.add_argument("--line-num", type=auto_int, default=0x1297)
    p_hal.add_argument("--line-movw-t2", action="store_true")
    p_hal.add_argument("--text-vaddr", type=auto_int, default=0x21000)
    p_hal.add_argument("--pre-off", type=auto_int, default=0x200)
    p_hal.add_argument("--text-memsz-pad", type=auto_int, default=0)
    p_hal.add_argument("--pool-overlap", action="store_true")
    p_hal.add_argument("--dup-p1a", action="store_true")
    p_hal.add_argument("--dup-p1b", action="store_true")
    p_hal.add_argument("--dup-p2", action="store_true")
    p_hal.add_argument("--bad-p2-str", action="store_true")
    p_hal.add_argument("--broken-p1", action="store_true")
    p_hal.add_argument("--no-truehd-prop", action="store_true")

    p_ad = sub.add_parser("amladecs")
    p_ad.add_argument("out")
    p_ad.add_argument("--patch-off", type=auto_int, default=0x200)
    p_ad.add_argument("--patched", action="store_true")
    p_ad.add_argument("--dup", action="store_true")
    p_ad.add_argument("--empty", action="store_true")

    p_ko = sub.add_parser("ko")
    p_ko.add_argument("out")
    p_ko.add_argument("--play-off", type=auto_int, default=None)
    p_ko.add_argument("--data-size", type=auto_int, default=None)
    p_ko.add_argument("--dup", action="store_true")
    p_ko.add_argument("--missing-data", action="store_true")
    p_ko.add_argument("--empty-data", action="store_true")

    args = p.parse_args()
    if args.cmd == "hal":
        make_hal(
            args.out,
            dts_cap_off=args.dts_cap_off,
            adev_dts_off=args.adev_dts_off,
            line_num=args.line_num,
            line_movw_t2=args.line_movw_t2,
            text_vaddr=args.text_vaddr,
            pre_off=args.pre_off,
            text_memsz_pad=args.text_memsz_pad,
            pool_overlap=args.pool_overlap,
            dup_p1a=args.dup_p1a,
            dup_p1b=args.dup_p1b,
            dup_p2=args.dup_p2,
            bad_p2_str=args.bad_p2_str,
            broken_p1=args.broken_p1,
            truehd_prop=not args.no_truehd_prop,
        )
    elif args.cmd == "amladecs":
        make_amladecs(
            args.out,
            patch_off=args.patch_off,
            patched=args.patched,
            dup=args.dup,
            empty=args.empty,
        )
    elif args.cmd == "ko":
        make_t9015_ko(
            args.out,
            play_off=args.play_off,
            data_size=args.data_size,
            dup=args.dup,
            missing_data=args.missing_data,
            empty_data=args.empty_data,
        )


if __name__ == "__main__":
    main()
