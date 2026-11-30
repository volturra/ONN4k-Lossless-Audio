#!/bin/sh
# Build the self-contained static ARMv7 elf_patcher binary (zero NDK/libc deps).
# Usage:
#   src/patcher/build.sh [out_path]     -> builds static ARMv7 binary (default: module/bin/elf_patcher)
#   src/patcher/build.sh --host <out>   -> builds host ASan+UBSan binary for testing
set -eu

DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH='' cd -- "$DIR/../.." && pwd)
SRC="$DIR/elf_patcher.c"
WARN_FLAGS="-Wall -Wextra -Werror -Wconversion -Wshadow"

TMP=""
cleanup() { if [ -n "$TMP" ]; then rm -f "$TMP"; fi; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

usage() {
	echo "usage: $0 [out_path] | --host <out>" >&2
	exit 2
}

HOST_MODE=0
case "${1:-}" in
--host)
	[ $# -eq 2 ] || usage
	HOST_MODE=1
	OUT="$2"
	;;
-*)
	usage
	;;
*)
	[ $# -le 1 ] || usage
	OUT="${1:-$ROOT/module/bin/elf_patcher}"
	;;
esac

OUT_DIR=$(dirname -- "$OUT")
mkdir -p "$OUT_DIR"
TMP=$(mktemp "$OUT_DIR/.elf_patcher.tmp.XXXXXX")

if [ "$HOST_MODE" = 1 ]; then
	# shellcheck disable=SC2086
	"${HOST_CC:-gcc}" -O2 -g \
		-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer \
		$WARN_FLAGS \
		"$SRC" -o "$TMP"
	chmod 0755 "$TMP"
	mv -f "$TMP" "$OUT"
	TMP=""
	exit 0
fi

ARM_CC="${ARM_CC:-clang}"
LLVM_STRIP="${LLVM_STRIP:-llvm-strip}"

# shellcheck disable=SC2086
"$ARM_CC" --target=armv7a-linux-androideabi21 -marm -mfloat-abi=soft -mfpu=none -O2 \
	-ffreestanding -DPATCHER_NOSTDLIB \
	-nostdlib -static -fuse-ld=lld \
	-fno-builtin -fno-stack-protector -ftrivial-auto-var-init=zero \
	-fno-asynchronous-unwind-tables -fno-unwind-tables \
	-ffunction-sections -fdata-sections \
	$WARN_FLAGS \
	-Wl,--gc-sections,--build-id=none,-z,noexecstack,-z,max-page-size=4096 \
	"$SRC" -o "$TMP"

"$LLVM_STRIP" --strip-all "$TMP"
chmod 0755 "$TMP"

python3 "$ROOT/build-zip.py" --verify-patcher "$TMP"

mv -f "$TMP" "$OUT"
TMP=""
ls -l "$OUT"
