#!/usr/bin/env python3
"""Zips up module/ into something you can flash in Magisk."""
import os
import struct
import sys
import zipfile

ELF_MAGIC_LE32 = b'\x7fELF\x01\x01\x01'  # ELF32, little-endian, EV_CURRENT
ELF32_EHDR_SIZE = 52
ELF32_PHDR_SIZE = 32
E_TYPE_OFF = 16
E_VERSION_OFF = 20
E_PHOFF_OFF = 28
E_PHENTSIZE_OFF = 42
ET_EXEC = 2
EM_ARM = 40
EV_CURRENT = 1
PT_LOAD = 1
PT_DYNAMIC = 2
PT_INTERP = 3


def validate_arm_patcher(patcher_path: str) -> None:
    """Verify path is a non-symlink static little-endian ARM ELF32 ET_EXEC binary."""
    if os.path.islink(patcher_path):
        sys.exit(f"ERROR: {patcher_path} must not be a symlink")
    if not os.path.isfile(patcher_path):
        sys.exit(f"ERROR: missing {patcher_path} (run src/patcher/build.sh first)")
    with open(patcher_path, 'rb') as pf:
        pblob = pf.read()
    if len(pblob) < ELF32_EHDR_SIZE or pblob[:len(ELF_MAGIC_LE32)] != ELF_MAGIC_LE32:
        sys.exit(f"ERROR: {patcher_path} is not a little-endian ELF32 binary")
    e_type, e_machine = struct.unpack_from('<HH', pblob, E_TYPE_OFF)
    (e_version,) = struct.unpack_from('<I', pblob, E_VERSION_OFF)
    (e_phoff,) = struct.unpack_from('<I', pblob, E_PHOFF_OFF)
    e_phentsize, e_phnum = struct.unpack_from('<HH', pblob, E_PHENTSIZE_OFF)
    if (
        e_type != ET_EXEC
        or e_machine != EM_ARM
        or e_version != EV_CURRENT
        or e_phentsize != ELF32_PHDR_SIZE
        or e_phnum == 0
        or e_phoff + e_phnum * ELF32_PHDR_SIZE > len(pblob)
    ):
        sys.exit(f"ERROR: {patcher_path} is not a valid ARM ELF32 ET_EXEC binary")
    has_load = False
    for idx in range(e_phnum):
        (p_type,) = struct.unpack_from('<I', pblob, e_phoff + idx * ELF32_PHDR_SIZE)
        if p_type in (PT_DYNAMIC, PT_INTERP):
            sys.exit(f"ERROR: {patcher_path} is dynamically linked (PT_INTERP/PT_DYNAMIC present)")
        if p_type == PT_LOAD:
            has_load = True
    if not has_load:
        sys.exit(f"ERROR: {patcher_path} has no PT_LOAD segments")


def main() -> None:
    if len(sys.argv) == 3 and sys.argv[1] == '--verify-patcher':
        validate_arm_patcher(sys.argv[2])
        return
    if len(sys.argv) != 1:
        sys.exit(f"usage: {sys.argv[0]} [--verify-patcher <path>]")

    root = os.path.dirname(os.path.abspath(__file__))
    src = os.path.join(root, 'module')

    validate_arm_patcher(os.path.join(src, 'bin', 'elf_patcher'))

    for legacy in ('audio.primary.amlogic.patched.so', 'audio.primary.amlogic.patched.us.so'):
        legacy_path = os.path.join(src, 'hal', legacy)
        if os.path.lexists(legacy_path):
            sys.exit(f"ERROR: legacy pre-patched HAL blob still present: {legacy_path}")

    with open(os.path.join(src, 'module.prop'), 'r', encoding='utf-8') as prop_f:
        prop = dict(line.strip().split('=', 1) for line in prop_f if '=' in line)
    out = os.path.join(root, f"onn-lossless-passthrough-{prop['version']}.zip")

    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as zf:
        for dirpath, _, filenames in sorted(os.walk(src)):
            for name in sorted(filenames):
                path = os.path.join(dirpath, name)
                rel = os.path.relpath(path, src).replace(os.sep, '/')
                info = zipfile.ZipInfo(rel, (2026, 11, 16, 0, 0, 0))
                is_exec = rel == 'bin/elf_patcher' or name.endswith(('.sh', 'update-binary'))
                info.external_attr = (0o755 if is_exec else 0o644) << 16
                info.compress_type = zipfile.ZIP_DEFLATED
                with open(path, 'rb') as bf:
                    zf.writestr(info, bf.read())
    print(out)


if __name__ == '__main__':
    main()
