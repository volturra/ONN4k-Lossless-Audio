#!/bin/sh
# Read-only ADB helper to pull device audio binaries, policy, and build info for offline analysis.
# Usage: ./tools/pull_device_info.sh [output_dir]
set -eu

case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
SCRIPT_DIR=$(CDPATH='' cd -- "${_d:-/}" && pwd)
CONSTANTS_FILE="$SCRIPT_DIR/../module/common/constants.sh"

OUT_DIR="${1:-./device_dump}"
case "$OUT_DIR" in
-*) OUT_DIR="./$OUT_DIR" ;;
esac
ADB="${ADB:-adb}"

# Source side-effect-free constants directly when running in-repo; fall back only if standalone.
if [ -f "$CONSTANTS_FILE" ]; then
	# shellcheck source=../module/common/constants.sh
	. "$CONSTANTS_FILE"
fi
DEFAULT_AMLADECS=${DEFAULT_AMLADECS:-/vendor/lib/libamladecs.so}
DEFAULT_AUDIO_HAL=${DEFAULT_AUDIO_HAL:-/vendor/lib/hw/audio.primary.amlogic.so}
DEFAULT_DTS_LIB=${DEFAULT_DTS_LIB:-/odm/lib/libHwAudio_dtshd.so}
DEFAULT_POLICY=${DEFAULT_POLICY:-/odm/etc/audio_policy_configuration.xml}
DEFAULT_AML_CONFIG=${DEFAULT_AML_CONFIG:-/vendor/etc/aml_audio_config.json}
DEFAULT_T9015_KO=${DEFAULT_T9015_KO:-/vendor/lib/modules/amlogic-snd-codec-t9015.ko}
DEFAULT_TVSETTINGS_APK=${DEFAULT_TVSETTINGS_APK:-/system_ext/priv-app/TvSettingsTwoPanel/TvSettingsTwoPanel.apk}

BIND_FILES="
$DEFAULT_AMLADECS
$DEFAULT_AUDIO_HAL
$DEFAULT_DTS_LIB
$DEFAULT_POLICY
$DEFAULT_AML_CONFIG
"

EXTRA_FILES="
$DEFAULT_T9015_KO
$DEFAULT_TVSETTINGS_APK
"

command -v "$ADB" >/dev/null 2>&1 || { echo "ERROR: $ADB not found in PATH" >&2; exit 1; }
if ! state_err=$("$ADB" get-state 2>&1); then
	echo "ERROR: ADB device unavailable ($state_err)" >&2
	exit 1
fi

mkdir -p -- "$OUT_DIR"

# Warn if any target files are currently bind-mounted (e.g., module active -> would pull patched copies).
# Fall back from /proc/1/mounts (blocked for non-root adbd shell) to /proc/mounts.
active_mounts=$("$ADB" shell 'cat /proc/1/mounts 2>/dev/null || cat /proc/mounts 2>/dev/null' | tr -d '\r' || true)
if [ -z "$active_mounts" ]; then
	echo "WARN: could not read device mount table; pulled files may be patched if module is active" >&2
else
	# Canonicalize all target paths in a single adb shell call; parse safely without host globbing.
	bind_args=$(printf '%s\n' "$BIND_FILES" | tr '\n' ' ')
	canon_list=$("$ADB" shell "for p in $bind_args; do c=\$(readlink -f \"\$p\" 2>/dev/null || true); printf '%s|%s\n' \"\$p\" \"\${c:-\$p}\"; done" 2>/dev/null | tr -d '\r' || true)
	if [ -z "$canon_list" ]; then
		echo "WARN: could not canonicalize device paths; bind-mount check skipped" >&2
	else
		printf '%s\n' "$canon_list" | while IFS='|' read -r orig target; do
			if [ -z "$orig" ] || [ -z "$target" ]; then
				continue
			fi
			if printf '%s\n' "$active_mounts" | grep -qF " $target "; then
				echo "WARN: $orig is currently bind-mounted (disable module and reboot to pull stock files)" >&2
			fi
		done
	fi
fi

echo "Collecting device properties..."
{
	printf 'device=%s\n' "$("$ADB" shell getprop ro.product.device 2>/dev/null | tr -d '\r' || true)"
	printf 'model=%s\n' "$("$ADB" shell getprop ro.product.model 2>/dev/null | tr -d '\r' || true)"
	printf 'fingerprint=%s\n' "$("$ADB" shell getprop ro.build.fingerprint 2>/dev/null | tr -d '\r' || true)"
	printf 'kernel=%s\n' "$("$ADB" shell uname -r 2>/dev/null | tr -d '\r' || true)"
} > "$OUT_DIR/device_info.txt"

pull_file() {
	src="$1"
	dst="$OUT_DIR/$(basename -- "$src")"
	if "$ADB" pull "$src" "$dst" >/dev/null 2>&1; then
		echo "  pulled $src"
	else
		echo "  WARN: could not pull $src (may require root)" >&2
	fi
}

echo "Pulling vendor/odm/system_ext audio files..."
set -f
for f in $BIND_FILES $EXTRA_FILES; do
	pull_file "$f"
done
set +f

echo "Capturing dumpsys audio state..."
"$ADB" shell dumpsys media.audio_policy 2>/dev/null | tr -d '\r' > "$OUT_DIR/dumpsys_audio_policy.txt" || true
"$ADB" shell dumpsys media.audio_flinger 2>/dev/null | tr -d '\r' > "$OUT_DIR/dumpsys_audio_flinger.txt" || true

echo "Done. Saved to $OUT_DIR"
