#!/bin/sh
# Unit & mock-ADB integration tests for tools/verify_on_device.sh.
set -eu
LC_ALL=C
export LC_ALL

case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
REPO_ROOT=$(CDPATH='' cd -- "${_d:-/}/.." && pwd)
SCRIPT="$REPO_ROOT/tools/verify_on_device.sh"
GEN_FIXTURES="$REPO_ROOT/tests/gen_fixtures.py"

# shellcheck source=../module/common/constants.sh
. "$REPO_ROOT/module/common/constants.sh"

TMP_ROOT=$(mktemp -d)
cleanup() { rm -rf "$TMP_ROOT"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

REAL_UNAME=$(command -v uname)
REAL_MKTEMP=$(command -v mktemp)
REAL_RM=$(command -v rm)
REAL_SLEEP=$(command -v sleep)
REAL_SHA256SUM=$(command -v sha256sum || true)
REAL_SHASUM=$(command -v shasum || true)

HOST_PATCHER="$TMP_ROOT/elf_patcher_host"
"$REPO_ROOT/src/patcher/build.sh" --host "$HOST_PATCHER" >/dev/null

# Generate reusable stock ELF fixtures once per suite instead of per mock device.
FIX_DIR="$TMP_ROOT/fixtures"
mkdir -p "$FIX_DIR"
python3 "$GEN_FIXTURES" hal "$FIX_DIR/hal.so" --dts-cap-off 0x88
python3 "$GEN_FIXTURES" amladecs "$FIX_DIR/amladecs.so" --patch-off 0x380
python3 "$GEN_FIXTURES" ko "$FIX_DIR/t9015.ko" --play-off 0x188

STOCK_PAIR=$(printf '%s\n' "$SUPPORTED_PLATFORMS" | awk 'NF { print; exit }')
STOCK_DEVICE=${STOCK_PAIR%%|*}
STOCK_KERNEL=${STOCK_PAIR#*|}
MOD_PATH="/data/adb/modules/$MOD_ID"

PASS=0
FAIL=0

assert_eq() {
	if [ "$1" != "$2" ]; then
		echo "    ASSERT_EQ failed ($3): got [$1] expected [$2]" >&2
		exit 1
	fi
}

assert_file_contains() {
	if [ ! -f "$1" ]; then
		echo "    ASSERT_CONTAINS failed: file $1 missing" >&2
		exit 1
	fi
	if ! grep -q -- "$2" "$1" 2>/dev/null; then
		echo "    ASSERT_CONTAINS failed: [$2] not found in $1" >&2
		exit 1
	fi
}

assert_file_not_contains() {
	if [ ! -f "$1" ]; then
		echo "    ASSERT_NOT_CONTAINS failed: file $1 missing" >&2
		exit 1
	fi
	if grep -q -- "$2" "$1" 2>/dev/null; then
		echo "    ASSERT_NOT_CONTAINS failed: [$2] unexpectedly found in $1" >&2
		exit 1
	fi
}

assert_exists() {
	if [ ! -e "$1" ]; then
		echo "    ASSERT_EXISTS failed: $1 missing" >&2
		exit 1
	fi
}

file_mode_octal() {
	python3 -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"
}

set_manual_mode() {
	printf '2\n' > "$1/mode.state"
	printf 'PCM\n' > "$1/hal_mode.state"
}

# Create a realistic fake Android 14 device tree + mock adb that:
# - Rejects empty ANDROID_SERIAL="" exactly like real AOSP adb
# - Parses su with shlex (no shell-injection-prone printf unwrapping)
# - Enforces Android 14 SELinux EACCES on /vendor/lib/* and /sys/class/amhdmitx/* (and optional adb pull)
# - Forbids bare on-device awk (stock Android 14 /system/bin has no awk)
# - Guards resolved rm targets at runtime via mock_bin/rm (only onn_verify.* and root watcher.pid)
# - Enforces realistic DroidAudio setDigitalAudioMode (calling 3 when already 3 is a HAL no-op!)
# - Simulates realistic async stop/start + transient unsettled PID/hal_mode during HAL restart
# - Pushes real module/bin/elf_patcher bytes (real SHA-256 verification + qemu-arm execution when available)
# - Preserves raw bytes (including non-UTF-8 bytes) across stdout/stderr
make_mock_device() {
	_d=$(mktemp -d "$TMP_ROOT/case.XXXXXX")
	mkdir -p \
		"$_d/dev/vendor/lib/hw" \
		"$_d/dev/vendor/lib/modules" \
		"$_d/dev/vendor/etc" \
		"$_d/dev/odm/lib" \
		"$_d/dev/odm/etc" \
		"$_d/dev/system_ext/priv-app/TvSettingsTwoPanel" \
		"$_d/dev/data/local/tmp" \
		"$_d/dev/data/adb/magisk" \
		"$_d/dev$MOD_PATH/bin" \
		"$_d/dev$MOD_PATH/common" \
		"$_d/dev$MOD_PATH/hal" \
		"$_d/dev$DEFAULT_STATE_DIR" \
		"$_d/dev/proc/1" \
		"$_d/dev/proc/asound" \
		"$_d/dev/proc/sys/kernel/random" \
		"$_d/dev/proc/4242" \
		"$_d/dev/sys/module/amlogic_snd_codec_t9015/sections" \
		"$_d/dev/sys/class/amhdmitx/amhdmitx0" \
		"$_d/mock_bin"

	cp "$FIX_DIR/hal.so" "$_d/dev$DEFAULT_AUDIO_HAL"
	cp "$FIX_DIR/amladecs.so" "$_d/dev$DEFAULT_AMLADECS"
	cp "$FIX_DIR/t9015.ko" "$_d/dev$DEFAULT_T9015_KO"
	printf 'mock-dts-lib\n' > "$_d/dev$DEFAULT_DTS_LIB"
	cat > "$_d/dev$DEFAULT_POLICY" <<-'EOF'
	<audioPolicyConfiguration>
	    <mixPorts>
	        <mixPort name="compress offload" role="source">
	            <profile name="ac3" format="AUDIO_FORMAT_AC3" />
	        </mixPort>
	        <mixPort name="ms12 direct" role="source">
	            <profile name="ac3" format="AUDIO_FORMAT_AC3" />
	        </mixPort>
	    </mixPorts>
	    <devicePorts>
	        <devicePort tagName="HDMI Out" role="sink">
	            <profile name="ac3" format="AUDIO_FORMAT_AC3" />
	        </devicePort>
	    </devicePorts>
	    <surroundSound>
	        <formats>
	            <format name="AUDIO_FORMAT_AC3" />
	        </formats>
	    </surroundSound>
	</audioPolicyConfiguration>
	EOF
	printf '{"stock":1}\n' > "$_d/dev$DEFAULT_AML_CONFIG"
	printf 'mock-tvsettings\n' > "$_d/dev$DEFAULT_TVSETTINGS_APK"

	# Fake manager busybox (supports nsenter -t 1 -m -- ...) and resetprop
	cat > "$_d/dev/data/adb/magisk/busybox" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "nsenter" ]; then
		while [ "$1" != "--" ]; do shift; done
		shift
		if [ "$1" = "/system/bin/sh" ]; then
			shift
			exec /bin/sh "$@"
		fi
		exec "$@"
	fi
	exec "$@"
	EOF
	chmod 0755 "$_d/dev/data/adb/magisk/busybox"
	printf '#!/bin/sh\nexit 0\n' > "$_d/dev/data/adb/magisk/resetprop"
	chmod 0755 "$_d/dev/data/adb/magisk/resetprop"

	# Installed module files: service.sh creates a real /proc/4243 entry + atomic watcher.pid
	cp "$REPO_ROOT/module/module.prop" "$_d/dev$MOD_PATH/module.prop"
	cp "$HOST_PATCHER" "$_d/dev$MOD_PATH/bin/elf_patcher"
	chmod 0755 "$_d/dev$MOD_PATH/bin/elf_patcher"
	cat > "$_d/dev$MOD_PATH/service.sh" <<-'EOF'
	#!/bin/sh
	if [ "${1:-}" = "--watch" ]; then
		printf '%s\n' "$*" >> "$MOCK_DEV/watcher_restarted.log"
		mkdir -p "$MOCK_DEV/dev/proc/4243"
		printf 'Uid:\t0\t0\t0\t0\n' > "$MOCK_DEV/dev/proc/4243/status"
		printf '4243 (sh) S 1 1 1 0 -1 4194304 10 0 0 0 0 0 0 0 20 0 1 0 1000 0 0\n' > "$MOCK_DEV/dev/proc/4243/stat"
		printf '/system/bin/sh\0%s/dev/data/adb/modules/%s/service.sh\0--watch\0' "$MOCK_DEV" "$MOD_ID" > "$MOCK_DEV/dev/proc/4243/cmdline"
		printf 'boot-1234 4243 1000\n' > "$MOCK_DEV/dev$DEFAULT_STATE_DIR/watcher.pid.tmp"
		mv "$MOCK_DEV/dev$DEFAULT_STATE_DIR/watcher.pid.tmp" "$MOCK_DEV/dev$DEFAULT_STATE_DIR/watcher.pid"
	fi
	exit 0
	EOF
	printf '#!/bin/sh\nexit 0\n' > "$_d/dev$MOD_PATH/uninstall.sh"
	chmod 0755 "$_d/dev$MOD_PATH/service.sh" "$_d/dev$MOD_PATH/uninstall.sh"

	# Realistic compat.sh & constants.sh stubs mirroring module/common/compat.sh contracts
	cp "$REPO_ROOT/module/common/constants.sh" "$_d/dev$MOD_PATH/common/constants.sh"
	cat > "$_d/dev$MOD_PATH/common/compat.sh" <<-'EOF'
	. "$MODDIR/common/constants.sh"
	WATCHER_PID_FILE="$MOCK_DEV/dev$DEFAULT_STATE_DIR/watcher.pid"
	compat_check() {
		if [ "${MOCK_COMPAT_FAIL:-0}" = 1 ]; then
			COMPAT_REASON="audio HAL is not compatible with on-device patcher"
			return 1
		fi
		return 0
	}
	current_boot_id() {
		cat "$MOCK_DEV/dev/proc/sys/kernel/random/boot_id" 2>/dev/null || true
	}
	is_valid_pid() {
		case "${1:-}" in '' | *[!0-9]*) return 1 ;; esac
		[ "$1" -gt 1 ]
	}
	watcher_pid_matches() {
		_wp="$1"; _ws="$2"
		[ -d "$MOCK_DEV/dev/proc/$_wp" ] || return 1
		case "$_ws" in '' | *[!0-9]*) return 1 ;; esac
		_st=$(sed -n 's/.*) //p' "$MOCK_DEV/dev/proc/$_wp/stat" 2>/dev/null | cut -d' ' -f20)
		[ -n "$_st" ] && [ "$_st" = "$_ws" ]
	}
	stop_watcher() {
		[ -f "$WATCHER_PID_FILE" ] || return 0
		read -r _sb _sp _ss < "$WATCHER_PID_FILE" 2>/dev/null || true
		if is_valid_pid "$_sp" && watcher_pid_matches "$_sp" "$_ss"; then
			if [ "${MOCK_WATCHER_STUCK:-0}" != 1 ]; then
				printf '%s\n' "$_sp" >> "$MOCK_DEV/watcher_killed.log"
				"$REAL_RM" -rf "$MOCK_DEV/dev/proc/$_sp"
				rm -f "$WATCHER_PID_FILE"
			fi
		fi
		return 0
	}
	audio_flinger_ready() {
		service check media.audio_flinger 2>/dev/null | grep -q ': found'
	}
	hal_mode() {
		dumpsys media.audio_flinger 2>/dev/null | sed -n "$HAL_MODE_SED" | head -n 1
	}
	digital_mode_get() {
		_hex=$({ service call "$DROIDAUDIO" "$DROIDAUDIO_CALL_GET" 2>/dev/null | tr '\r\n\t' '   '; printf '\n'; } |
			sed -n "$DROIDAUDIO_PARCEL_SED")
		case "$_hex" in
		[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
			printf '%d\n' "$((0x$_hex))"
			return 0
			;;
		*) return 1 ;;
		esac
	}
	service_pid() {
		if [ "$1" = "audioserver" ]; then
			echo "2001"
			return 0
		fi
		if [ "${MOCK_NO_HAL_PID:-0}" = 1 ]; then
			return 1
		fi
		_sp=$(cat "$MOCK_DEV/pid_settle_polls" 2>/dev/null || echo 0)
		if [ "$_sp" -gt 0 ]; then
			printf '%d\n' "$((_sp - 1))" > "$MOCK_DEV/pid_settle_polls"
			return 1
		fi
		_p=$(getprop "init.svc_debug_pid.$1" 2>/dev/null || true)
		if ! is_valid_pid "$_p"; then
			# Simulate compat.sh busybox pgrep fallback when init.svc_debug_pid is empty on user builds
			_p=$(cat "$MOCK_DEV/svc.vendor.audio-hal.pid" 2>/dev/null || true)
		fi
		is_valid_pid "$_p" || return 1
		printf '%s\n' "$_p"
	}
	EOF

	# Realistic action.sh stub (like real module/action.sh, exits 0 on recovery failures & mode clobber)
	cat > "$_d/dev$MOD_PATH/action.sh" <<-'EOF'
	#!/bin/sh
	_m=$(cat "$MOCK_DEV/mode.state")
	_h=$(cat "$MOCK_DEV/hal_mode.state")
	if [ "$_m" = "1" ] && [ "${MOCK_ACTION_CLOBBER_AUTO:-0}" = 1 ]; then
		printf '3\n' > "$MOCK_DEV/mode.state"
		printf 'BYPASS\n' > "$MOCK_DEV/hal_mode.state"
		echo "Recovered HAL Passthrough mode (HAL: BYPASS)."
	elif [ "$_m" = "3" ] && [ "$_h" != "BYPASS" ]; then
		if [ "${MOCK_ACTION_NO_RECOVER:-0}" != 1 ]; then
			printf 'BYPASS\n' > "$MOCK_DEV/hal_mode.state"
			echo "Recovered HAL Passthrough mode (HAL: BYPASS)."
		fi
	fi
	echo "Firmware:          supported"
	exit 0
	EOF
	chmod 0755 "$_d/dev$MOD_PATH/action.sh"

	# Proc & sysfs fixtures
	printf 'boot-1234\n' > "$_d/dev/proc/sys/kernel/random/boot_id"
	printf 't9015rate 16384 0 - Live 0xffffffc001000000\n' > "$_d/dev/proc/modules"
	printf 'none %s ext4 rw 0 0\n' "$DEFAULT_DTS_LIB" > "$_d/dev/proc/1/mounts"
	printf ' 0 [AMLAUGESOUND   ]: aml-augesound\n' > "$_d/dev/proc/asound/cards"
	printf '0xffffffc001000000\n' > "$_d/dev/sys/module/amlogic_snd_codec_t9015/sections/.data"
	printf 'CodingType MaxChannels\nDolby_TrueHD, 8 ch\nDTS-HD, 8 ch\n' > "$_d/dev/sys/class/amhdmitx/amhdmitx0/aud_cap"
	printf '00ffffffffffff00\n' > "$_d/dev/sys/class/amhdmitx/amhdmitx0/rawedid"
	printf '2160p60hz\n' > "$_d/dev/sys/class/amhdmitx/amhdmitx0/disp_cap"

	# Realistic /proc/4242 watcher metadata
	printf 'Uid:\t0\t0\t0\t0\n' > "$_d/dev/proc/4242/status"
	printf '4242 (sh) S 1 1 1 0 -1 4194304 10 0 0 0 0 0 0 0 20 0 1 0 999 0 0\n' > "$_d/dev/proc/4242/stat"
	printf '/system/bin/sh\0%s/dev%s/service.sh\0--watch\0' "$_d" "$MOD_PATH" > "$_d/dev/proc/4242/cmdline"

	printf '3\n' > "$_d/mode.state"
	printf 'BYPASS\n' > "$_d/hal_mode.state"
	printf 'device\n' > "$_d/adb_state"
	printf '%s\n' "$STOCK_DEVICE" > "$_d/prop.device"
	printf '%s\n' "$STOCK_KERNEL" > "$_d/kernel"
	printf 'true\n' > "$_d/prop.truehd"
	printf 'false\n' > "$_d/prop.forceddp"
	printf 'running\n' > "$_d/svc.vendor.audio-hal"
	printf '1001\n' > "$_d/svc.vendor.audio-hal.pid"
	printf 'running\n' > "$_d/svc.audioserver"
	printf '0\n' > "$_d/stop_polls"
	printf '0\n' > "$_d/hal_settle_polls"
	printf '0\n' > "$_d/pid_settle_polls"
	printf 't9015rate: patched 0xffffffc001000000 -> ffffffc001000048\n' > "$_d/dmesg"
	printf '2026-11-30 apply.log data_base=0xffffffc001000048 ok\n' > "$_d/dev$DEFAULT_STATE_DIR/apply.log"
	printf '01-01 00:00:01 I dtshd_passthrough: initialized\n' > "$_d/logcat"
	printf 'AUDIO_FORMAT_DOLBY_TRUEHD AUDIO_FORMAT_DTS_HD\n' > "$_d/dumpsys_policy"
	printf 'su_c\n' > "$_d/root_mode" # direct | su_c | su_0 | none

	# Stock Android 14 /system/bin (Toybox) does NOT ship awk: fail loudly if any on-device code calls bare awk!
	cat > "$_d/mock_bin/awk" <<-'EOF'
	#!/bin/sh
	echo "awk: inaccessible or not found (Android Toybox has no awk)" >&2
	exit 127
	EOF

	# Runtime-resolved rm guard: only allow deleting onn_verify.* temp dirs (and root watcher.pid via stop_watcher)
	cat > "$_d/mock_bin/rm" <<-'EOF'
	#!/bin/sh
	for _a in "$@"; do
		case "$_a" in
		-*) continue ;;
		esac
		_ok=0
		if [ "${MOCK_IS_ROOT:-0}" = 1 ]; then
			if [ "$_a" = "$MOCK_DEV/dev$DEFAULT_STATE_DIR/watcher.pid" ]; then
				_ok=1
			fi
			case "$_a" in
			"$MOCK_DEV/dev/data/adb/onn_verify."*)
				_tail="${_a#"$MOCK_DEV/dev/data/adb/onn_verify."}"
				case "$_tail" in "" | */* | *..*) ;; *) _ok=1 ;; esac
				;;
			"$MOCK_DEV/dev/data/local/tmp/onn_verify."*)
				# Allowed when root_mode=direct (adbd runs as root for shell commands too)
				if [ "$(cat "$MOCK_DEV/root_mode")" = "direct" ]; then
					_tail="${_a#"$MOCK_DEV/dev/data/local/tmp/onn_verify."}"
					case "$_tail" in "" | */* | *..*) ;; *) _ok=1 ;; esac
				fi
				;;
			esac
		else
			case "$_a" in
			"$MOCK_DEV/dev/data/local/tmp/onn_verify."*)
				_tail="${_a#"$MOCK_DEV/dev/data/local/tmp/onn_verify."}"
				case "$_tail" in "" | */* | *..*) ;; *) _ok=1 ;; esac
				;;
			esac
		fi
		if [ "$_ok" != 1 ]; then
			echo "MOCK_RM SECURITY GUARD: blocked unexpected rm target (root=${MOCK_IS_ROOT:-0}): $_a" >&2
			exit 99
		fi
	done
	exec "$REAL_RM" "$@"
	EOF

	# Mock Android CLI tools placed on PATH inside mock_adb's shell
	cat > "$_d/mock_bin/getprop" <<-'EOF'
	#!/bin/sh
	case "$1" in
	ro.product.device) cat "$MOCK_DEV/prop.device" ;;
	ro.product.model) echo "onn 4K Pro" ;;
	ro.build.fingerprint) echo "onn/jarvis2/14/TEST" ;;
	init.svc.vendor.audio-hal)
		_st=$(cat "$MOCK_DEV/svc.vendor.audio-hal")
		if [ "$_st" = "stopping" ]; then
			_rem=$(cat "$MOCK_DEV/stop_polls")
			if [ "$_rem" -gt 0 ]; then
				printf '%d\n' "$((_rem - 1))" > "$MOCK_DEV/stop_polls"
				echo "stopping"
			else
				printf 'stopped\n' > "$MOCK_DEV/svc.vendor.audio-hal"
				echo "stopped"
			fi
		else
			printf '%s\n' "$_st"
		fi
		;;
	init.svc_debug_pid.vendor.audio-hal)
		if [ "${MOCK_NO_DEBUG_PID:-0}" = 1 ]; then echo ""; else cat "$MOCK_DEV/svc.vendor.audio-hal.pid"; fi
		;;
	init.svc.audioserver) cat "$MOCK_DEV/svc.audioserver" ;;
	ro.vendor.platform.*)
		[ "${MOCK_IS_ROOT:-0}" = 1 ] || { echo ""; exit 0; }
		case "$1" in
		*truehd*) cat "$MOCK_DEV/prop.truehd" ;;
		*forceddp*) cat "$MOCK_DEV/prop.forceddp" ;;
		esac
		;;
	*) echo "" ;;
	esac
	EOF
	cat > "$_d/mock_bin/uname" <<-'EOF'
	#!/bin/sh
	if [ "${1:-}" = "-r" ]; then cat "$MOCK_DEV/kernel"; else exec "$REAL_UNAME" "$@"; fi
	EOF
	cat > "$_d/mock_bin/dumpsys" <<-'EOF'
	#!/bin/sh
	case "$1" in
	media.audio_policy) cat "$MOCK_DEV/dumpsys_policy" ;;
	media.audio_flinger)
		_sp=$(cat "$MOCK_DEV/hal_settle_polls" 2>/dev/null || echo 0)
		if [ "$_sp" -gt 0 ]; then
			printf '%d\n' "$((_sp - 1))" > "$MOCK_DEV/hal_settle_polls"
			echo "  (HAL still attaching...)"
		else
			printf '  digital_audio_mode: %s\n' "$(cat "$MOCK_DEV/hal_mode.state")"
		fi
		;;
	esac
	EOF
	cat > "$_d/mock_bin/service" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "check" ] && [ "$2" = "media.audio_flinger" ]; then
		echo "Service media.audio_flinger: found"
		exit 0
	fi
	if [ "$1" = "call" ] && [ "$3" = "22" ]; then
		_m=$(cat "$MOCK_DEV/mode.state")
		printf "Result: Parcel(\t00000000 %08x '........')\n" "$_m"
		exit 0
	fi
	if [ "$1" = "call" ] && [ "$3" = "21" ] && [ "$4" = "i32" ]; then
		if [ "${MOCK_SET_MODE_FAIL_VAL:-}" = "$5" ]; then
			echo "Result: Parcel(fffffff7 '....')"
			exit 0
		fi
		_prev=$(cat "$MOCK_DEV/mode.state")
		_svc=$(cat "$MOCK_DEV/svc.vendor.audio-hal")
		printf '%s\n' "$5" > "$MOCK_DEV/mode.state"
		# Realistic DroidAudio behavior: HAL only receives BYPASS when HAL is running AND mode changes -> 3!
		if [ "$_svc" = "running" ]; then
			[ "$5" = "1" ] && printf 'AUTO\n' > "$MOCK_DEV/hal_mode.state"
			[ "$5" = "3" ] && [ "$_prev" != "3" ] && printf 'BYPASS\n' > "$MOCK_DEV/hal_mode.state"
		fi
		echo "Result: Parcel(00000000 '....')"
		exit 0
	fi
	exit 1
	EOF
	cat > "$_d/mock_bin/stop" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "vendor.audio-hal" ]; then
		if [ "${MOCK_ASYNC_STOP_POLLS:-0}" -gt 0 ]; then
			printf '%s\n' "$MOCK_ASYNC_STOP_POLLS" > "$MOCK_DEV/stop_polls"
			printf 'stopping\n' > "$MOCK_DEV/svc.vendor.audio-hal"
		else
			printf 'stopped\n' > "$MOCK_DEV/svc.vendor.audio-hal"
		fi
	fi
	exit 0
	EOF
	cat > "$_d/mock_bin/start" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "vendor.audio-hal" ]; then
		if [ "${MOCK_START_FAIL_ONCE:-0}" = 1 ] && [ ! -f "$MOCK_DEV/start_failed_once" ]; then
			touch "$MOCK_DEV/start_failed_once"
			exit 0
		fi
		if [ "${MOCK_SETTLE_POLLS:-0}" -gt 0 ]; then
			printf '%s\n' "$MOCK_SETTLE_POLLS" > "$MOCK_DEV/hal_settle_polls"
			printf '%s\n' "$MOCK_SETTLE_POLLS" > "$MOCK_DEV/pid_settle_polls"
		fi
		_old=$(cat "$MOCK_DEV/svc.vendor.audio-hal.pid")
		printf '%d\n' "$((_old + 1))" > "$MOCK_DEV/svc.vendor.audio-hal.pid"
		printf 'running\n' > "$MOCK_DEV/svc.vendor.audio-hal"
		# Realistic Android behavior: vendor.audio-hal restart drops HAL back to AUTO while DroidAudio stays 3
		printf 'AUTO\n' > "$MOCK_DEV/hal_mode.state"
	fi
	exit 0
	EOF
	cat > "$_d/mock_bin/dmesg" <<-'EOF'
	#!/bin/sh
	cat "$MOCK_DEV/dmesg"
	EOF
	cat > "$_d/mock_bin/logcat" <<-'EOF'
	#!/bin/sh
	if [ "${MOCK_LOGCAT_FAIL:-0}" = 1 ]; then
		exit 1
	fi
	cat "$MOCK_DEV/logcat"
	EOF
	cat > "$_d/mock_bin/sha256sum" <<-'EOF'
	#!/bin/sh
	case "$1" in
	*aml_audio_config.json)
		if [ "${MOCK_BAD_AML_CFG:-0}" = 1 ]; then echo "deadbeef  $1"; else echo "$AML_CONFIG_STOCK_SHA256  $1"; fi
		;;
	*TvSettingsTwoPanel.apk)
		if [ "${MOCK_BAD_TVSETTINGS:-0}" = 1 ]; then echo "00000000  $1"; else echo "$TVSETTINGS_SHA256  $1"; fi
		;;
	*)
		if [ -n "${REAL_SHA256SUM:-}" ]; then
			exec "$REAL_SHA256SUM" "$@"
		elif [ -n "${REAL_SHASUM:-}" ]; then
			exec "$REAL_SHASUM" -a 256 "$@"
		else
			python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest() + "  " + sys.argv[1])' "$1"
		fi
		;;
	esac
	EOF
	cat > "$_d/mock_bin/kill" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "-0" ]; then
		[ -d "$MOCK_DEV/dev/proc/$2" ] && exit 0
		exit 1
	fi
	exit 1
	EOF
	cat > "$_d/mock_bin/mktemp" <<-'EOF'
	#!/bin/sh
	if [ "${MOCK_BAD_MKTEMP:-0}" = 1 ]; then
		echo "/data/local/tmp/onn_verify.../escape"
		exit 0
	fi
	exec "$REAL_MKTEMP" "$@"
	EOF
	cat > "$_d/mock_bin/sleep" <<-'EOF'
	#!/bin/sh
	"$REAL_SLEEP" 0.05 2>/dev/null || "$REAL_SLEEP" 1
	EOF
	chmod 0755 "$_d/mock_bin/"*

	cat > "$_d/mock_adb" <<'PYEOF'
#!/usr/bin/env python3
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

MOCK = Path(os.environ["MOCK_DEV"]).resolve()
DEV = (MOCK / "dev").resolve()
HOST_PATCHER = os.environ["HOST_PATCHER"]

args = sys.argv[1:]
serial = None
if len(args) >= 2 and args[0] == "-s":
    serial = args[1]
    args = args[2:]
elif "ANDROID_SERIAL" in os.environ:
    # Match real AOSP adb: exported empty ANDROID_SERIAL="" fails with device '' not found!
    serial = os.environ["ANDROID_SERIAL"]
    if serial == "":
        sys.stderr.write("error: device '' not found\n")
        sys.exit(1)

if serial:
    with open(MOCK / "adb_serials.log", "a", encoding="utf-8") as sf:
        sf.write(serial + "\n")

if not args:
    sys.exit(1)

cmd = args[0]
root_mode = (MOCK / "root_mode").read_text(encoding="utf-8").strip()

def map_path(p: str) -> Path:
    rel = p.lstrip("/")
    target = (DEV / rel).resolve()
    target.relative_to(DEV)  # raises ValueError if path escapes DEV
    return target

if cmd == "get-state":
    if os.environ.get("MOCK_ADB_COLD_START") == "1":
        sys.stderr.write("* daemon not running; starting now at tcp:5037\n* daemon started successfully\n")
    st = (MOCK / "adb_state").read_text(encoding="utf-8").strip()
    if st == "ERR":
        sys.stderr.write("error: no devices/emulators found\n")
        sys.exit(1)
    sys.stdout.write(st + "\n")
    sys.exit(0)

if cmd == "push":
    src, dst = args[1], args[2]
    dst_p = map_path(dst)
    dst_p.parent.mkdir(parents=True, exist_ok=True)
    # Copy real bytes unchanged so root staging SHA-256 verification tests actual file integrity!
    shutil.copy2(src, dst_p)
    if os.environ.get("MOCK_TAMPER_PUSH") == "1" and os.path.basename(src) == "elf_patcher":
        data = bytearray(dst_p.read_bytes())
        if data:
            data[-1] ^= 0xFF
            dst_p.write_bytes(bytes(data))
    sys.stdout.write(f"{src}: 1 file pushed.\n")
    sys.exit(0)

if cmd == "pull":
    src, dst = args[1], args[2]
    if os.environ.get("MOCK_ENFORCE_PULL_SELINUX") == "1" and root_mode != "direct":
        if src.startswith("/vendor/lib/") or src.startswith("/odm/lib/"):
            sys.stderr.write(f"adb: error: failed to copy '{src}' to '{dst}': remote open failed: Permission denied\n")
            sys.exit(1)
    src_p = map_path(src)
    if not src_p.is_file():
        sys.exit(1)
    shutil.copy2(src_p, dst)
    sys.exit(0)

if cmd != "shell":
    sys.exit(1)

shell_cmd = " ".join(args[1:])
is_root = (root_mode == "direct")

# Parse su invocations strictly via shlex (never shell-evaluating unparsed strings)
stripped = shell_cmd.strip()
if stripped.startswith("su "):
    toks = shlex.split(stripped)
    if len(toks) == 3 and toks[0] == "su" and toks[1] == "-c":
        if root_mode != "su_c":
            sys.exit(1)
        is_root = True
        shell_cmd = toks[2]
    elif len(toks) == 5 and toks[0] == "su" and toks[1] == "0" and toks[2] == "sh" and toks[3] == "-c":
        if root_mode != "su_0":
            sys.exit(1)
        is_root = True
        shell_cmd = toks[4]
    else:
        sys.exit(1)

if shell_cmd.strip() == "id -u":
    sys.stdout.write(("0\r\n") if is_root else "2000\r\n")
    sys.exit(0)

# Enforce realistic Android 14 SELinux EACCES independently for /sys/class/amhdmitx/ and /vendor/lib/
if not is_root and os.environ.get("MOCK_ENFORCE_SELINUX", "1") == "1":
    if "/sys/class/amhdmitx/" in shell_cmd:
        shell_cmd = shell_cmd.replace("/sys/class/amhdmitx/amhdmitx0/", "/nonexistent_selinux_denied/")
    if "/vendor/lib/" in shell_cmd:
        shell_cmd = shell_cmd.replace("/vendor/lib/", "/nonexistent_selinux_denied/")

# Translate device-root paths into DEV/ and normalize Android /system/bin/{service,sh} + kill -0
translated = shell_cmd.replace("/system/bin/service", "service")
translated = translated.replace("/system/bin/sh", "/bin/sh")
translated = re.sub(r"\bkill -0\b", f"{MOCK}/mock_bin/kill -0", translated)
translated = re.sub(
    r"(?<![A-Za-z0-9_./-])/(data|vendor|odm|system_ext|proc|sys)/",
    lambda m: f"{DEV}/{m.group(1)}/",
    translated,
)

# Optional fault injection for dry_run_patch_elf patch-* exit code propagation testing
fail_patch = os.environ.get("MOCK_PATCH_FAIL_SPEC", "")
qemu_arm = shutil.which("qemu-arm")
def _wrap_patcher_exec(m: re.Match) -> str:
    quoted_path = m.group(1)
    subcmd = m.group(2)
    if fail_patch and fail_patch.startswith(subcmd + ":"):
        code = fail_patch.split(":", 1)[1]
        return f"sh -c 'echo injected_patch_failure >&2; exit {code}' --"
    if qemu_arm:
        return f"{shlex.quote(qemu_arm)} {quoted_path} {subcmd}"
    return f"{shlex.quote(HOST_PATCHER)} {subcmd}"

translated = re.sub(
    r"('[^']*onn_verify\.[^']*?/elf_patcher')\s+(check-hal|patch-hal|check-amladecs|patch-amladecs|find-t9015-offset)\b",
    _wrap_patcher_exec,
    translated,
)

env = os.environ.copy()
env["PATH"] = f"{MOCK / 'mock_bin'}:{env.get('PATH', '')}"
env["MOCK_IS_ROOT"] = "1" if is_root else "0"
env["MOCK_DEV"] = str(MOCK)

# Run in binary mode so raw non-UTF-8 bytes in dmesg/logcat are preserved end-to-end
p = subprocess.run(["/bin/sh", "-c", translated], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
dev_bytes = (str(DEV) + "/").encode("utf-8")
out = p.stdout.replace(dev_bytes, b"/").replace(b"\n", b"\r\n")
err = p.stderr.replace(dev_bytes, b"/").replace(b"\n", b"\r\n")
sys.stdout.buffer.write(out)
sys.stderr.buffer.write(err)
sys.exit(p.returncode)
PYEOF
	chmod 0755 "$_d/mock_adb"
	printf '%s\n' "$_d"
}

run_verify() {
	_dev="$1"
	shift
	MOCK_DEV="$_dev" \
	HOST_PATCHER="$HOST_PATCHER" \
	REAL_UNAME="$REAL_UNAME" \
	REAL_MKTEMP="$REAL_MKTEMP" \
	REAL_RM="$REAL_RM" \
	REAL_SLEEP="$REAL_SLEEP" \
	REAL_SHA256SUM="$REAL_SHA256SUM" \
	REAL_SHASUM="$REAL_SHASUM" \
	MOD_ID="$MOD_ID" \
	DEFAULT_STATE_DIR="$DEFAULT_STATE_DIR" \
	AML_CONFIG_STOCK_SHA256="$AML_CONFIG_STOCK_SHA256" \
	TVSETTINGS_SHA256="$TVSETTINGS_SHA256" \
	ADB="$_dev/mock_adb" \
	sh "$SCRIPT" "$@"
}

make_patched_postflash_device() {
	_d=$(make_mock_device)
	"$HOST_PATCHER" patch-hal "$_d/dev$DEFAULT_AUDIO_HAL" "$_d/hal_p.so"
	mv "$_d/hal_p.so" "$_d/dev$DEFAULT_AUDIO_HAL"
	"$HOST_PATCHER" patch-amladecs "$_d/dev$DEFAULT_AMLADECS" "$_d/ad_p.so"
	mv "$_d/ad_p.so" "$_d/dev$DEFAULT_AMLADECS"
	cat > "$_d/dev$DEFAULT_POLICY" <<-'EOF'
	<audioPolicyConfiguration>
	    <mixPorts>
	        <mixPort name="compress offload" role="source">
	            <profile name="dtshd" format="AUDIO_FORMAT_DTS_HD" />
	        </mixPort>
	        <mixPort name="ms12 direct" role="source">
	            <profile name="dtshd" format="AUDIO_FORMAT_DTS_HD" />
	        </mixPort>
	    </mixPorts>
	    <devicePorts>
	        <devicePort tagName="HDMI Out" role="sink">
	            <profile name="dtshd" format="AUDIO_FORMAT_DTS_HD" />
	        </devicePort>
	    </devicePorts>
	    <surroundSound>
	        <formats>
	            <format name="AUDIO_FORMAT_DOLBY_TRUEHD" />
	            <format name="AUDIO_FORMAT_DTS_HD" />
	        </formats>
	    </surroundSound>
	</audioPolicyConfiguration>
	EOF
	printf '{"Passthrough_Audio_Config":1}\n' > "$_d/dev$DEFAULT_AML_CONFIG"
	printf 'boot-1234 4242 999\n' > "$_d/dev$DEFAULT_STATE_DIR/watcher.pid"
	printf '%s\n' "$_d"
}

test_cli_options_and_adb_connection() {
	_d=$(make_mock_device)

	rc=0; run_verify "$_d" >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "no args"
	rc=0; run_verify "$_d" --bogus preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "unknown flag"
	rc=0; run_verify "$_d" preflight extra >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "extra arg"
	rc=0; run_verify "$_d" -o "" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "empty -o rejected"
	rc=0; run_verify "$_d" -s "" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "empty -s rejected"
	rc=0; run_verify "$_d" recovery >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "2" "recovery requires --confirm-mutate"
	help_out=$(run_verify "$_d" --help)
	printf '%s\n' "$help_out" | grep -q 'preflight'

	# Cold ADB daemon startup writes to stderr while stdout is 'device' -> must succeed!
	MOCK_ADB_COLD_START=1 run_verify "$_d" -o "$_d/rep_cold" preflight >/dev/null
	assert_file_contains "$_d/rep_cold/summary.txt" 'PASS.*ADB device connected'

	# Pre-existing shared OUT_DIR must NOT have its permissions mutated by chmod 0700!
	mkdir -p "$_d/shared_dir"
	chmod 0755 "$_d/shared_dir"
	run_verify "$_d" -o "$_d/shared_dir" preflight >/dev/null
	assert_eq "$(file_mode_octal "$_d/shared_dir")" "755" "pre-existing OUT_DIR permissions preserved"

	# Offline / missing ADB device -> exit 1
	printf 'offline\n' > "$_d/adb_state"
	rc=0; run_verify "$_d" -o "$_d/out_off" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "1" "offline adb"
	printf 'ERR\n' > "$_d/adb_state"
	rc=0; run_verify "$_d" -o "$_d/out_err" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "1" "missing adb"
}

test_host_symlink_and_remote_staging_security() {
	_d=$(make_mock_device)

	# Symlink OUT_DIR rejected (bare + trailing slash)
	mkdir -p "$_d/real_target"
	ln -s "$_d/real_target" "$_d/sym_out"
	rc=0; run_verify "$_d" -o "$_d/sym_out" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "1" "symlink OUT_DIR rejected"
	rc=0; run_verify "$_d" -o "$_d/sym_out/" preflight >/dev/null 2>&1 || rc=$?; assert_eq "$rc" "1" "trailing-slash symlink OUT_DIR rejected"

	# Pre-existing symlink report file inside real OUT_DIR rejected without overwriting victim
	mkdir -p "$_d/rep_symf"
	printf 'KEEP_ME\n' > "$_d/victim.txt"
	ln -s "$_d/victim.txt" "$_d/rep_symf/device_info.txt"
	rc=0; run_verify "$_d" -o "$_d/rep_symf" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "symlink report file rejected"
	assert_eq "$(cat "$_d/victim.txt")" "KEEP_ME" "victim file not overwritten via symlink"

	# Pre-existing OUT_DIR/blobs directory containing symlink refused by --pull-blobs!
	mkdir -p "$_d/rep_blobs_sym/blobs"
	ln -s "$_d/victim.txt" "$_d/rep_blobs_sym/blobs/device_info.txt"
	rc=0; run_verify "$_d" -o "$_d/rep_blobs_sym" --pull-blobs preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "pre-existing blobs dir fails --pull-blobs"
	assert_file_contains "$_d/rep_blobs_sym/summary.txt" 'FAIL.*Refusing to write blobs into pre-existing path'
	assert_eq "$(cat "$_d/victim.txt")" "KEEP_ME" "victim file not overwritten via pre-existing blobs dir"

	# Malicious mktemp output rejected cleanly without attempting rm -rf
	rc=0; MOCK_BAD_MKTEMP=1 run_verify "$_d" -o "$_d/rep_mkt" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "malicious mktemp fails preflight"
	assert_file_contains "$_d/rep_mkt/summary.txt" 'FAIL.*Could not create safe remote temp dir'

	# Tampered shell-staged binary caught by root SHA-256 verification before exec!
	rc=0; MOCK_TAMPER_PUSH=1 run_verify "$_d" -o "$_d/rep_tamper" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "tampered elf_patcher fails preflight"
	assert_file_contains "$_d/rep_tamper/summary.txt" 'FAIL.*Root-staged elf_patcher SHA-256 mismatch'
	assert_file_not_contains "$_d/rep_tamper/summary.txt" 'elf_patcher check-hal'
}

test_preflight_su_c_and_direct_root_cleanup() {
	_d=$(make_mock_device)

	# SELinux denial is ON for non-root shell -> proves preflight runs via su_c + root-staged elf_patcher!
	run_verify "$_d" -s TESTSER123 -o "$_d/rep" preflight >/dev/null

	assert_eq "$(file_mode_octal "$_d/rep")" "700" "newly created report dir mode 0700"
	assert_file_contains "$_d/adb_serials.log" '^TESTSER123$'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*Root access verified (mode=su_c)'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*Root manager tools available (busybox + resetprop)'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*Runtime kernel/audio prerequisites ready'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*DroidAudio service responding'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*elf_patcher check-hal: stock'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*elf_patcher patch-hal dry-run succeeded'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*elf_patcher patch-amladecs dry-run succeeded'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*elf_patcher find-t9015-offset: 0x188'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*64-bit kernel VA validated (live base)'
	assert_file_contains "$_d/rep/summary.txt" 'PASS.*Captured HDMI EDID & sound card telemetry'
	assert_file_contains "$_d/rep/summary.txt" 'FAIL=0 WARN=0 SKIP=0'
	assert_file_contains "$_d/rep/device_info.txt" '^t9015_play_off=0x188$'
	assert_file_contains "$_d/rep/device_info.txt" '^hal_patched_sha256=[0-9a-f]'
	assert_file_contains "$_d/rep/edid_info.txt" 'Dolby_TrueHD'

	assert_eq "$(ls -A "$_d/dev/data/local/tmp")" "" "remote /data/local/tmp cleaned up"
	_adb_left=$(find "$_d/dev/data/adb" -maxdepth 1 -name 'onn_verify.*')
	assert_eq "$_adb_left" "" "remote /data/adb/onn_verify.* cleaned up"
	assert_file_not_contains "$_d/rep/summary.txt" 'ffffffc0'
	assert_file_not_contains "$_d/rep/device_info.txt" 'ffffffc0'

	# ROOT_MODE=direct (adb root) also works cleanly and cleans both temp dirs
	printf 'direct\n' > "$_d/root_mode"
	run_verify "$_d" -o "$_d/rep_direct" preflight >/dev/null
	assert_file_contains "$_d/rep_direct/summary.txt" 'PASS.*Root access verified (mode=direct)'
	assert_file_contains "$_d/rep_direct/summary.txt" 'FAIL=0 WARN=0 SKIP=0'
	assert_eq "$(ls -A "$_d/dev/data/local/tmp")" "" "direct root /data/local/tmp cleaned up"
}

test_preflight_resetprop_trust_and_kptr_synthetic_va() {
	# Untrusted magisk on PATH AND resetprop outside compat.sh locked PATH must both be REJECTED!
	_d=$(make_mock_device)
	rm -f "$_d/dev/data/adb/magisk/resetprop"
	mkdir -p "$_d/dev/data/local/tmp/evil_mtmp"
	printf '#!/bin/sh\nexit 0\n' > "$_d/dev/data/local/tmp/evil_mtmp/resetprop"
	printf '#!/bin/sh\nexit 0\n' > "$_d/mock_bin/resetprop"
	chmod 0755 "$_d/dev/data/local/tmp/evil_mtmp/resetprop" "$_d/mock_bin/resetprop"
	cat > "$_d/mock_bin/magisk" <<-'EOF'
	#!/bin/sh
	echo RAN > "$MOCK_DEV/untrusted_magisk_ran"
	echo "$MOCK_DEV/dev/data/local/tmp/evil_mtmp"
	EOF
	chmod 0755 "$_d/mock_bin/magisk"
	rc=0; run_verify "$_d" -o "$_d/rep_untrust" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "untrusted magisk and unlocked-PATH resetprop rejected"
	assert_file_contains "$_d/rep_untrust/summary.txt" 'FAIL.*resetprop not found'
	if [ -e "$_d/untrusted_magisk_ran" ]; then
		echo "    SECURITY FAILURE: untrusted magisk on PATH was executed as root!" >&2
		exit 1
	fi

	# KernelSU manager bin dir (/data/adb/ksu/bin/resetprop) passes + kptr_restrict=2 synthetic VA fallback!
	mkdir -p "$_d/dev/data/adb/ksu/bin"
	printf '#!/bin/sh\nexit 0\n' > "$_d/dev/data/adb/ksu/bin/resetprop"
	chmod 0755 "$_d/dev/data/adb/ksu/bin/resetprop"
	printf '0x0000000000000000\n' > "$_d/dev/sys/module/amlogic_snd_codec_t9015/sections/.data"
	run_verify "$_d" -o "$_d/rep_ksu" preflight >/dev/null
	assert_file_contains "$_d/rep_ksu/summary.txt" 'PASS.*Root manager tools available (busybox + resetprop)'
	assert_file_contains "$_d/rep_ksu/summary.txt" 'PASS.*64-bit kernel VA validated (synthetic base)'
	assert_file_contains "$_d/rep_ksu/summary.txt" 'FAIL=0 WARN=0 SKIP=0'
}

test_preflight_failures_nonroot_selinux_and_patcher_errors() {
	_d=$(make_mock_device)
	printf 'none\n' > "$_d/root_mode"
	printf 'unknown_box\n' > "$_d/prop.device"
	python3 "$GEN_FIXTURES" hal "$_d/dev$DEFAULT_AUDIO_HAL" --no-truehd-prop
	python3 "$GEN_FIXTURES" amladecs "$_d/dev$DEFAULT_AMLADECS" --empty

	rc=0
	MOCK_ENFORCE_SELINUX=0 MOCK_BAD_TVSETTINGS=1 MOCK_BAD_AML_CFG=1 \
		run_verify "$_d" -o "$_d/rep_fail" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "preflight fails on unsupported platform/HAL/config"
	assert_file_contains "$_d/rep_fail/summary.txt" 'SKIP.*Upstream module conflict'
	assert_file_contains "$_d/rep_fail/summary.txt" 'FAIL.*Unsupported platform: device=unknown_box'
	assert_file_contains "$_d/rep_fail/summary.txt" 'FAIL.*Audio HAL lacks TrueHD passthrough switch (exit 4)'
	assert_file_contains "$_d/rep_fail/summary.txt" 'WARN.*not compatible with patch-amladecs'
	assert_file_contains "$_d/rep_fail/summary.txt" 'WARN.*TvSettingsTwoPanel\.apk SHA-256 differs'
	assert_file_contains "$_d/rep_fail/summary.txt" 'FAIL.*Audio HAL config mismatch'

	# Non-root with SELinux enforcing: /sys/class/amhdmitx denied -> EDID MUST warn even though /proc/asound/cards succeeded!
	_d_se=$(make_mock_device)
	printf 'none\n' > "$_d_se/root_mode"
	rc=0; run_verify "$_d_se" -o "$_d_se/rep_se" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "SELinux-enforced non-root preflight fails on unreadable vendor files"
	assert_file_contains "$_d_se/rep_se/summary.txt" 'WARN.*HDMI TX EDID nodes were empty or unreadable'

	# Upstream conflict under su_0
	_d2=$(make_mock_device)
	printf 'su_0\n' > "$_d2/root_mode"
	mkdir -p "$_d2/dev/data/adb/modules/$UPSTREAM_MOD_ID"
	rc=0; run_verify "$_d2" -o "$_d2/rep_conf" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "upstream conflict fails preflight"
	assert_file_contains "$_d2/rep_conf/summary.txt" "FAIL.*Conflicting upstream module active"

	# dry_run_patch_elf exit-code propagation: patch-amladecs exec crash (rc=127) MUST escalate to FAIL (not WARN)
	# and report real rc=127 (not rc=0)!
	_d3=$(make_mock_device)
	rc=0; MOCK_PATCH_FAIL_SPEC="patch-amladecs:127" run_verify "$_d3" -o "$_d3/rep_pcrash" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "patch-amladecs crash rc=127 fails preflight"
	assert_file_contains "$_d3/rep_pcrash/summary.txt" 'FAIL.*elf_patcher patch-amladecs dry-run failed (rc=127)'

	# patch-hal write error (rc=5) reports real rc=5 (not rc=0)
	rc=0; MOCK_PATCH_FAIL_SPEC="patch-hal:5" run_verify "$_d3" -o "$_d3/rep_pwrite" preflight >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "patch-hal rc=5 fails preflight"
	assert_file_contains "$_d3/rep_pwrite/summary.txt" 'FAIL.*elf_patcher patch-hal dry-run failed (rc=5)'
}

test_pull_blobs_serial_and_selinux_warnings() {
	_d=$(make_patched_postflash_device)
	printf 'su_0\n' > "$_d/root_mode"

	# 1. Neither -s nor ANDROID_SERIAL set -> must NOT export empty ANDROID_SERIAL=""!
	(
		unset ANDROID_SERIAL
		run_verify "$_d" -o "$_d/rep_noser" --pull-blobs preflight >/dev/null
	)
	assert_file_contains "$_d/rep_noser/summary.txt" 'PASS.*Pulled device binaries'
	assert_exists "$_d/rep_noser/blobs/device_info.txt"

	# 2. SELinux EACCES on non-root adbd pull -> must WARN (NOT false PASS!)
	(
		unset ANDROID_SERIAL
		MOCK_ENFORCE_PULL_SELINUX=1 run_verify "$_d" -o "$_d/rep_pull_warn" --pull-blobs preflight >/dev/null
	)
	assert_file_contains "$_d/rep_pull_warn/summary.txt" 'WARN.*could not pull some binaries'
}

test_postflash_all_symlink_busybox_nonutf8_kptrs_and_real_compat() {
	_d=$(make_patched_postflash_device)
	printf 'su_0\n' > "$_d/root_mode"

	# Symlinked busybox (matching KSU/APatch/Magisk setups)
	mv "$_d/dev/data/adb/magisk/busybox" "$_d/dev/data/adb/magisk/busybox.real"
	ln -s "$_d/dev/data/adb/magisk/busybox.real" "$_d/dev/data/adb/magisk/busybox"

	# Adjacent unprefixed kptrs, _-delimited kptrs, AND raw non-UTF-8 byte (\377) in real dmesg!
	printf 't9015rate: 0xffffffc001000000 ffffffc001000048_end ffffffc001000050 \377 ok\n' > "$_d/dmesg"

	ANDROID_SERIAL="ENVSER99" run_verify "$_d" -o "$_d/rep_all" --pull-blobs all >/dev/null
	assert_file_contains "$_d/adb_serials.log" '^ENVSER99$'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Root access verified (mode=su_0)'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Effective audio HAL in PID 1 mntns verified patched'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Effective audio policy structurally valid'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*DTS-HD MA HBR pair active'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*DroidAudio mode=3 (Passthrough) and HAL digital_audio_mode=BYPASS'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Audio HAL watcher alive (pid=4242, boot_id & start_time match)'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Read-only module compat_check passed'
	assert_file_contains "$_d/rep_all/summary.txt" 'PASS.*Pulled device binaries'
	assert_file_contains "$_d/rep_all/summary.txt" 'FAIL=0 WARN=0 SKIP=0'

	assert_file_contains "$_d/rep_all/dmesg_t9015.txt" '<redacted> <redacted>_end <redacted>'
	assert_file_not_contains "$_d/rep_all/dmesg_t9015.txt" 'ffffffc0'
	assert_file_contains "$_d/rep_all/apply.log" '<redacted>'
	assert_file_not_contains "$_d/rep_all/apply.log" 'ffffffc0'

	# Reused -o dir containing stale edid_info.txt still refreshes EDID on standalone postflash!
	mkdir -p "$_d/rep_reuse"
	printf 'STALE_EDID\n' > "$_d/rep_reuse/edid_info.txt"
	run_verify "$_d" -o "$_d/rep_reuse" postflash >/dev/null
	assert_file_contains "$_d/rep_reuse/edid_info.txt" 'Dolby_TrueHD'
	assert_file_not_contains "$_d/rep_reuse/edid_info.txt" 'STALE_EDID'

	# Real module/common/compat.sh + constants.sh integration check (verifies moved DROIDAUDIO, STATE_SUBDIR, sed patterns)
	_out=$(MODDIR="$REPO_ROOT/module" sh -c '
		. "$MODDIR/common/constants.sh"
		printf "%s|%s|%s|%s\n" "$MOD_ID" "$DEFAULT_STATE_DIR" "$DROIDAUDIO_CALL_GET" "$DROIDAUDIO_CALL_SET"
	')
	assert_eq "$_out" "onn_lossless_passthrough|/data/adb/onn_lossless|22|21" "real constants.sh exports shared values"
}

test_postflash_dts_core_fallback_and_unreadable_mounts() {
	_d=$(make_patched_postflash_device)
	python3 "$GEN_FIXTURES" amladecs "$_d/dev$DEFAULT_AMLADECS" --empty
	printf 'none /system ext4 ro 0 0\n' > "$_d/dev/proc/1/mounts"

	run_verify "$_d" -o "$_d/rep_dts_fb" postflash >/dev/null
	assert_file_contains "$_d/rep_dts_fb/summary.txt" 'WARN.*DTS-HD MA HBR pair inactive (DTS Core fallback; libamladecs=err:1, both unmounted)'
	assert_file_contains "$_d/rep_dts_fb/summary.txt" 'FAIL=0 WARN=1 SKIP=0'

	# Empty /proc/1/mounts while libamladecs=err:1 MUST fail closed (NOT false WARN "both unmounted"!)
	: > "$_d/dev/proc/1/mounts"
	rc=0; run_verify "$_d" -o "$_d/rep_nomounts" postflash >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "unreadable mounts fails postflash"
	assert_file_contains "$_d/rep_nomounts/summary.txt" 'FAIL.*DTS-HD MA mount status could not be verified'
}

test_postflash_readonly_legacy_compat_watcher_and_buried_logcat() {
	_d=$(make_patched_postflash_device)

	touch "$_d/dev$MOD_PATH/hal/audio.primary.amlogic.patched.so"
	touch "$_d/dev$DEFAULT_STATE_DIR/apply.pending" "$_d/dev$DEFAULT_STATE_DIR/failed_fingerprint"
	printf 'AUTO\n' > "$_d/hal_mode.state"
	# 2-field watcher.pid (missing start_time) MUST fail with BAD_START!
	printf 'boot-1234 4242\n' > "$_d/dev$DEFAULT_STATE_DIR/watcher.pid"
	# Fatal crash BEFORE 300 chatty audioserver INFO lines (would be evicted by tail -n 250!)
	{
		printf '01-01 00:00:05 F libc    : Fatal signal 11 (SIGSEGV), code 1, fault addr 0x0 in tid 512 (android.hardwar)\n'
		_i=0
		while [ "$_i" -lt 300 ]; do
			printf '01-01 00:01:00 I audioserver: normal heartbeat line %d\n' "$_i"
			_i=$((_i + 1))
		done
	} > "$_d/logcat"

	rc=0
	MOCK_COMPAT_FAIL=1 run_verify "$_d" -o "$_d/rep_bad" postflash >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "postflash fails on unhealthy state"
	assert_file_contains "$_d/rep_bad/summary.txt" 'FAIL.*Legacy pre-patched HAL blob still present'
	assert_file_contains "$_d/rep_bad/summary.txt" 'PASS.*Effective audio HAL in PID 1 mntns verified patched'
	assert_file_contains "$_d/rep_bad/summary.txt" 'FAIL.*Read-only module compat_check failed'
	assert_file_contains "$_d/rep_bad/summary.txt" 'FAIL.*Abnormal state files present.*pending.*failed_fp'
	assert_file_contains "$_d/rep_bad/summary.txt" "FAIL.*HAL digital_audio_mode='AUTO'"
	assert_file_contains "$_d/rep_bad/summary.txt" 'FAIL.*Audio HAL watcher check failed (BAD_START)'
	assert_file_contains "$_d/rep_bad/summary.txt" 'FAIL.*Fatal crash detected in audio services'
	assert_file_contains "$_d/rep_bad/logcat_crashes.txt" 'Fatal signal 11'

	# Strictly read-only invariant
	assert_exists "$_d/dev$DEFAULT_STATE_DIR/failed_fingerprint"
	assert_eq "$(cat "$_d/hal_mode.state")" "AUTO" "postflash did not mutate HAL mode"

	# Logcat failure fails closed
	rc=0; MOCK_LOGCAT_FAIL=1 run_verify "$_d" -o "$_d/rep_lc_fail" postflash >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "logcat failure fails postflash"
	assert_file_contains "$_d/rep_lc_fail/summary.txt" 'FAIL.*Could not capture logcat'
}

test_postflash_symlink_module_bin_and_common_rejected() {
	_d=$(make_patched_postflash_device)
	printf '#!/bin/sh\necho EXECUTED > "%s/symlink_ran"\nexit 0\n' "$_d" > "$_d/evil_patcher"
	chmod 0755 "$_d/evil_patcher"
	rm -f "$_d/dev$MOD_PATH/bin/elf_patcher"
	ln -s "$_d/evil_patcher" "$_d/dev$MOD_PATH/bin/elf_patcher"
	mkdir -p "$_d/evil_common"
	printf 'echo SOURCED > "%s/symlink_common_ran"\n' "$_d" > "$_d/evil_common/compat.sh"
	printf 'MOD_ID=%s\n' "$MOD_ID" > "$_d/evil_common/constants.sh"
	rm -rf "$_d/dev$MOD_PATH/common"
	ln -s "$_d/evil_common" "$_d/dev$MOD_PATH/common"

	rc=0; run_verify "$_d" -o "$_d/rep_sym" postflash >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "symlink elf_patcher & common dir fail postflash"
	assert_file_contains "$_d/rep_sym/summary.txt" 'FAIL.*bin/elf_patcher missing, symlink, or not executable'
	assert_file_contains "$_d/rep_sym/summary.txt" 'FAIL.*Module common library missing or symlink'
	if [ -e "$_d/symlink_ran" ] || [ -e "$_d/symlink_common_ran" ]; then
		echo "    SECURITY FAILURE: symlinked elf_patcher or common/compat.sh was executed!" >&2
		exit 1
	fi
}

test_recovery_mode3_watcher_settle_and_bypass_restore() {
	# Realistic starting state: mode=3, HAL=BYPASS, live watcher 4242, async stop (2 polls) + 1 unsettled poll!
	_d=$(make_patched_postflash_device)
	MOCK_ASYNC_STOP_POLLS=2 MOCK_SETTLE_POLLS=1 \
		run_verify "$_d" -o "$_d/rep_rec3" --confirm-mutate recovery >/dev/null
	assert_file_contains "$_d/rep_rec3/summary.txt" 'PASS.*Recorded original audio state (DroidAudio=3, HAL=BYPASS'
	assert_file_contains "$_d/rep_rec3/summary.txt" 'PASS.*action\.sh exited 0 and respected user Automatic (1) mode'
	assert_file_contains "$_d/rep_rec3/summary.txt" 'PASS.*Post-HAL-restart recovery verified (before=AUTO -> after=BYPASS)'
	assert_file_contains "$_d/rep_rec3/summary.txt" 'PASS.*Verified original audio state restored (DroidAudio=3, HAL=BYPASS)'
	assert_file_contains "$_d/rep_rec3/summary.txt" 'FAIL=0 WARN=0 SKIP=0'
	assert_eq "$(cat "$_d/mode.state")" "3" "original mode 3 restored"
	assert_eq "$(cat "$_d/hal_mode.state")" "BYPASS" "original HAL BYPASS restored"
	assert_eq "$(cat "$_d/svc.vendor.audio-hal.pid")" "1002" "vendor.audio-hal PID incremented"
	assert_file_contains "$_d/watcher_killed.log" '^4242$'
	assert_file_contains "$_d/watcher_restarted.log" '^--watch 1002$'
	assert_exists "$_d/dev/proc/4243/stat"
}

test_recovery_action_failures_and_bypass_toggle_restore() {
	# 1. Real action.sh exit-0 failure to recover BYPASS (MOCK_ACTION_NO_RECOVER=1) from mode=3/BYPASS:
	#    Step 2 FAILS, and Step 3 MUST perform 1 -> 3 toggle to restore HAL=BYPASS!
	_d=$(make_patched_postflash_device)
	rc=0
	MOCK_ACTION_NO_RECOVER=1 run_verify "$_d" -o "$_d/rep_norec" --confirm-mutate recovery >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "unrecovered BYPASS fails recovery"
	assert_file_contains "$_d/rep_norec/summary.txt" 'FAIL.*HAL did not reach BYPASS via action\.sh'
	assert_file_contains "$_d/rep_norec/summary.txt" 'PASS.*Verified original audio state restored (DroidAudio=3, HAL=BYPASS)'
	assert_eq "$(cat "$_d/mode.state")" "3" "mode 3 restored"
	assert_eq "$(cat "$_d/hal_mode.state")" "BYPASS" "HAL BYPASS restored via 1->3 toggle despite action.sh failure"
	assert_file_contains "$_d/watcher_restarted.log" '^--watch 1002$'

	# 2. Real action.sh exit-0 Auto-mode clobber (MOCK_ACTION_CLOBBER_AUTO=1) from mode=2 -> Step 1 FAILS and restores mode=2!
	_d2=$(make_patched_postflash_device)
	set_manual_mode "$_d2"
	rc=0
	MOCK_ACTION_CLOBBER_AUTO=1 run_verify "$_d2" -o "$_d2/rep_clobber" --confirm-mutate recovery >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "Auto-mode clobber fails recovery"
	assert_file_contains "$_d2/rep_clobber/summary.txt" 'FAIL.*action\.sh failed or clobbered Automatic mode (rc=0, mode=3)'
	assert_eq "$(cat "$_d2/mode.state")" "2" "original mode 2 restored after Auto-mode clobber"
}

test_recovery_early_return_restores_before_pull_blobs_and_summary() {
	# 1. Early return in Step 2 (set_device_digital_mode 3 fails) restores mode=2 BEFORE == Summary ==
	_d=$(make_patched_postflash_device)
	set_manual_mode "$_d"
	rc=0
	MOCK_SET_MODE_FAIL_VAL=3 run_verify "$_d" -o "$_d/rep_early" --confirm-mutate recovery >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "failed mode=3 switch fails recovery"
	assert_file_contains "$_d/rep_early/summary.txt" 'FAIL.*Failed to set DroidAudio mode to 3'
	assert_file_contains "$_d/rep_early/summary.txt" 'PASS.*Verified original audio state restored (DroidAudio=2'
	assert_eq "$(cat "$_d/mode.state")" "2" "original mode 2 restored before exit"

	# 2. HAL start timeout + --pull-blobs from mode=3/BYPASS:
	#    finish_recovery_restore MUST bring HAL up and restore mode=3/BYPASS BEFORE --pull-blobs and BEFORE == Summary ==!
	_d2=$(make_patched_postflash_device)
	rc=0
	MOCK_START_FAIL_ONCE=1 run_verify "$_d2" -o "$_d2/rep_start_to" --pull-blobs --confirm-mutate recovery >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "HAL start timeout fails recovery"
	assert_file_contains "$_d2/rep_start_to/summary.txt" 'FAIL.*vendor\.audio-hal did not restart cleanly (START_TIMEOUT)'
	assert_file_contains "$_d2/rep_start_to/summary.txt" 'PASS.*Verified original audio state restored (DroidAudio=3, HAL=BYPASS)'
	# Blobs captured AFTER restore must show HAL back in BYPASS (not AUTO/stopped)!
	assert_file_contains "$_d2/rep_start_to/blobs/dumpsys_audio_flinger.txt" 'digital_audio_mode: BYPASS'
	# Final line of summary.txt must be the Summary totals line (no post-Summary lines appended by cleanup!)
	_last_line=$(tail -n 1 "$_d2/rep_start_to/summary.txt")
	case "$_last_line" in
	PASS=*FAIL=*WARN=*SKIP=*) ;;
	*) echo "    BUG: unexpected lines appended after Summary: $_last_line" >&2; exit 1 ;;
	esac
	assert_eq "$(cat "$_d2/svc.vendor.audio-hal")" "running" "HAL running after teardown"
	assert_eq "$(cat "$_d2/hal_mode.state")" "BYPASS" "HAL BYPASS restored"
	assert_file_contains "$_d2/watcher_restarted.log" '^--watch 1002$'
}

test_recovery_user_build_pid_fallback_empty_pid_and_stuck_watcher() {
	# 1. Android 14 user build where init.svc_debug_pid.vendor.audio-hal is empty -> service_pid fallback resolves 1002!
	_d=$(make_patched_postflash_device)
	set_manual_mode "$_d"
	MOCK_NO_DEBUG_PID=1 run_verify "$_d" -o "$_d/rep_nopidprop" --confirm-mutate recovery >/dev/null
	assert_file_contains "$_d/watcher_restarted.log" '^--watch 1002$'
	assert_exists "$_d/dev$DEFAULT_STATE_DIR/watcher.pid"

	# 2. Completely unavailable HAL PID on non-Passthrough mode=2 -> MUST skip --watch "" with WARN before Summary!
	_d2=$(make_patched_postflash_device)
	set_manual_mode "$_d2"
	MOCK_NO_HAL_PID=1 run_verify "$_d2" -o "$_d2/rep_nohalpid" --confirm-mutate recovery >/dev/null
	assert_file_contains "$_d2/rep_nohalpid/summary.txt" 'WARN.*Skipped restarting watcher: vendor\.audio-hal PID unavailable'
	assert_file_contains "$_d2/rep_nohalpid/summary.txt" 'FAIL=0 WARN=1 SKIP=0'
	if [ -e "$_d2/watcher_restarted.log" ]; then
		echo "    BUG: watcher was restarted with empty PID for non-Passthrough mode=2!" >&2
		exit 1
	fi

	# 3. Stuck watcher refusing to stop -> recovery fails closed without mutating HAL!
	_d3=$(make_patched_postflash_device)
	rc=0
	MOCK_WATCHER_STUCK=1 run_verify "$_d3" -o "$_d3/rep_stuck" --confirm-mutate recovery >/dev/null 2>&1 || rc=$?
	assert_eq "$rc" "1" "stuck watcher fails recovery closed"
	assert_file_contains "$_d3/rep_stuck/summary.txt" 'FAIL.*Could not stop running audio HAL watcher before recovery (STOP_FAILED)'
	assert_eq "$(cat "$_d3/svc.vendor.audio-hal.pid")" "1001" "HAL was not restarted while stuck watcher ran"
}

run_test() {
	_name="$1"
	set +e
	( set -eu; "$_name" )
	_rc=$?
	set -e
	if [ "$_rc" -eq 0 ]; then
		printf '  PASS  %s\n' "$_name"
		PASS=$((PASS + 1))
	else
		printf '  FAIL  %s: exit %d\n' "$_name" "$_rc" >&2
		FAIL=$((FAIL + 1))
	fi
}

printf 'Running on-device verification script tests...\n'
run_test test_cli_options_and_adb_connection
run_test test_host_symlink_and_remote_staging_security
run_test test_preflight_su_c_and_direct_root_cleanup
run_test test_preflight_resetprop_trust_and_kptr_synthetic_va
run_test test_preflight_failures_nonroot_selinux_and_patcher_errors
run_test test_pull_blobs_serial_and_selinux_warnings
run_test test_postflash_all_symlink_busybox_nonutf8_kptrs_and_real_compat
run_test test_postflash_dts_core_fallback_and_unreadable_mounts
run_test test_postflash_readonly_legacy_compat_watcher_and_buried_logcat
run_test test_postflash_symlink_module_bin_and_common_rejected
run_test test_recovery_mode3_watcher_settle_and_bypass_restore
run_test test_recovery_action_failures_and_bypass_toggle_restore
run_test test_recovery_early_return_restores_before_pull_blobs_and_summary
run_test test_recovery_user_build_pid_fallback_empty_pid_and_stuck_watcher

printf 'Results: %d/%d verify_on_device tests passed.\n' "$PASS" "$((PASS + FAIL))"
[ "$FAIL" -eq 0 ]
