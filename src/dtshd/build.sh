#!/bin/sh
# Builds the replacement DTS decoder (src/dtshd/libHwAudio_dtshd.so).
# Requires: clang (with ARMv7 target), ld.lld, llvm-strip, llvm-nm.
# The stub liblog.so only satisfies the linker (the real one is on the device).
set -eu

INSTALL=0
if [ "$#" -eq 0 ]; then
    :
elif [ "$#" -eq 1 ] && [ "$1" = "--install" ]; then
    INSTALL=1
else
    echo "Usage: $0 [--install]" >&2
    exit 1
fi

find_tool() {
    for candidate in "$@"; do
        found=$(command -v "$candidate" 2>/dev/null || true)
        if [ -n "$found" ]; then
            printf '%s\n' "$found"
            return 0
        fi
    done
    return 1
}

resolve_tool() {
    name="$1"
    val="$2"
    shift 2
    if [ -n "$val" ]; then
        found=$(command -v "$val" 2>/dev/null || true)
        [ -n "$found" ] || { echo "ERROR: $name override '$val' not found" >&2; exit 1; }
        printf '%s\n' "$found"
        return 0
    fi
    found=$(find_tool "$@" || true)
    [ -n "$found" ] || { echo "ERROR: $name not found in PATH" >&2; exit 1; }
    printf '%s\n' "$found"
}

# Resolve tools before cd so relative overrides from caller's CWD work cleanly.
CLANG=$(resolve_tool "clang" "${CLANG:-}" clang clang-18 clang-19 clang-17)
LD_LLD_PATH=$(resolve_tool "ld.lld" "${LD_LLD:-}" ld.lld ld.lld-18 ld.lld-19 ld.lld-17)
LLVM_STRIP=$(resolve_tool "llvm-strip" "${LLVM_STRIP:-}" llvm-strip llvm-strip-18 llvm-strip-19 llvm-strip-17)
LLVM_NM=$(resolve_tool "llvm-nm" "${LLVM_NM:-}" llvm-nm llvm-nm-18 llvm-nm-19 llvm-nm-17)

cd -- "$(dirname -- "$0")"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT INT TERM

set -- --target=armv7a-linux-androideabi21 "--ld-path=$LD_LLD_PATH" -fPIC -mthumb -mfloat-abi=softfp \
    -O2 -std=c11 -fno-builtin -ffreestanding -nostdlib -fvisibility=hidden \
    -Wall -Wextra -Werror -Wmissing-prototypes -Wstrict-prototypes -Wcast-align \
    -Wl,-z,noexecstack -Wl,-z,relro -Wl,-z,now

"$CLANG" "$@" -shared -Wl,-soname,liblog.so -o "$STAGE/liblog.so" stubs.c
log_defined=$("$LLVM_NM" -D --defined-only --just-symbol-name "$STAGE/liblog.so" | LC_ALL=C sort)
if [ "$log_defined" != "__android_log_print" ]; then
    echo "ERROR: stub liblog.so did not export __android_log_print" >&2
    exit 1
fi

"$CLANG" "$@" -shared -Wl,-soname,libHwAudio_dtshd.so -Wl,--no-undefined -Wl,--no-as-needed \
    "-L$STAGE" -llog -o "$STAGE/libHwAudio_dtshd.so" dtshd_passthrough.c

"$LLVM_STRIP" --strip-unneeded "$STAGE/libHwAudio_dtshd.so"

undef=$("$LLVM_NM" -D -u --just-symbol-name "$STAGE/libHwAudio_dtshd.so" | LC_ALL=C sort)
if [ "$undef" != "__android_log_print" ]; then
    echo "ERROR: unexpected undefined symbols in libHwAudio_dtshd.so:" >&2
    printf '%s\n' "$undef" >&2
    exit 1
fi

defined=$("$LLVM_NM" -D --defined-only --just-symbol-name "$STAGE/libHwAudio_dtshd.so" | LC_ALL=C sort)
expected_defined=$(printf '%s\n' dca_decoder_deinit dca_decoder_init dca_decoder_process dca_spdif_write_packet)
if [ "$defined" != "$expected_defined" ]; then
    echo "ERROR: unexpected exported symbols in libHwAudio_dtshd.so:" >&2
    printf '%s\n' "$defined" >&2
    exit 1
fi

cp "$STAGE/libHwAudio_dtshd.so" libHwAudio_dtshd.so.new
chmod 0644 libHwAudio_dtshd.so.new
mv libHwAudio_dtshd.so.new libHwAudio_dtshd.so

if [ "$INSTALL" = 1 ]; then
    out_dir=$(cd -- ../../module/hal && pwd)
    out_path="$out_dir/libHwAudio_dtshd.so"
    cp "$STAGE/libHwAudio_dtshd.so" "$out_path.new"
    chmod 0644 "$out_path.new"
    mv "$out_path.new" "$out_path"
    echo "installed $out_path"
fi

sz=$(wc -c < libHwAudio_dtshd.so | tr -d ' ')
echo "built $(pwd)/libHwAudio_dtshd.so ($sz bytes)"
