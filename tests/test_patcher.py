#!/usr/bin/env python3
"""Comprehensive test suite for src/patcher/elf_patcher.c and module/bin/elf_patcher."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import traceback

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gen_fixtures as gf  # noqa: E402

# Immutable pre-deletion commit carrying real CA & US patched HAL binaries
REAL_HAL_COMMIT = "9d0575f"
REAL_HAL_CASES = (
    # (tag, git_path, p1a_off, p1b_off, p1b_va, p2_off, want_sha256)
    ("ca", "module/hal/audio.primary.amlogic.patched.so", 0x37413, 0x7AB9A, 0x8AB9A, 0x86F22,
     "2aaf74134edcf544c396540c1ae6a2b554a97a1c3c09f633ea5b02745ce82638"),
    ("us", "module/hal/audio.primary.amlogic.patched.us.so", 0x37413, 0x7AB92, 0x8AB92, 0x86F1A,
     "5a9b8238a36f332eaa11a43130a210b7b26f68b388c5fc590f29c90bf8032b79"),
)


def run_cmd(cmd, timeout=10):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, timeout=timeout)


def check_rc(res, want_rc, ctx=""):
    if res.returncode != want_rc:
        raise AssertionError(
            f"{ctx}: expected rc={want_rc}, got rc={res.returncode}, "
            f"stdout={res.stdout!r}, stderr={res.stderr!r}"
        )


def check_eq(got, want, ctx=""):
    if got != want:
        raise AssertionError(f"{ctx}: expected {want!r}, got {got!r}")


def check_true(cond, msg):
    if not cond:
        raise AssertionError(msg)


def test_committed_binary_matches_fresh_build(fresh_arm_bin, committed_arm_bin):
    check_true(Path(committed_arm_bin).is_file(), f"missing committed {committed_arm_bin}")
    fresh_bytes = Path(fresh_arm_bin).read_bytes()
    comm_bytes = Path(committed_arm_bin).read_bytes()
    check_true(
        fresh_bytes == comm_bytes,
        f"committed {committed_arm_bin} ({len(comm_bytes)} B) differs from fresh build "
        f"({len(fresh_bytes)} B); run src/patcher/build.sh",
    )


def test_real_ca_us_hal_roundtrip(prefix, cdir, repo_root):
    # Shallow clones / exported tarballs may lack pinned pre-deletion commit 9d0575f.
    probe = subprocess.run(
        ["git", "-C", repo_root, "cat-file", "-e", f"{REAL_HAL_COMMIT}:{REAL_HAL_CASES[0][1]}"],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    if probe.returncode != 0:
        if os.environ.get("REQUIRE_REAL_HAL") == "1":
            raise AssertionError(
                f"REQUIRE_REAL_HAL=1 but {REAL_HAL_COMMIT} is absent from git history: "
                f"{probe.stderr.decode(errors='replace').strip()}"
            )
        print(f"  WARN  skipping real CA/US HAL roundtrip ({REAL_HAL_COMMIT} absent in shallow clone)",
              file=sys.stderr)
        return

    verified = 0
    for tag, rel_path, p1a_off, p1b_off, p1b_va, p2_off, want_sha in REAL_HAL_CASES:
        git_obj = f"{REAL_HAL_COMMIT}:{rel_path}"
        p = subprocess.run(["git", "-C", repo_root, "show", git_obj],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        check_true(p.returncode == 0, f"failed to load pinned {git_obj}: {p.stderr.decode(errors='replace')}")
        patched = p.stdout
        check_eq(hashlib.sha256(patched).hexdigest(), want_sha, f"pinned {tag} sha256")
        patched_path = cdir / f"patched_{tag}.so"
        patched_path.write_bytes(patched)

        r = run_cmd(prefix + ["check-hal", str(patched_path)])
        check_rc(r, 0, f"check-hal patched {tag}")
        check_eq(r.stdout.strip(), "patched", f"check-hal patched {tag} stdout")

        stock = gf.reconstruct_stock_hal(patched, p1a_off, p1b_off, p1b_va, p2_off)
        stock_path = cdir / f"stock_{tag}.so"
        out_path = cdir / f"out_{tag}.so"
        stock_path.write_bytes(stock)

        r = run_cmd(prefix + ["check-hal", str(stock_path)])
        check_rc(r, 0, f"check-hal stock {tag}")
        check_eq(r.stdout.strip(), "stock", f"check-hal stock {tag} stdout")

        r = run_cmd(prefix + ["patch-hal", str(stock_path), str(out_path)])
        check_rc(r, 0, f"patch-hal {tag}")
        check_eq(hashlib.sha256(out_path.read_bytes()).hexdigest(), want_sha, f"roundtrip {tag} sha256")
        check_eq(os.stat(out_path).st_mode & 0o777, 0o644, f"{tag} output mode")

        # Patching already-patched returns exit 3 without writing output
        re_out = cdir / f"re_{tag}.so"
        r = run_cmd(prefix + ["patch-hal", str(patched_path), str(re_out)])
        check_rc(r, 3, f"re-patch {tag}")
        check_true(not re_out.exists(), f"re-patch {tag} unexpectedly created {re_out}")

        # Mixed state (Patch 2 patched, Patch 1 stock) fails closed
        mixed = bytearray(stock)
        mixed[p2_off:p2_off + 2] = gf.THUMB_NOP
        mixed_path = cdir / f"mixed_{tag}.so"
        mixed_path.write_bytes(mixed)
        check_rc(run_cmd(prefix + ["check-hal", str(mixed_path)]), 1, f"mixed {tag}")
        verified += 1
    check_eq(verified, 2, "real HAL round-trip count")


def test_synthetic_hal_shifted_and_boundaries(prefix, cdir, _repo_root):
    # 1. Shifted dts_cap_off=0x88, shifted adev_dts_off=0x6d0, shifted __LINE__=0x2345,
    #    p_filesz < p_memsz, custom text_vaddr=0x41000
    in_so = cdir / "hal_shifted.so"
    out_so = cdir / "hal_shifted_out.so"
    gf.make_hal(in_so, dts_cap_off=0x88, adev_dts_off=0x6D0, line_num=0x2345,
                text_vaddr=0x41000, text_memsz_pad=0x1000)
    r = run_cmd(prefix + ["check-hal", str(in_so)])
    check_rc(r, 0, "check-hal shifted stock")
    check_eq(r.stdout.strip(), "stock", "check-hal shifted stock stdout")
    r = run_cmd(prefix + ["patch-hal", str(in_so), str(out_so)])
    check_rc(r, 0, "patch-hal shifted")
    r = run_cmd(prefix + ["check-hal", str(out_so)])
    check_rc(r, 0, "check-hal shifted patched")
    check_eq(r.stdout.strip(), "patched", "check-hal shifted patched stdout")
    out_bytes = out_so.read_bytes()
    check_true(bytes.fromhex("95f88800") in out_bytes, "shifted dts_cap_off ldrb.w not found in output")
    check_true(gf.PATCH1A_PATCHED in out_bytes, "PATCH1A_PATCHED string not found in output")

    # 2. Thumb-2 Encoding T2 MOV.W r1, #0x12a0 (emitted by clang for line shifts like 4768)
    t2_in = cdir / "hal_movw_t2.so"
    t2_out = cdir / "hal_movw_t2_out.so"
    gf.make_hal(t2_in, line_movw_t2=True)
    check_rc(run_cmd(prefix + ["patch-hal", str(t2_in), str(t2_out)]), 0, "patch-hal movw_t2")
    r = run_cmd(prefix + ["check-hal", str(t2_out)])
    check_rc(r, 0, "check-hal movw_t2")
    check_eq(r.stdout.strip(), "patched", "check-hal movw_t2 stdout")

    # 3. Boundary: b_va % 4 == 0 (pre_off=0x202 -> b_off=0x218), dts_cap_off=0x0 and 0xFFF
    for cap in (0x0, 0xFFF):
        b_in = cdir / f"hal_b4_{cap:x}.so"
        b_out = cdir / f"hal_b4_{cap:x}_out.so"
        gf.make_hal(b_in, pre_off=0x202, dts_cap_off=cap)
        check_rc(run_cmd(prefix + ["patch-hal", str(b_in), str(b_out)]), 0, f"patch-hal cap={cap:#x}")
        r = run_cmd(prefix + ["check-hal", str(b_out)])
        check_rc(r, 0, f"check-hal cap={cap:#x}")
        check_eq(r.stdout.strip(), "patched", f"check-hal cap={cap:#x} stdout")


def test_synthetic_hal_rejections(prefix, cdir, _repo_root):
    cases = [
        ("dup_p1a", {"dup_p1a": True}, 1),
        ("dup_p1b", {"dup_p1b": True}, 1),
        ("dup_p2", {"dup_p2": True}, 1),
        ("bad_p2_str", {"bad_p2_str": True}, 1),
        ("broken_p1", {"broken_p1": True}, 1),
        ("pool_overlap", {"pre_off": 0x202, "pool_overlap": True}, 1),
        ("no_truehd_prop", {"truehd_prop": False}, 4),
    ]
    for label, kwargs, want_rc in cases:
        p = cdir / f"bad_{label}.so"
        gf.make_hal(p, **kwargs)
        r = run_cmd(prefix + ["check-hal", str(p)])
        check_rc(r, want_rc, f"check-hal {label}")
        if want_rc == 4:
            check_true("TrueHD passthrough switch" in r.stderr, f"missing TrueHD stderr: {r.stderr!r}")
        out = cdir / f"out_{label}.so"
        r = run_cmd(prefix + ["patch-hal", str(p), str(out)])
        check_rc(r, want_rc, f"patch-hal {label}")
        check_true(not out.exists(), f"patch-hal {label} unexpectedly created {out}")


def test_amladecs_check_patch_shifted_and_rejections(prefix, cdir, _repo_root):
    in_so = cdir / "adecs_shifted.so"
    out_so = cdir / "adecs_out.so"
    gf.make_amladecs(in_so, patch_off=0x380)

    r = run_cmd(prefix + ["check-amladecs", str(in_so)])
    check_rc(r, 0, "check-amladecs stock")
    check_eq(r.stdout.strip(), "stock", "check-amladecs stock stdout")

    r = run_cmd(prefix + ["patch-amladecs", str(in_so), str(out_so)])
    check_rc(r, 0, "patch-amladecs")
    check_eq(os.stat(out_so).st_mode & 0o777, 0o644, "amladecs output mode")

    r = run_cmd(prefix + ["check-amladecs", str(out_so)])
    check_rc(r, 0, "check-amladecs patched")
    check_eq(r.stdout.strip(), "patched", "check-amladecs patched stdout")

    orig = in_so.read_bytes()
    patched = out_so.read_bytes()
    check_eq(len(patched), len(orig), "amladecs file size unchanged")
    diffs = [i for i in range(len(orig)) if orig[i] != patched[i]]
    check_eq(len(diffs), 7, "amladecs changed byte count")

    re_out = cdir / "re.so"
    r = run_cmd(prefix + ["patch-amladecs", str(out_so), str(re_out)])
    check_rc(r, 3, "re-patch amladecs")
    check_true(not re_out.exists(), f"re-patch amladecs created {re_out}")

    for label, kwargs in [("dup", {"dup": True}), ("empty", {"empty": True})]:
        p = cdir / f"adecs_{label}.so"
        gf.make_amladecs(p, **kwargs)
        check_rc(run_cmd(prefix + ["check-amladecs", str(p)]), 1, f"check-amladecs {label}")
        check_rc(run_cmd(prefix + ["patch-amladecs", str(p), str(cdir / f"out_{label}.so")]), 1,
                 f"patch-amladecs {label}")


def test_t9015_offset_and_64bit_kernel_va_guards(prefix, cdir, _repo_root):
    ko_stock = cdir / "t9015_stock.ko"
    ko_shift_up = cdir / "t9015_up.ko"
    ko_shift_dn = cdir / "t9015_dn.ko"
    ko_zero = cdir / "t9015_zero.ko"
    ko_exact_end = cdir / "t9015_end.ko"
    gf.make_t9015_ko(ko_stock, play_off=0x140)
    gf.make_t9015_ko(ko_shift_up, play_off=0x188)
    gf.make_t9015_ko(ko_shift_dn, play_off=0x80)
    gf.make_t9015_ko(ko_zero, play_off=0x0, data_size=0x4C)
    gf.make_t9015_ko(ko_exact_end, play_off=0x100, data_size=0x14C)

    for ko, want_off, base, want_adj in [
        (ko_stock, "0x140", "0xffffffc001000000", "0xffffffc001000000"),
        (ko_shift_up, "0x188", "0xffffffc001000000", "0xffffffc001000048"),
        (ko_shift_dn, "0x80", "0xffffffc001000000", "0xffffffc000ffff40"),
        (ko_zero, "0x0", "0xffff800000000140", "0xffff800000000000"),
        (ko_exact_end, "0x100", "0xffffffc001000000", "0xffffffc000ffffc0"),
    ]:
        r = run_cmd(prefix + ["find-t9015-offset", str(ko)])
        check_rc(r, 0, f"find-t9015-offset {ko.name}")
        check_eq(r.stdout.strip(), want_off, f"find-t9015-offset {ko.name} stdout")
        r = run_cmd(prefix + ["find-t9015-offset", str(ko), base])
        check_rc(r, 0, f"find-t9015-offset {ko.name} {base}")
        check_eq(r.stdout.strip(), want_adj, f"find-t9015-offset {ko.name} {base} stdout")

    for bad_addr in [
        "0x0",
        "0x0000000000001000",
        "0x000000009f3a1208",
        "0x0001000000000000",
        "0xffff000000000000",
        "0xffffffffffffffe0",
        "0xfffffffffffffee0",
        "0xffffffc001000003",
        "1234",
        "0x",
        "0x123g",
        "0x12345678901234567",
    ]:
        check_rc(run_cmd(prefix + ["find-t9015-offset", str(ko_shift_up), bad_addr]), 1,
                 f"bad_addr={bad_addr}")

    check_rc(run_cmd(prefix + ["find-t9015-offset", str(ko_shift_dn), "0xffff800000000040"]), 1,
             "underflow below ARM64_KERNEL_VA_MIN")

    for label, kwargs in [("dup", {"dup": True}), ("missing", {"missing_data": True}), ("empty", {"empty_data": True})]:
        p = cdir / f"ko_{label}.ko"
        gf.make_t9015_ko(p, **kwargs)
        check_rc(run_cmd(prefix + ["find-t9015-offset", str(p)]), 1, f"ko_{label}")


def test_filesystem_security_and_malformed_elfs(prefix, cdir, _repo_root):
    in_so = cdir / "valid_adecs.so"
    gf.make_amladecs(in_so)
    orig_data = in_so.read_bytes()

    # 1. Output symlink rejected (O_NOFOLLOW|O_EXCL -> EXIT_WRITE_ERR=5) and target untouched
    victim = cdir / "victim.txt"
    victim.write_bytes(b"UNTOUCHED")
    sym = cdir / "out_link.so"
    os.symlink(victim, sym)
    check_rc(run_cmd(prefix + ["patch-amladecs", str(in_so), str(sym)]), 5, "output symlink")
    check_eq(victim.read_bytes(), b"UNTOUCHED", "symlink target untouched")

    # 2. Pre-existing regular output file rejected (O_CREAT|O_EXCL -> EXIT_WRITE_ERR=5) and untouched
    existing = cdir / "existing.so"
    existing.write_bytes(b"KEEP_ME")
    check_rc(run_cmd(prefix + ["patch-amladecs", str(in_so), str(existing)]), 5, "existing output")
    check_eq(existing.read_bytes(), b"KEEP_ME", "existing output untouched")

    # 3. Same-file in-place overwrite (direct path AND hardlink) rejected WITHOUT truncating input
    check_rc(run_cmd(prefix + ["patch-amladecs", str(in_so), str(in_so)]), 5, "in-place overwrite")
    check_eq(in_so.read_bytes(), orig_data, "in-place input untouched")
    hlink = cdir / "hardlink.so"
    os.link(in_so, hlink)
    check_rc(run_cmd(prefix + ["patch-amladecs", str(in_so), str(hlink)]), 5, "hardlink overwrite")
    check_eq(in_so.read_bytes(), orig_data, "hardlink input untouched")

    # 4. FIFO input (rc=1) & FIFO output (rc=5) fail immediately without hanging (O_NONBLOCK + O_EXCL)
    fifo = cdir / "pipe.fifo"
    os.mkfifo(fifo)
    check_rc(run_cmd(prefix + ["check-hal", str(fifo)], timeout=3), 1, "FIFO input")
    check_rc(run_cmd(prefix + ["patch-amladecs", str(in_so), str(fifo)], timeout=3), 5, "FIFO output")

    # 5. Non-regular input (/dev/null, directory) rejected
    check_rc(run_cmd(prefix + ["check-hal", "/dev/null"]), 1, "/dev/null input")
    check_rc(run_cmd(prefix + ["check-hal", str(cdir)]), 1, "directory input")

    # 6. Crafted ELF32 placing amladecs signature overlapping ELF header/PHDR table (stock & patched)
    def make_hdr_overlap(sig):
        blob = bytearray(gf.pack_elf32_hdr(1) + gf.pack_elf32_phdr(0, 0x0, 0x200, 0x200, 5) + b"\x00" * 0x1AC)
        for rel, b in sig:
            blob[8 + rel:8 + rel + len(b)] = b
        return bytes(blob)

    # 7. Crafted ELF64 with non-NUL-terminated .shstrtab
    bad_shstr = bytearray(gf.pack_elf64_hdr(0x80, 2, 1) + b"\x00" * (0x80 - 64 + 128))
    bad_shstr[0x40:0x46] = b".dataX"
    bad_shstr[0x80 + 64:0x80 + 128] = gf.pack_elf64_shdr(0, 3, 0, 0x40, 6, 1)

    bad_blobs = [
        b"",
        b"\x7fELF",
        b"\x7fELF" + b"\x00" * 100,
        gf.pack_elf32_hdr(2) + gf.pack_elf32_phdr(0, 0x1000, 0x200, 0x200, 5) +
        gf.pack_elf32_phdr(0x100, 0x1100, 0x200, 0x200, 5) + b"\x00" * 0x400,
        gf.pack_elf32_hdr(1) + gf.pack_elf32_phdr(0, 0x1000, 0x200, 0x100, 5) + b"\x00" * 0x400,
        gf.pack_elf32_hdr(1) + gf.pack_elf32_phdr(0, 0x1001, 0x200, 0x200, 5) + b"\x00" * 0x400,
        gf.pack_elf32_hdr(1) + gf.pack_elf32_phdr(0, 0xFFFFFF00, 0x200, 0x200, 5) + b"\x00" * 0x400,
        make_hdr_overlap(gf.AMLADECS_STOCK_SIG),
        make_hdr_overlap(gf.AMLADECS_PATCHED_SIG),
        gf.pack_elf64_hdr(0xFFFFFFFFFFFFFFF0, 2, 1),
        gf.pack_elf64_hdr(64, 0, 0),
        gf.pack_elf64_hdr(64, 2, 0xFFFF) + b"\x00" * 128,
        gf.pack_elf64_hdr(64, 1, 5) + b"\x00" * 64,
        bytes(bad_shstr),
    ]
    for idx, blob in enumerate(bad_blobs):
        bf = cdir / f"fuzz_{idx}.bin"
        bf.write_bytes(blob)
        for subcmd in [
            ["check-hal", str(bf)],
            ["patch-hal", str(bf), str(cdir / f"fuzz_{idx}_hal.out")],
            ["check-amladecs", str(bf)],
            ["patch-amladecs", str(bf), str(cdir / f"fuzz_{idx}_ad.out")],
            ["find-t9015-offset", str(bf)],
        ]:
            check_rc(run_cmd(prefix + subcmd), 1, f"fuzz_{idx} {subcmd[0]}")

    # 8. CLI usage errors return 2
    for bad_cli in [[], ["unknown"], ["check-hal"], ["patch-hal", str(in_so)], ["check-amladecs"]]:
        check_rc(run_cmd(prefix + bad_cli), 2, f"bad_cli={bad_cli!r}")


def main():
    if len(sys.argv) != 6:
        sys.exit(f"usage: {sys.argv[0]} <host_bin> <fresh_arm_bin> <committed_arm_bin> <repo_root> <tmpdir>")
    host_bin, fresh_arm_bin, committed_arm_bin, repo_root, td = sys.argv[1:6]
    passed = 0
    failed = 0

    try:
        test_committed_binary_matches_fresh_build(fresh_arm_bin, committed_arm_bin)
        print("  PASS  committed_binary_matches_fresh_build")
        passed += 1
    except Exception as exc:
        print(f"  FAIL  committed_binary_matches_fresh_build: {exc}", file=sys.stderr)
        traceback.print_exc(file=sys.stderr)
        failed += 1

    runners = [("host-asan-ubsan", [host_bin])]
    if shutil.which("qemu-arm"):
        runners.append(("qemu-arm-committed", ["qemu-arm", committed_arm_bin]))
    elif os.environ.get("REQUIRE_QEMU") == "1":
        sys.exit("ERROR: REQUIRE_QEMU=1 but qemu-arm is not installed")
    else:
        print("WARN: qemu-arm not found; skipping ARMv7 execution tests (set REQUIRE_QEMU=1 to fail)",
              file=sys.stderr)

    tests = [
        ("real_ca_us_hal_roundtrip", test_real_ca_us_hal_roundtrip),
        ("synthetic_hal_shifted_and_boundaries", test_synthetic_hal_shifted_and_boundaries),
        ("synthetic_hal_rejections", test_synthetic_hal_rejections),
        ("amladecs_check_patch_shifted_and_rejections", test_amladecs_check_patch_shifted_and_rejections),
        ("t9015_offset_and_64bit_kernel_va_guards", test_t9015_offset_and_64bit_kernel_va_guards),
        ("filesystem_security_and_malformed_elfs", test_filesystem_security_and_malformed_elfs),
    ]
    for name, fn in tests:
        for rname, prefix in runners:
            case_dir = Path(td) / f"{name}_{rname}"
            case_dir.mkdir(parents=True, exist_ok=True)
            try:
                fn(prefix, case_dir, repo_root)
                print(f"  PASS  {name} [{rname}]")
                passed += 1
            except Exception as exc:
                print(f"  FAIL  {name} [{rname}]: {exc}", file=sys.stderr)
                traceback.print_exc(file=sys.stderr)
                failed += 1

    print(f"Results: {passed}/{passed + failed} patcher tests passed.")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
