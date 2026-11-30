#!/bin/sh
# Comprehensive test suite for src/patcher/elf_patcher.c and module/bin/elf_patcher.
# Verifies deterministic fresh-vs-committed ARMv7 parity, then runs all tests on host (ASan+UBSan) and qemu-arm.
set -eu

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
TMPDIR_SUITE=$(mktemp -d)
cleanup() { rm -rf "$TMPDIR_SUITE"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

HOST_BIN="$TMPDIR_SUITE/elf_patcher_host"
FRESH_ARM_BIN="$TMPDIR_SUITE/elf_patcher_arm"
COMMITTED_ARM_BIN="$REPO_ROOT/module/bin/elf_patcher"

printf 'Building host (ASan+UBSan) and temp ARMv7 (-nostdlib) elf_patcher...\n'
"$REPO_ROOT/src/patcher/build.sh" --host "$HOST_BIN"
"$REPO_ROOT/src/patcher/build.sh" "$FRESH_ARM_BIN"

python3 "$REPO_ROOT/tests/test_patcher.py" \
	"$HOST_BIN" "$FRESH_ARM_BIN" "$COMMITTED_ARM_BIN" "$REPO_ROOT" "$TMPDIR_SUITE"
