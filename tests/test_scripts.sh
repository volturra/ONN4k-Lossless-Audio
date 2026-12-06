#!/bin/sh
# Host unit & integration tests for module shell scripts and on-device ELF patcher integration
# (constants.sh, compat.sh, dtshd.sh, apply.sh, service.sh, customize.sh, uninstall.sh, action.sh,
# tools/pull_device_info.sh). Runs completely in an isolated temp sandbox.
set -eu

if [ "$(id -u)" -eq 0 ]; then
	echo "ERROR: do not run host unit tests as uid 0 (production lockdown disables test overrides)" >&2
	exit 1
fi

REPO_ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
MOD_SRC="$REPO_ROOT/module"
REAL_UNAME=$(command -v uname)
REAL_SHA256SUM=$(command -v sha256sum)
BOOT_ID="11111111-2222-3333-4444-555555555555"

# Source side-effect-free production constants directly (single source of truth).
# shellcheck source=../module/common/constants.sh
. "$MOD_SRC/common/constants.sh"
FIRST_PLATFORM=$(printf '%s\n' "$SUPPORTED_PLATFORMS" | grep '|' | head -n 1)
STOCK_DEVICE=$(printf '%s\n' "$FIRST_PLATFORM" | cut -d'|' -f1)
STOCK_KERNEL=$(printf '%s\n' "$FIRST_PLATFORM" | cut -d'|' -f2)

SUITE_TMP=$(mktemp -d)
cleanup_suite_tmp() { rm -rf "$SUITE_TMP"; }
trap cleanup_suite_tmp EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
HOST_PATCHER="$SUITE_TMP/elf_patcher"
GEN_FIXTURES="$REPO_ROOT/tests/gen_fixtures.py"
"$REPO_ROOT/src/patcher/build.sh" --host "$HOST_PATCHER"
python3 "$GEN_FIXTURES" hal "$SUITE_TMP/stock_hal.so"
python3 "$GEN_FIXTURES" amladecs "$SUITE_TMP/stock_amladecs.so"
python3 "$GEN_FIXTURES" ko "$SUITE_TMP/stock_t9015.ko"

TESTS_RUN=0
TESTS_FAILED=0

pass() { printf '  PASS  %s\n' "$1"; }
fail_msg() { printf '  FAIL  %s: %s\n' "$1" "$2" >&2; TESTS_FAILED=$((TESTS_FAILED + 1)); }

# Centralized per-test cleanup manifest (persisted to a temp file so register_dir works even
# when called inside command-substitution subshells like d=$(make_env)).
_CLEANUP_MANIFEST=""

register_dir() { [ -n "$_CLEANUP_MANIFEST" ] && printf 'dir %s\n' "$1" >> "$_CLEANUP_MANIFEST"; }
register_pid() { [ -n "$_CLEANUP_MANIFEST" ] && printf 'pid %s\n' "$1" >> "$_CLEANUP_MANIFEST"; }
register_unblock_dir() { [ -n "$_CLEANUP_MANIFEST" ] && printf 'unblock %s\n' "$1" >> "$_CLEANUP_MANIFEST"; }

run_cleanups() {
	if [ -z "$_CLEANUP_MANIFEST" ] || [ ! -f "$_CLEANUP_MANIFEST" ]; then
		return 0
	fi
	while IFS=' ' read -r _kind _val; do
		if [ "$_kind" != "unblock" ] || [ ! -d "$_val" ]; then
			continue
		fi
		printf '1\n' > "$_val/boot_completed.state" 2>/dev/null || true
		printf '0\n' > "$_val/droidaudio_down" 2>/dev/null || true
	done < "$_CLEANUP_MANIFEST"
	while IFS=' ' read -r _kind _val; do
		if [ "$_kind" = "dir" ] && [ -f "$_val/adb/onn_lossless/watcher.pid" ]; then
			_wp=$(awk '{print $2}' "$_val/adb/onn_lossless/watcher.pid" 2>/dev/null || true)
			if [ -n "$_wp" ]; then kill "$_wp" 2>/dev/null || true; fi
		elif [ "$_kind" = "pid" ]; then
			kill "$_val" 2>/dev/null || true
		fi
	done < "$_CLEANUP_MANIFEST"
	while IFS=' ' read -r _kind _val; do
		if [ "$_kind" = "dir" ] && [ -d "$_val" ]; then
			rm -rf "$_val"
		fi
	done < "$_CLEANUP_MANIFEST"
	rm -f "$_CLEANUP_MANIFEST"
}

assert_eq() {
	if [ "$1" != "$2" ]; then
		printf '    ASSERT_EQ failed (%s): expected [%s], got [%s]\n' "${3:-value}" "$2" "$1" >&2
		return 1
	fi
}

assert_exists() {
	if [ ! -e "$1" ]; then
		printf '    ASSERT_EXISTS failed: %s does not exist\n' "$1" >&2
		return 1
	fi
}

assert_not_exists() {
	if [ -e "$1" ]; then
		printf '    ASSERT_NOT_EXISTS failed: %s unexpectedly exists\n' "$1" >&2
		return 1
	fi
}

assert_file_contains() {
	if ! grep -q -- "$2" "$1" 2>/dev/null; then
		printf '    ASSERT_CONTAINS failed: [%s] not found in %s\n' "$2" "$1" >&2
		return 1
	fi
}

assert_file_not_contains() {
	if grep -q -- "$2" "$1" 2>/dev/null; then
		printf '    ASSERT_NOT_CONTAINS failed: [%s] unexpectedly found in %s\n' "$2" "$1" >&2
		return 1
	fi
}

assert_cmd_fails() {
	if "$@" 2>/dev/null; then
		printf '    ASSERT_FAILS failed: command unexpectedly succeeded: %s\n' "$*" >&2
		return 1
	fi
}

wait_until() {
	max_tries="$1"
	shift
	i=0
	while [ "$i" -lt "$max_tries" ]; do
		"$@" && return 0
		sleep 1
		i=$((i + 1))
	done
	printf '    WAIT_UNTIL timed out after %ss: %s\n' "$max_tries" "$*" >&2
	return 1
}

# Run each test in its own subshell with set -eu active and manifest-backed EXIT cleanup.
run_test() {
	name="$1"
	TESTS_RUN=$((TESTS_RUN + 1))
	set +e
	(
		set -eu
		_CLEANUP_MANIFEST=$(mktemp)
		trap run_cleanups EXIT
		"$name"
	)
	rc=$?
	set -e
	if [ "$rc" -eq 0 ]; then
		pass "$name"
	else
		fail_msg "$name" "exit $rc"
	fi
}

make_mock_files() {
	d="$1"
	mkdir -p "$d/bin" "$d/proc/1" "$d/proc/sys/kernel/random" "$d/proc/asound" \
		"$d/sys/module/amlogic_snd_codec_t9015/sections" \
		"$d/adb/magisk" "$d/adb/modules" "$d/adb/modules_update" "$d/adb/onn_lossless" \
		"$d/vendor/lib/hw" "$d/vendor/lib/modules" "$d/vendor/etc" \
		"$d/odm/lib" "$d/odm/etc" "$d/system_ext/priv-app/TvSettingsTwoPanel" \
		"$d/mod/bin" "$d/mod/common" "$d/mod/hal" "$d/mod/kernel"

	cp "$MOD_SRC/module.prop" "$d/mod/module.prop"
	cp "$MOD_SRC/service.sh" "$MOD_SRC/action.sh" "$MOD_SRC/customize.sh" "$MOD_SRC/uninstall.sh" "$d/mod/"
	cp "$MOD_SRC/common/constants.sh" "$MOD_SRC/common/compat.sh" "$MOD_SRC/common/apply.sh" "$MOD_SRC/common/dtshd.sh" "$d/mod/common/"
	cp "$MOD_SRC/hal/libHwAudio_dtshd.so" "$d/mod/hal/libHwAudio_dtshd.so"
	cp "$HOST_PATCHER" "$d/mod/bin/elf_patcher"
	chmod 0755 "$d/mod/bin/elf_patcher"
	touch "$d/mod/kernel/t9015rate.ko"
	cp "$SUITE_TMP/stock_t9015.ko" "$d/vendor/lib/modules/amlogic-snd-codec-t9015.ko"

	printf '2\n' > "$d/proc/sys/kernel/kptr_restrict"
	printf '%s\n' "$BOOT_ID" > "$d/proc/sys/kernel/random/boot_id"
	printf '0xffffffc001000000\n' > "$d/sys/module/amlogic_snd_codec_t9015/sections/.data"
	printf ' 0 [AMLAUGESOUND   ]: aml-augesound - AML-AUGESOUND\n' > "$d/proc/asound/cards"
	printf '123.45 456.78\n' > "$d/proc/uptime"
	: > "$d/proc/1/mounts"
	: > "$d/proc/modules"

	cp "$SUITE_TMP/stock_hal.so" "$d/vendor/lib/hw/audio.primary.amlogic.so"
	touch "$d/odm/lib/libHwAudio_dtshd.so" "$d/system_ext/priv-app/TvSettingsTwoPanel/TvSettingsTwoPanel.apk"
	cp "$SUITE_TMP/stock_amladecs.so" "$d/vendor/lib/libamladecs.so"

	# HDMI Out puts role="sink" before tagName="HDMI Out" to verify attribute-order independence
	cat > "$d/odm/etc/audio_policy_configuration.xml" <<-'EOF'
	<audioPolicyConfiguration>
	    <mixPorts>
	        <mixPort name="compress offload" role="source">
	        </mixPort>
	        <mixPort name="ms12 direct" role="source">
	        </mixPort>
	    </mixPorts>
	    <devicePorts>
	        <devicePort role="sink" type="AUDIO_DEVICE_OUT_HDMI" tagName="HDMI Out" />
	    </devicePorts>
	    <surroundSound>
	        <formats>
	            <format name="AUDIO_FORMAT_AC3" />
	        </formats>
	    </surroundSound>
	</audioPolicyConfiguration>
	EOF
	printf '{"HDMITX_Src_Select": 4, "STOCK_MARKER": 1}\n' > "$d/vendor/etc/aml_audio_config.json"

	: > "$d/events.log"
	printf '1\n' > "$d/boot_completed.state"
	printf '1\n' > "$d/mode.state"
	printf 'AUTO\n' > "$d/hal_mode.state"
	printf 'running\n' > "$d/svc.vendor.audio-hal"
	printf 'running\n' > "$d/svc.audioserver"
	printf 'running\n' > "$d/svc.droidaudio"
	printf '200\n' > "$d/pid.vendor.audio-hal"
	printf '300\n' > "$d/pid.audioserver"
	printf '0\n' > "$d/toggle_needed"
	printf '0\n' > "$d/droidaudio_down"
	printf '0\n' > "$d/bypass_fail_count"
	printf 'false\n' > "$d/prop.truehd"
	printf 'true\n' > "$d/prop.forceddp"
}

make_mock_bins() {
	d="$1"
	cat > "$d/adb/magisk/busybox" <<-'EOF'
	#!/bin/sh
	cmd="$1"; shift
	case "$cmd" in
	nsenter)
		while [ "$1" != "--" ]; do shift; done
		shift
		if [ "${MOCK_NSENTER_HIDE_MODPATH:-0}" = 1 ] && [ "$(basename -- "$1")" = "elf_patcher" ]; then
			exit 127
		fi
		if [ -n "${MOCK_ROOT_MNTNS_DIR:-}" ]; then
			if [ "$1" = "cat" ]; then
				base=$(basename -- "$2")
				if [ -f "$MOCK_ROOT_MNTNS_DIR/$base" ]; then exec cat "$MOCK_ROOT_MNTNS_DIR/$base"; fi
			elif [ "$(basename -- "$1")" = "elf_patcher" ] && [ $# -ge 3 ]; then
				base=$(basename -- "$3")
				if [ -f "$MOCK_ROOT_MNTNS_DIR/$base" ]; then
					_bin="$1"; _sub="$2"; shift 3
					exec "$_bin" "$_sub" "$MOCK_ROOT_MNTNS_DIR/$base" "$@"
				fi
			fi
		fi
		exec "$@"
		;;
	pgrep)
		[ "$(cat "$MOCK_DIR/svc.vendor.audio-hal" 2>/dev/null || true)" = "running" ] || exit 1
		if [ -f "$MOCK_DIR/pgrep.pid" ]; then cat "$MOCK_DIR/pgrep.pid"; else cat "$MOCK_DIR/pid.vendor.audio-hal"; fi
		;;
	*) exec "$cmd" "$@" ;;
	esac
	EOF
	chmod +x "$d/adb/magisk/busybox"

	cat > "$d/bin/uname" <<-EOF
	#!/bin/sh
	if [ "\${1:-}" = "-r" ]; then echo "$STOCK_KERNEL"; else exec "$REAL_UNAME" "\$@"; fi
	EOF

	cat > "$d/bin/sha256sum" <<-EOF
	#!/bin/sh
	case "\${1:-}" in
	*aml_audio_config.json)
		if [ -f "\$1" ] && grep -q STOCK_MARKER "\$1" 2>/dev/null; then
			printf '%s  %s\n' "$AML_CONFIG_STOCK_SHA256" "\$1"
			exit 0
		fi
		;;
	*TvSettingsTwoPanel.apk)
		if [ "\${MOCK_TVSETTINGS_MATCH:-0}" = 1 ]; then
			printf '%s  %s\n' "$TVSETTINGS_SHA256" "\$1"
			exit 0
		fi
		;;
	esac
	exec "$REAL_SHA256SUM" "\$@"
	EOF

	cat > "$d/bin/pidof" <<-'EOF'
	#!/bin/sh
	[ -f "$MOCK_DIR/pidof.$1" ] && cat "$MOCK_DIR/pidof.$1" && exit 0
	exit 1
	EOF

	cat > "$d/bin/service" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "check" ]; then echo "Service $2: found"; exit 0; fi
	[ "$(cat "$MOCK_DIR/droidaudio_down" 2>/dev/null || echo 0)" = "1" ] && exit 1
	if [ "$1" = "call" ] && [ "$3" = "22" ]; then
		if [ "${MOCK_PARCEL_ERROR:-0}" = 1 ]; then
			printf "Result: Parcel(fffffff8 00000000 00000003   '............')\n"
			exit 0
		fi
		m=$(cat "$MOCK_DIR/mode.state")
		if [ "${MOCK_MULTILINE_PARCEL:-0}" = 1 ]; then
			printf "Result: Parcel(\n  0x00000000: 00000000 %08x '........')\n" "$m"
		elif [ "${MOCK_TAB_PARCEL:-0}" = 1 ]; then
			printf "Result: Parcel(\t00000000 %08x   '........')\n" "$m"
		else
			printf "Result: Parcel(00000000 %08x   '........')\n" "$m"
		fi
		exit 0
	fi
	if [ "$1" = "call" ] && [ "$3" = "21" ]; then
		m="$5"
		echo "digital_mode_set $m" >> "$MOCK_DIR/events.log"
		printf '%s\n' "$m" > "$MOCK_DIR/mode.state"
		fail_left=$(cat "$MOCK_DIR/bypass_fail_count" 2>/dev/null || echo 0)
		need=$(cat "$MOCK_DIR/toggle_needed")
		if [ "$m" = "1" ]; then
			printf 'AUTO\n' > "$MOCK_DIR/hal_mode.state"
			printf '0\n' > "$MOCK_DIR/toggle_needed"
		elif [ "$m" = "3" ]; then
			if [ "$fail_left" -gt 0 ]; then
				printf '%d\n' $((fail_left - 1)) > "$MOCK_DIR/bypass_fail_count"
				printf 'AUTO\n' > "$MOCK_DIR/hal_mode.state"
			elif [ "$need" = "1" ]; then
				printf 'AUTO\n' > "$MOCK_DIR/hal_mode.state"
			else
				printf 'BYPASS\n' > "$MOCK_DIR/hal_mode.state"
			fi
		fi
		exit 0
	fi
	exit 1
	EOF

	cat > "$d/bin/dumpsys" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "media.audio_flinger" ]; then
		echo "  digital_audio_mode : $(cat "$MOCK_DIR/hal_mode.state")"
		exit 0
	fi
	if [ "$1" = "media.audio_policy" ]; then
		# Realistic Android 14 layout with lowercase `- output` headers, profile-less HDMI Out,
		# optional >140 KiB padding to test mksh E2BIG heredoc safety, real Device 5, Speaker, Route 1.
		cat <<-'POL'
		  - output 0:
		    Supported Devices:
		      - Device 1:
		        - tag name: HDMI Out
		  - output 1:
		    Profiles: AUDIO_FORMAT_OPUS
		  - Device 5:
		    Name: HDMI Out

		    Profiles: AUDIO_FORMAT_PCM_16_BIT AUDIO_FORMAT_AC3 AUDIO_FORMAT_DOLBY_TRUEHD AUDIO_FORMAT_DTS_HD
		  - Device 6:
		    Name: Speaker
		    Profiles: AUDIO_FORMAT_AAC_LC
		  - Route 1:
		    Sink: HDMI Out
		    Profiles: AUDIO_FORMAT_SBC
		POL
		if [ "${MOCK_LARGE_DUMPSYS:-0}" = 1 ]; then
			awk 'BEGIN { for (i = 0; i < 2000; i++) printf "  Event log %04d: %070d\n", i, 0 }'
		fi
		exit 0
	fi
	EOF

	cat > "$d/bin/stop" <<-'EOF'
	#!/bin/sh
	echo "stop $1" >> "$MOCK_DIR/events.log"
	printf 'stopped\n' > "$MOCK_DIR/svc.$1"
	printf '\n' > "$MOCK_DIR/pid.$1"
	EOF

	cat > "$d/bin/start" <<-'EOF'
	#!/bin/sh
	echo "start $1" >> "$MOCK_DIR/events.log"
	printf 'running\n' > "$MOCK_DIR/svc.$1"
	if [ "$1" = "vendor.audio-hal" ]; then printf '201\n' > "$MOCK_DIR/pid.$1"
	elif [ "$1" = "audioserver" ]; then printf '301\n' > "$MOCK_DIR/pid.$1"; fi
	EOF

	cat > "$d/bin/mount" <<-'EOF'
	#!/bin/sh
	[ "$1" = "--bind" ] || exit 1
	src="$2"
	dst="$3"
	echo "mount $dst" >> "$MOCK_DIR/events.log"
	if [ -n "${MOCK_FAIL_MOUNT_PAT:-}" ]; then
		case "$dst" in *"$MOCK_FAIL_MOUNT_PAT"*) exit 1 ;; esac
	fi
	real=$(readlink -f "$dst")
	bak="$MOCK_DIR/bind_orig/$(basename -- "$real")"
	mkdir -p "$MOCK_DIR/bind_orig"
	[ -f "$bak" ] || cp "$real" "$bak"
	cp "$src" "$real"
	printf 'none %s ext4 rw 0 0\n' "$real" >> "$MOCK_DIR/proc/1/mounts"
	EOF

	cat > "$d/bin/umount" <<-'EOF'
	#!/bin/sh
	lazy=""
	if [ "$1" = "-l" ]; then lazy=1; shift; fi
	dst="$1"
	echo "umount${lazy:+_l} $dst" >> "$MOCK_DIR/events.log"
	[ "${MOCK_UMOUNT_ALWAYS_FAIL:-0}" = 1 ] && exit 1
	[ -z "$lazy" ] && [ "${MOCK_UMOUNT_EBUSY:-0}" = 1 ] && exit 1
	real=$(readlink -f "$dst")
	bak="$MOCK_DIR/bind_orig/$(basename -- "$real")"
	if [ -f "$bak" ]; then
		mv -f "$bak" "$real"
	fi
	grep -vF " $real " "$MOCK_DIR/proc/1/mounts" > "$MOCK_DIR/proc/1/mounts.tmp" || true
	mv "$MOCK_DIR/proc/1/mounts.tmp" "$MOCK_DIR/proc/1/mounts"
	EOF

	cat > "$d/bin/insmod" <<-'EOF'
	#!/bin/sh
	echo "insmod $*" >> "$MOCK_DIR/events.log"
	if [ "${MOCK_INSMOD_FAIL:-0}" = 1 ]; then
		echo "insmod: layout at 0xffffffc001000000 failed" >&2
		exit 1
	fi
	printf 't9015rate 16384 0 - Live 0x0\n' >> "$MOCK_DIR/proc/modules"
	EOF

	cat > "$d/bin/dmesg" <<-'EOF'
	#!/bin/sh
	echo "t9015rate: layout at ffffffc001000000 does not match"
	EOF

	cat > "$d/bin/rmmod" <<-'EOF'
	#!/bin/sh
	echo "rmmod $1" >> "$MOCK_DIR/events.log"
	grep -v "^$1 " "$MOCK_DIR/proc/modules" > "$MOCK_DIR/proc/modules.tmp" || true
	mv "$MOCK_DIR/proc/modules.tmp" "$MOCK_DIR/proc/modules"
	EOF

	cat > "$d/bin/cmd" <<-'EOF'
	#!/bin/sh
	echo "cmd $*" >> "$MOCK_DIR/events.log"
	EOF

	cat > "$d/bin/am" <<-'EOF'
	#!/bin/sh
	echo "am $*" >> "$MOCK_DIR/events.log"
	EOF

	cat > "$d/bin/getprop" <<-EOF
	#!/bin/sh
	case "\$1" in
	ro.product.device) echo "$STOCK_DEVICE" ;;
	ro.boot.bootreason) echo "cold" ;;
	ro.build.fingerprint) echo "onn/$STOCK_DEVICE/14/TEST" ;;
	sys.boot_completed) cat "\$MOCK_DIR/boot_completed.state" ;;
	init.svc.vendor.audio-hal) cat "\$MOCK_DIR/svc.vendor.audio-hal" ;;
	init.svc.audioserver) cat "\$MOCK_DIR/svc.audioserver" ;;
	init.svc.droidaudio) cat "\$MOCK_DIR/svc.droidaudio" ;;
	init.svc_debug_pid.vendor.audio-hal)
		if [ -f "\$MOCK_DIR/hal_pid_seq" ] && [ -s "\$MOCK_DIR/hal_pid_seq" ]; then
			head -n 1 "\$MOCK_DIR/hal_pid_seq"
			tail -n +2 "\$MOCK_DIR/hal_pid_seq" > "\$MOCK_DIR/hal_pid_seq.tmp"
			mv "\$MOCK_DIR/hal_pid_seq.tmp" "\$MOCK_DIR/hal_pid_seq"
		else
			cat "\$MOCK_DIR/pid.vendor.audio-hal"
		fi
		;;
	init.svc_debug_pid.audioserver) cat "\$MOCK_DIR/pid.audioserver" ;;
	$FORCEDDP_PROP) cat "\$MOCK_DIR/prop.forceddp" ;;
	$TRUEHD_PROP) cat "\$MOCK_DIR/prop.truehd" ;;
	*) echo "" ;;
	esac
	EOF

	cat > "$d/bin/resetprop" <<-EOF
	#!/bin/sh
	echo "resetprop \$*" >> "\$MOCK_DIR/events.log"
	if [ "\$1" = "--delete" ]; then
		case "\$2" in
		$TRUEHD_PROP) : > "\$MOCK_DIR/prop.truehd" ;;
		$FORCEDDP_PROP) : > "\$MOCK_DIR/prop.forceddp" ;;
		esac
	else
		case "\$1" in
		$TRUEHD_PROP) printf '%s\n' "\$2" > "\$MOCK_DIR/prop.truehd" ;;
		$FORCEDDP_PROP) printf '%s\n' "\$2" > "\$MOCK_DIR/prop.forceddp" ;;
		esac
	fi
	EOF

	cat > "$d/bin/chcon" <<-'EOF'
	#!/bin/sh
	echo "chcon $*" >> "$MOCK_DIR/events.log"
	[ "${MOCK_CHCON_FAIL:-0}" = 1 ] && exit 1
	exit 0
	EOF

	chmod +x "$d/bin/"*
}

make_env() {
	d=$(mktemp -d)
	register_dir "$d"
	make_mock_files "$d"
	make_mock_bins "$d"
	printf '%s\n' "$d"
}

env_run() {
	d="$1"
	shift
	env \
		ONN_LOSSLESS_TEST_MODE=1 \
		MOCK_DIR="$d" \
		ADB_ROOT="$d/adb" \
		PROC_ROOT="$d/proc" \
		SYS_ROOT="$d/sys" \
		SYS_BIN="$d/bin" \
		STATE="$d/adb/onn_lossless" \
		MODDIR="$d/mod" \
		MODPATH="$d/mod" \
		T9015_KO="$d/vendor/lib/modules/amlogic-snd-codec-t9015.ko" \
		AUDIO_HAL="$d/vendor/lib/hw/audio.primary.amlogic.so" \
		AMLADECS="$d/vendor/lib/libamladecs.so" \
		DTS_LIB="$d/odm/lib/libHwAudio_dtshd.so" \
		POLICY="$d/odm/etc/audio_policy_configuration.xml" \
		AML_CONFIG="$d/vendor/etc/aml_audio_config.json" \
		TVSETTINGS_APK="$d/system_ext/priv-app/TvSettingsTwoPanel/TvSettingsTwoPanel.apk" \
		PATH="$d/bin:$PATH" \
		"$@"
}

run_apply_main() {
	d="$1"
	shift
	env_run "$d" "$@" sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/apply.sh"; apply_main'
}

run_customize() {
	d="$1"
	shift
	env_run "$d" "$@" sh -c '
		ui_print() { :; }
		abort() { echo "ABORT: $1"; exit 42; }
		set_perm_recursive() { [ -f "$MODPATH/bin/elf_patcher" ] && chmod 0644 "$MODPATH/bin/elf_patcher"; }
		set_perm() { [ -e "$1" ] && chmod "$4" "$1"; }
		. "$MODPATH/customize.sh"
	'
}

test_manager_tool_detection_and_security_guards() {
	d=$(make_env)

	mkdir -p "$d/adb/ksu/bin" "$d/adb/ap/bin"
	cp "$d/adb/magisk/busybox" "$d/adb/ksu/bin/busybox"
	cp "$d/adb/magisk/busybox" "$d/adb/ap/bin/busybox"
	cp "$d/bin/resetprop" "$d/adb/ksu/bin/resetprop"
	cp "$d/bin/resetprop" "$d/adb/ap/bin/resetprop"

	# KSU / APatch explicit manager env precedence
	res=$(env_run "$d" KSU=1 sh -c '. "$MODDIR/common/compat.sh"; printf "%s|%s\n" "$BB" "$RESETPROP"')
	assert_eq "$res" "$d/adb/ksu/bin/busybox|$d/adb/ksu/bin/resetprop" "KSU precedence"

	res=$(env_run "$d" APATCH=1 sh -c '. "$MODDIR/common/compat.sh"; printf "%s|%s\n" "$BB" "$RESETPROP"')
	assert_eq "$res" "$d/adb/ap/bin/busybox|$d/adb/ap/bin/resetprop" "APatch precedence"

	# Under Magisk (no KSU/APATCH env), active Magisk/system resetprop beats leftover KSU/APatch binaries
	res=$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; echo "$RESETPROP"')
	assert_eq "$res" "$d/bin/resetprop" "Magisk/system resetprop beats stale KSU/APatch"

	# Path-traversal rejection in _is_trusted_magisk_dir (blocks /dev/../tmp, /dev/a/b, /tmp)
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; _is_trusted_magisk_dir "/dev/../tmp"'
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; _is_trusted_magisk_dir "/dev/a/b"'
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; _is_trusted_magisk_dir "/tmp"'

	# _ONN_INSTALLER_MODE is unset immediately inside compat.sh so it cannot leak to child processes
	leaked=$(env_run "$d" _ONN_INSTALLER_MODE=1 sh -c '. "$MODDIR/common/compat.sh"; printf "%s" "${_ONN_INSTALLER_MODE:-}"')
	assert_eq "$leaked" "" "_ONN_INSTALLER_MODE unset after sourcing compat.sh"
}

test_kptr_restrict_atomic_write_and_log_rotation() {
	d=$(make_env)

	assert_eq "$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; t9015_data_base')" "0xffffffc001000000" "direct kptr read"
	assert_eq "$(cat "$d/proc/sys/kernel/kptr_restrict")" "2" "kptr_restrict unchanged"

	printf '0x0000000000000000\n' > "$d/sys/module/amlogic_snd_codec_t9015/sections/.data"
	: > "$d/proc/sys/kernel/kptr_restrict"
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; t9015_data_base >/dev/null'
	assert_eq "$(cat "$d/proc/sys/kernel/kptr_restrict")" "" "empty kptr_restrict not overwritten"

	printf '2\n' > "$d/proc/sys/kernel/kptr_restrict"
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; t9015_data_base >/dev/null'
	assert_eq "$(cat "$d/proc/sys/kernel/kptr_restrict")" "2" "kptr_restrict restored"

	printf 'original=keep\n' > "$d/keep.prop"
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; atomic_write_cmd "$MOCK_DIR/keep.prop" false'
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; atomic_write_cmd "$MOCK_DIR/keep.prop" true'
	assert_eq "$(cat "$d/keep.prop")" "original=keep" "atomic_write_cmd preserved target"

	awk 'BEGIN { for (i = 1; i <= 1500; i++) printf "line-%04d %050d\n", i, 0 }' > "$d/adb/onn_lossless/apply.log"
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; log "after-rotate"'
	assert_eq "$(wc -l < "$d/adb/onn_lossless/apply.log")" "301" "rotated log line count"
	assert_file_contains "$d/adb/onn_lossless/apply.log" "after-rotate"
}

test_digital_mode_parcel_parsing() {
	d=$(make_env)

	printf '3\n' > "$d/mode.state"
	assert_eq "$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; digital_mode_get')" "3" "single-line parcel"
	assert_eq "$(env_run "$d" MOCK_TAB_PARCEL=1 sh -c '. "$MODDIR/common/compat.sh"; digital_mode_get')" "3" "tab parcel"
	assert_eq "$(env_run "$d" MOCK_MULTILINE_PARCEL=1 sh -c '. "$MODDIR/common/compat.sh"; digital_mode_get')" "3" "multi-line parcel"
	assert_cmd_fails env_run "$d" MOCK_PARCEL_ERROR=1 sh -c '. "$MODDIR/common/compat.sh"; digital_mode_get >/dev/null 2>&1'
}

test_mounted_and_compat_check_cache() {
	d=$(make_env)

	printf 'none %s/vendor/lib/hw/audioXprimaryXamlogicXso ext4 rw 0 0\n' "$d" > "$d/proc/1/mounts"
	env_run "$d" sh -c '
		. "$MODDIR/common/compat.sh"
		if mounted "$AUDIO_HAL"; then exit 1; fi
		is_nonzero_hex_addr "0xffffffc001000000" || exit 1
		is_nonzero_hex_addr "0xffff800000000008" || exit 1
		if is_nonzero_hex_addr "0xffffffc001000004"; then exit 1; fi
		if is_nonzero_hex_addr "0x0000000000001000"; then exit 1; fi
		if is_nonzero_hex_addr "0x0001000000000000"; then exit 1; fi
		if is_nonzero_hex_addr "0xffff000000000000"; then exit 1; fi
		compat_check 1 || exit 1
		compat_check || exit 1
		rm -f "$AUDIO_HAL"
		compat_check || exit 1
	'

	# Patched HAL on disk is also accepted by compat_check
	d2=$(make_env)
	"$HOST_PATCHER" patch-hal "$d2/vendor/lib/hw/audio.primary.amlogic.so" "$d2/patched_hal.so"
	mv "$d2/patched_hal.so" "$d2/vendor/lib/hw/audio.primary.amlogic.so"
	env_run "$d2" sh -c '. "$MODDIR/common/compat.sh"; compat_check'

	# Broken HAL fails level-2 compat_check WITHOUT poisoning subsequent level-1 compat_check 1
	d3=$(make_env)
	python3 "$GEN_FIXTURES" hal "$d3/vendor/lib/hw/audio.primary.amlogic.so" --broken-p1
	env_run "$d3" sh -c '
		. "$MODDIR/common/compat.sh"
		if compat_check; then exit 1; fi
		compat_check 1 || exit 1
		if compat_check; then exit 1; fi
	'

	d4=$(make_env)
	python3 "$GEN_FIXTURES" hal "$d4/vendor/lib/hw/audio.primary.amlogic.so" --no-truehd-prop
	reason=$(env_run "$d4" sh -c '. "$MODDIR/common/compat.sh"; compat_check || echo "$COMPAT_REASON"')
	assert_eq "$reason" "audio HAL has no TrueHD passthrough switch" "missing TrueHD prop reason"

	# Symlink ELF_PATCHER rejected; exec error (rc=126) reported distinctly from layout mismatch
	d5=$(make_env)
	ln -s "$HOST_PATCHER" "$d5/sym_patcher"
	assert_cmd_fails env_run "$d5" ELF_PATCHER="$d5/sym_patcher" sh -c '. "$MODDIR/common/compat.sh"; compat_check'

	printf '#!/bin/sh\nexit 126\n' > "$d5/bad_exec"
	chmod 0755 "$d5/bad_exec"
	reason=$(env_run "$d5" ELF_PATCHER="$d5/bad_exec" sh -c '. "$MODDIR/common/compat.sh"; compat_check || echo "$COMPAT_REASON"')
	assert_eq "$reason" "ELF patcher failed to execute (exit 126)" "exec error distinction"
}

test_ensure_bypass_1_to_3_toggle() {
	d=$(make_env)

	printf '1\n' > "$d/toggle_needed"
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; ensure_bypass_mode'
	assert_eq "$(cat "$d/hal_mode.state")" "BYPASS" "HAL BYPASS after toggle"
	assert_file_contains "$d/events.log" '^digital_mode_set 1$'
	assert_eq "$(grep -c '^digital_mode_set 3$' "$d/events.log")" "2" "two mode-3 calls"
}

test_dtshd_standalone_clean_state_and_partial_mount() {
	d=$(make_env)

	# Use a shifted OTA offset in libamladecs.so to verify dynamic signature discovery
	python3 "$GEN_FIXTURES" amladecs "$d/vendor/lib/libamladecs.so" --patch-off 0x380

	# Remove $STATE completely to verify dtshd.sh truly works standalone without apply.sh!
	rm -rf "$d/adb/onn_lossless"
	printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d/vendor/lib/libamladecs.so")" > "$d/proc/1/mounts"
	env_run "$d" sh -c '
		. "$MODDIR/common/compat.sh"
		. "$MODDIR/common/dtshd.sh"
		apply_dtshd
		[ "$DTSHD_MOUNTED" = 1 ] || exit 1
		mounted "$AMLADECS" && mounted "$DTS_LIB" || exit 1
		apply_dtshd
		[ "$DTSHD_MOUNTED" = 1 ] || exit 1
	'
	assert_file_contains "$d/events.log" "^umount $d/vendor/lib/libamladecs.so$"
	assert_file_contains "$d/events.log" "^mount $d/odm/lib/libHwAudio_dtshd.so$"

	# Diverged mount namespace (isolated su): caller sees already-patched libamladecs.so while PID 1
	# has stock libamladecs.so -> elf_patcher runs in PID 1 mntns and bind-mounts BOTH files!
	d2=$(make_env)
	mkdir -p "$d2/root_mntns"
	cp "$d2/vendor/lib/libamladecs.so" "$d2/root_mntns/libamladecs.so"
	"$HOST_PATCHER" patch-amladecs "$d2/vendor/lib/libamladecs.so" "$d2/caller_patched.so"
	mv "$d2/caller_patched.so" "$d2/vendor/lib/libamladecs.so"
	env_run "$d2" MOCK_ROOT_MNTNS_DIR="$d2/root_mntns" sh -c '
		. "$MODDIR/common/compat.sh"
		. "$MODDIR/common/dtshd.sh"
		apply_dtshd && [ "$DTSHD_MOUNTED" = 1 ]
	'
	assert_file_contains "$d2/events.log" "^mount $d2/vendor/lib/libamladecs.so$"
	assert_file_contains "$d2/events.log" "^mount $d2/odm/lib/libHwAudio_dtshd.so$"
}

test_dtshd_error_paths() {
	# 1. Partial mount unbind failure refuses to stack mounts
	d=$(make_env)
	printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d/vendor/lib/libamladecs.so")" > "$d/proc/1/mounts"
	assert_cmd_fails env_run "$d" MOCK_UMOUNT_ALWAYS_FAIL=1 sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/dtshd.sh"; apply_dtshd'
	assert_file_not_contains "$d/events.log" '^mount '
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'could not unbind partial mount'

	# 2. Second bind failure undoes AMLADECS mount
	d2=$(make_env)
	assert_cmd_fails env_run "$d2" MOCK_FAIL_MOUNT_PAT="libHwAudio_dtshd.so" sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/dtshd.sh"; apply_dtshd'
	assert_file_contains "$d2/events.log" "^umount $d2/vendor/lib/libamladecs.so$"
	assert_file_contains "$d2/adb/onn_lossless/apply.log" 'undoing wrapper mount'

	# 3. chcon failure with pre-mounted DTS_LIB unbinds orphaned DTS_LIB (all-or-nothing invariant!)
	d3=$(make_env)
	printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d3/odm/lib/libHwAudio_dtshd.so")" > "$d3/proc/1/mounts"
	assert_cmd_fails env_run "$d3" MOCK_CHCON_FAIL=1 sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/dtshd.sh"; apply_dtshd'
	assert_file_contains "$d3/events.log" "^umount $d3/odm/lib/libHwAudio_dtshd.so$"
	assert_file_contains "$d3/adb/onn_lossless/apply.log" 'failed staging or labeling'

	d4=$(make_env)
	python3 "$GEN_FIXTURES" amladecs "$d4/vendor/lib/libamladecs.so" --empty
	assert_cmd_fails env_run "$d4" sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/dtshd.sh"; apply_dtshd'
	assert_file_contains "$d4/adb/onn_lossless/apply.log" 'signature not found'

	# 4. Exec failure (>=126) in dtshd.sh logs exec error cleanly (not incompatibility)
	d5=$(make_env)
	assert_cmd_fails env_run "$d5" MOCK_NSENTER_HIDE_MODPATH=1 sh -c '. "$MODDIR/common/compat.sh"; . "$MODDIR/common/dtshd.sh"; apply_dtshd'
	assert_file_contains "$d5/adb/onn_lossless/apply.log" 'ELF patcher failed to execute (exit 127)'
}

test_validate_policy_self_closing_guard() {
	d=$(make_env)

	cat > "$d/bare_hdmi.xml" <<-'EOF'
	<audioPolicyConfiguration>
	    <mixPorts>
	        <mixPort name="compress offload" role="source">
	            <profile name="dtshd raw" format="AUDIO_FORMAT_DTS_HD" />
	        </mixPort>
	        <mixPort name="ms12 direct" role="source">
	            <profile name="dtshd raw" format="AUDIO_FORMAT_DTS_HD" />
	        </mixPort>
	    </mixPorts>
	    <devicePorts>
	        <devicePort role="sink" type="AUDIO_DEVICE_OUT_HDMI" tagName="HDMI Out" />
	    </devicePorts>
	    <surroundSound>
	        <formats>
	            <format name="AUDIO_FORMAT_AC3" />
	            <format name="AUDIO_FORMAT_DOLBY_TRUEHD" />
	            <format name="AUDIO_FORMAT_DTS_HD" />
	        </formats>
	    </surroundSound>
	</audioPolicyConfiguration>
	EOF
	env_run "$d" sh -c '
		. "$MODDIR/common/compat.sh"
		. "$MODDIR/common/apply.sh"
		if validate_policy "$MOCK_DIR/bare_hdmi.xml"; then exit 1; fi
		make_policy || exit 1
		validate_policy "$STATE/audio_policy_configuration.xml" || exit 1
	'
}

test_apply_happy_path_ota_adapt_rerun_and_step1_lockout() {
	d=$(make_env)

	# Simulate a vendor-only OTA: shifted T9015 .data offset (0x188 = +0x48),
	# shifted HAL DTS cap offset (0x88) + line number, and shifted libamladecs.so!
	python3 "$GEN_FIXTURES" ko "$d/vendor/lib/modules/amlogic-snd-codec-t9015.ko" --play-off 0x188
	python3 "$GEN_FIXTURES" hal "$d/vendor/lib/hw/audio.primary.amlogic.so" --dts-cap-off 0x88 --line-num 0x2345 --text-vaddr 0x31000
	python3 "$GEN_FIXTURES" amladecs "$d/vendor/lib/libamladecs.so" --patch-off 0x420

	printf '201\n202\n202\n202\n202\n' > "$d/hal_pid_seq"
	printf '202\n' > "$d/pid.vendor.audio-hal"

	run_apply_main "$d" STABILITY_SOAK_SECS=2 AUDIO_RESTART_SETTLE_SECS=1 MOCK_TVSETTINGS_MATCH=1

	# Verify adjusted 64-bit kernel data_base = 0xffffffc001000000 + (0x188 - 0x140) = 0xffffffc001000048
	assert_file_contains "$d/events.log" 'insmod .* data_base=0xffffffc001000048$'
	assert_file_contains "$d/events.log" "^mount $d/vendor/lib/hw/audio.primary.amlogic.so$"
	assert_file_contains "$d/events.log" "^mount $d/odm/etc/audio_policy_configuration.xml$"
	assert_file_contains "$d/events.log" "^mount $d/vendor/etc/aml_audio_config.json$"
	assert_file_contains "$d/events.log" "^mount $d/vendor/lib/libamladecs.so$"
	assert_file_contains "$d/events.log" "^mount $d/odm/lib/libHwAudio_dtshd.so$"
	assert_file_contains "$d/events.log" "^cmd overlay enable --user 0 $OVERLAY_PKG$"
	assert_eq "$("$HOST_PATCHER" check-hal "$d/adb/onn_lossless/audio.primary.amlogic.so")" "patched" "staged HAL verified patched"
	assert_eq "$(cat "$d/hal_mode.state")" "BYPASS" "BYPASS active"
	assert_not_exists "$d/adb/onn_lossless/apply.pending"
	assert_eq "$(stat -c '%a' "$d/mod/module.prop")" "644" "module.prop mode 0644"
	assert_file_not_contains "$d/adb/onn_lossless/apply.log" '0xffffffc001000000'
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'patched HAL mounted'

	# Idempotent same-boot re-run preserves orig_props and disables overlay on APK mismatch
	: > "$d/events.log"
	run_apply_main "$d" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0 MOCK_TVSETTINGS_MATCH=0
	assert_file_not_contains "$d/events.log" "^mount $d/vendor/lib/hw/audio.primary.amlogic.so$"
	assert_file_contains "$d/adb/onn_lossless/orig_props" '^truehd=false$'
	assert_file_contains "$d/adb/onn_lossless/orig_props" '^forceddp=true$'
	assert_file_contains "$d/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"

	# Separate sandbox: Step 1 insmod failure redacts kptrs, disables overlay, restores orig_mode once,
	# locks out via failed_fingerprint, AND preserves caller EXIT trap under set -eu
	d2=$(make_env)
	printf '1\n' > "$d2/adb/onn_lossless/orig_mode"
	printf '3\n' > "$d2/mode.state"
	env_run "$d2" MOCK_INSMOD_FAIL=1 sh -eu -c '
		trap "printf kept > \"$MOCK_DIR/trap_ok\"" EXIT
		. "$MODDIR/common/compat.sh"
		. "$MODDIR/common/apply.sh"
		if apply_main; then exit 1; fi
	'
	assert_eq "$(cat "$d2/trap_ok")" "kept" "apply_main preserved caller EXIT trap under set -e"
	assert_file_contains "$d2/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"
	assert_file_contains "$d2/events.log" '^digital_mode_set 1$'
	assert_not_exists "$d2/adb/onn_lossless/orig_mode"
	assert_exists "$d2/adb/onn_lossless/failed_fingerprint"
	assert_file_contains "$d2/adb/onn_lossless/apply.log" '<redacted>'
	assert_file_not_contains "$d2/adb/onn_lossless/apply.log" 'ffffffc001000000'

	# Separate sandbox: pre-patched HAL + pre-patched libamladecs.so on disk still starts watcher,
	# mounts libHwAudio_dtshd.so, and allows action.sh BYPASS auto-recovery!
	d3=$(make_env)
	"$HOST_PATCHER" patch-hal "$d3/vendor/lib/hw/audio.primary.amlogic.so" "$d3/p_hal.so"
	mv "$d3/p_hal.so" "$d3/vendor/lib/hw/audio.primary.amlogic.so"
	"$HOST_PATCHER" patch-amladecs "$d3/vendor/lib/libamladecs.so" "$d3/p_ad.so"
	mv "$d3/p_ad.so" "$d3/vendor/lib/libamladecs.so"
	env_run "$d3" BOOT_POLL_TIMEOUT=6 BOOT_SETTLE_SECS=0 STABILITY_SOAK_SECS=0 \
		AUDIO_RESTART_SETTLE_SECS=0 WATCHER_INTERVAL=1 WATCHER_SETTLE_SECS=0 sh "$d3/mod/service.sh"
	wait_until 10 grep -qs "^$BOOT_ID " "$d3/adb/onn_lossless/watcher.pid"
	assert_file_not_contains "$d3/events.log" "^mount $d3/vendor/lib/hw/audio.primary.amlogic.so$"
	assert_file_not_contains "$d3/events.log" "^mount $d3/vendor/lib/libamladecs.so$"
	assert_file_contains "$d3/events.log" "^mount $d3/odm/lib/libHwAudio_dtshd.so$"
	assert_file_contains "$d3/mod/module.prop" 'TrueHD/Atmos + DTS-HD MA lossless passthrough enabled'
	printf '3\n' > "$d3/mode.state"
	printf 'AUTO\n' > "$d3/hal_mode.state"
	printf '1\n' > "$d3/toggle_needed"
	out_act=$(env_run "$d3" sh "$d3/mod/action.sh")
	printf '%s\n' "$out_act" > "$d3/act_prepatched.out"
	assert_file_contains "$d3/act_prepatched.out" 'Recovered HAL Passthrough mode'
	touch "$d3/mod/disable"

	# Separate sandbox: incompatible HAL fails cleanly BEFORE Step 1 insmod (zero kernel/audio mutations)
	d4=$(make_env)
	python3 "$GEN_FIXTURES" hal "$d4/vendor/lib/hw/audio.primary.amlogic.so" --broken-p1
	assert_cmd_fails run_apply_main "$d4" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_file_contains "$d4/mod/module.prop" 'Inactive: audio HAL is not compatible with on-device patcher'
	assert_file_not_contains "$d4/events.log" '^insmod '

	# Separate sandbox: HAL output write error (EXIT_WRITE_ERR=5 -> stage_rc=2) & chcon staging failure
	# fail BEFORE Step 1 without triggering unnecessary rollback/service restarts.
	d5=$(make_env)
	mkdir -p "$d5/ro_dir"
	chmod 0555 "$d5/ro_dir"
	rc=0
	env_run "$d5" sh -c '. "$MODDIR/common/compat.sh"; patch_and_stage_elf patch-hal "$AUDIO_HAL" "$MOCK_DIR/ro_dir/out.so" 0644 u:object_r:vendor_file:s0' || rc=$?
	chmod 0755 "$d5/ro_dir"
	assert_eq "$rc" "2" "EXIT_WRITE_ERR (5) mapped to stage error 2"
	assert_cmd_fails run_apply_main "$d5" MOCK_CHCON_FAIL=1 STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_file_contains "$d5/mod/module.prop" 'Inactive: could not stage or label the patched HAL'
	assert_file_not_contains "$d5/events.log" '^insmod '
	assert_file_not_contains "$d5/events.log" '^stop audioserver$'

	# Separate sandbox: foreign/unpatched HAL already listed in /proc/1/mounts is validated and rejected
	# (never short-circuited under compat_check 1) with zero kernel/audio mutations.
	d6=$(make_env)
	printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d6/vendor/lib/hw/audio.primary.amlogic.so")" >> "$d6/proc/1/mounts"
	assert_cmd_fails run_apply_main "$d6" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_file_contains "$d6/mod/module.prop" 'Inactive: mounted audio HAL is not patched'
	assert_file_not_contains "$d6/events.log" '^insmod '
	assert_not_exists "$d6/adb/onn_lossless/apply.pending"
}

test_apply_stability_soak_and_same_boot_prop_rollback() {
	d=$(make_env)

	printf '201\n201\n999\n' > "$d/hal_pid_seq"
	assert_cmd_fails run_apply_main "$d" STABILITY_SOAK_SECS=2 AUDIO_RESTART_SETTLE_SECS=0 MOCK_UMOUNT_EBUSY=1
	assert_not_exists "$d/adb/onn_lossless/apply.pending"
	# Successful rollback restore deletes orig_mode so later OTA/uninstall never clobbers future user settings
	assert_not_exists "$d/adb/onn_lossless/orig_mode"
	assert_file_contains "$d/adb/onn_lossless/failed_fingerprint" "^onn/$STOCK_DEVICE/14/TEST|"
	assert_file_contains "$d/mod/module.prop" 'Inactive: audio services crashed shortly after apply'

	rb_log="$d/rollback.log"
	awk '/^digital_mode_set 3$/ { p = 1; next } p { print }' "$d/events.log" > "$rb_log"

	stop_as=$(grep -n '^stop audioserver$' "$rb_log" | head -n 1 | cut -d: -f1)
	stop_hal=$(grep -n '^stop vendor.audio-hal$' "$rb_log" | head -n 1 | cut -d: -f1)
	first_um=$(grep -n '^umount ' "$rb_log" | head -n 1 | cut -d: -f1)
	lazy_um=$(grep -n '^umount_l ' "$rb_log" | head -n 1 | cut -d: -f1)
	rmmod_ln=$(grep -n '^rmmod t9015rate$' "$rb_log" | head -n 1 | cut -d: -f1)
	start_hal=$(grep -n '^start vendor.audio-hal$' "$rb_log" | head -n 1 | cut -d: -f1)
	start_as=$(grep -n '^start audioserver$' "$rb_log" | head -n 1 | cut -d: -f1)

	[ -n "$stop_as" ] && [ "$stop_as" -lt "$stop_hal" ] && [ "$stop_hal" -lt "$first_um" ]
	[ "$first_um" -lt "$lazy_um" ] && [ "$lazy_um" -lt "$rmmod_ln" ]
	[ "$rmmod_ln" -lt "$start_hal" ] && [ "$start_hal" -lt "$start_as" ]
	assert_file_contains "$rb_log" "^resetprop $TRUEHD_PROP false$"
	assert_file_contains "$rb_log" "^resetprop $FORCEDDP_PROP true$"
	assert_file_contains "$rb_log" '^start droidaudio$'
	assert_file_contains "$rb_log" '^digital_mode_set 1$'
	assert_file_contains "$rb_log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"

	# Fresh sandbox: same-boot re-run failing in Step 2 (bind mount error) restores props from orig_props
	d2=$(make_env)
	printf 'boot=%s\ntruehd=false\nforceddp=true\n' "$BOOT_ID" > "$d2/adb/onn_lossless/orig_props"
	printf 'true\n' > "$d2/prop.truehd"
	printf 'false\n' > "$d2/prop.forceddp"
	assert_cmd_fails run_apply_main "$d2" MOCK_FAIL_MOUNT_PAT="audio.primary.amlogic.so" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_file_contains "$d2/mod/module.prop" 'Inactive: could not mount the patched HAL'
	assert_file_contains "$d2/events.log" "^resetprop $TRUEHD_PROP false$"
	assert_file_contains "$d2/events.log" "^resetprop $FORCEDDP_PROP true$"

	# Fresh sandbox: Step 2 HAL bind-mount failure on first boot rolls back WITHOUT touching props
	d3=$(make_env)
	assert_cmd_fails run_apply_main "$d3" MOCK_FAIL_MOUNT_PAT="audio.primary.amlogic.so" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_file_contains "$d3/mod/module.prop" 'Inactive: could not mount the patched HAL'
	assert_file_contains "$d3/events.log" '^rmmod t9015rate$'
	assert_file_not_contains "$d3/events.log" '^resetprop '
}

test_apply_flock_concurrency_and_boot_scoped_pending() {
	d=$(make_env)

	# 1. Active kernel flock blocks concurrent apply_main without touching PENDING or disable
	printf '%s\n' "$BOOT_ID" > "$d/adb/onn_lossless/apply.pending"
	(
		exec 9>"$d/adb/onn_lossless/apply.lock"
		flock 9
		printf locked > "$d/lock_ready"
		exec sleep 60
	) &
	holder=$!
	register_pid "$holder"
	wait_until 5 test -f "$d/lock_ready"

	assert_cmd_fails run_apply_main "$d"
	assert_exists "$d/adb/onn_lossless/apply.pending"
	assert_not_exists "$d/mod/disable"
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'already in progress'

	# Killing the holder releases flock immediately (kernel-enforced, zero stale-lock problem!)
	kill "$holder" 2>/dev/null || true
	wait "$holder" 2>/dev/null || true

	# 2. Same-boot stale PENDING (killed manual run) cleans up and proceeds without disabling module
	run_apply_main "$d" STABILITY_SOAK_SECS=0 AUDIO_RESTART_SETTLE_SECS=0
	assert_not_exists "$d/mod/disable"
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'stale same-boot apply.pending'
	assert_file_contains "$d/mod/module.prop" '^description=Active\.'

	# 3. Cross-boot PENDING disables module and restores orig_mode once without writing failed_fingerprint
	d2=$(make_env)
	printf '00000000-0000-0000-0000-000000000000\n' > "$d2/adb/onn_lossless/apply.pending"
	printf '2\n' > "$d2/adb/onn_lossless/orig_mode"
	printf '3\n' > "$d2/mode.state"
	rm -f "$d2/sys/module/amlogic_snd_codec_t9015/sections/.data"

	t0=$(date +%s)
	env_run "$d2" BOOT_POLL_TIMEOUT=60 BOOT_SETTLE_SECS=60 DISABLE_WATCHER=1 sh "$d2/mod/service.sh"
	t1=$(date +%s)
	[ $((t1 - t0)) -lt 10 ]
	assert_not_exists "$d2/adb/onn_lossless/apply.pending"
	assert_exists "$d2/mod/disable"
	assert_not_exists "$d2/adb/onn_lossless/failed_fingerprint"
	assert_not_exists "$d2/adb/onn_lossless/orig_mode"
	assert_file_contains "$d2/mod/module.prop" 'Disabled itself:'
	assert_file_contains "$d2/events.log" '^digital_mode_set 2$'
}

test_service_fast_exit_ota_one_shot_restore_and_vercode_unlock() {
	d=$(make_env)

	# 1. Boot 1 after incompatible vendor OTA: fast-exits, restores orig_mode=1 ONCE, and removes orig_mode
	python3 "$GEN_FIXTURES" ko "$d/vendor/lib/modules/amlogic-snd-codec-t9015.ko" --empty-data
	printf '1\n' > "$d/adb/onn_lossless/orig_mode"
	printf '3\n' > "$d/mode.state"
	printf 'onn/%s/14/OLD_FP|22\n' "$STOCK_DEVICE" > "$d/adb/onn_lossless/failed_fingerprint"
	rm -f "$d/sys/module/amlogic_snd_codec_t9015/sections/.data"

	t0=$(date +%s)
	env_run "$d" BOOT_POLL_TIMEOUT=60 BOOT_SETTLE_SECS=60 DISABLE_WATCHER=1 sh "$d/mod/service.sh"
	t1=$(date +%s)
	[ $((t1 - t0)) -lt 10 ]
	assert_file_contains "$d/mod/module.prop" 'Inactive: T9015 codec driver layout is not compatible'
	assert_file_contains "$d/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"
	assert_file_contains "$d/events.log" '^digital_mode_set 1$'
	assert_not_exists "$d/adb/onn_lossless/orig_mode"

	# 2. Boot 2 after OTA: user manually switched to mode 0 (PCM) -> must NOT be overwritten!
	printf '0\n' > "$d/mode.state"
	: > "$d/events.log"
	env_run "$d" BOOT_POLL_TIMEOUT=60 BOOT_SETTLE_SECS=60 DISABLE_WATCHER=1 sh "$d/mod/service.sh"
	assert_eq "$(cat "$d/mode.state")" "0" "OTA Boot 2 preserved user audio mode"
	assert_file_not_contains "$d/events.log" '^digital_mode_set '

	# 3. Matching fp|vercode locks out; upgrading versionCode unlocks and applies cleanly
	d2=$(make_env)
	vc=$(sed -n 's/^versionCode=//p' "$d2/mod/module.prop" | head -n 1)
	printf 'onn/%s/14/TEST|%s\n' "$STOCK_DEVICE" "$vc" > "$d2/adb/onn_lossless/failed_fingerprint"
	env_run "$d2" BOOT_POLL_TIMEOUT=60 BOOT_SETTLE_SECS=60 DISABLE_WATCHER=1 sh "$d2/mod/service.sh"
	assert_file_contains "$d2/mod/module.prop" 'previous apply failed on this firmware'
	assert_file_not_contains "$d2/events.log" '^insmod '

	sed "s/^versionCode=.*/versionCode=$((vc + 1))/" "$d2/mod/module.prop" > "$d2/mod/module.prop.tmp"
	mv "$d2/mod/module.prop.tmp" "$d2/mod/module.prop"
	env_run "$d2" BOOT_POLL_TIMEOUT=4 BOOT_SETTLE_SECS=0 STABILITY_SOAK_SECS=0 \
		AUDIO_RESTART_SETTLE_SECS=0 DISABLE_WATCHER=1 sh "$d2/mod/service.sh"
	assert_file_contains "$d2/events.log" '^insmod '
	assert_not_exists "$d2/adb/onn_lossless/failed_fingerprint"
}

test_service_watcher_bypass_retry_user_mode_and_exhaustion() {
	d=$(make_env)

	# 1. Step 7 fails BYPASS (bypass_fail_count=2 blocks Step 7); watcher retries on tick 1 and succeeds!
	printf '2\n' > "$d/bypass_fail_count"
	env_run "$d" BOOT_POLL_TIMEOUT=6 BOOT_SETTLE_SECS=0 STABILITY_SOAK_SECS=0 \
		AUDIO_RESTART_SETTLE_SECS=0 WATCHER_INTERVAL=1 WATCHER_SETTLE_SECS=0 sh "$d/mod/service.sh"

	wait_until 10 grep -qs "^$BOOT_ID " "$d/adb/onn_lossless/watcher.pid"
	read -r wboot wpid _wstart < "$d/adb/onn_lossless/watcher.pid"
	assert_eq "$wboot" "$BOOT_ID" "watcher boot_id"
	kill -0 "$wpid"

	wait_until 10 sh -c '[ "$(cat "$1")" = "BYPASS" ]' _ "$d/hal_mode.state"
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'watcher will retry'
	assert_file_contains "$d/adb/onn_lossless/apply.log" 'watcher: restored HAL BYPASS mode'

	# 2. User intentionally switches DroidAudio to PCM (0): mid-uptime HAL restart MUST respect user mode!
	printf '0\n' > "$d/mode.state"
	printf 'AUTO\n' > "$d/hal_mode.state"
	printf '555\n' > "$d/pid.vendor.audio-hal"
	wait_until 10 grep -q 'respecting user setting' "$d/adb/onn_lossless/apply.log"
	assert_eq "$(cat "$d/mode.state")" "0" "watcher respected user PCM setting"

	# 3. Switch back to Passthrough (3): mid-uptime HAL restart with persistent failure hits 3-attempt cap
	printf '3\n' > "$d/mode.state"
	printf 'AUTO\n' > "$d/hal_mode.state"
	printf '99\n' > "$d/bypass_fail_count"
	printf '556\n' > "$d/pid.vendor.audio-hal"
	wait_until 10 grep -q 'could not restore HAL BYPASS after 3 attempts' "$d/adb/onn_lossless/apply.log"

	# 4. Touching $MODDIR/disable exits watcher cleanly
	touch "$d/mod/disable"
	wait_until 5 sh -c '! kill -0 "$1" 2>/dev/null' _ "$wpid"
	assert_not_exists "$d/adb/onn_lossless/watcher.pid"
}

assert_decoy_survives() {
	d="$1" cmdline="$2" status_line="$3" recorded_start="$4"
	sleep 60 &
	dp=$!
	register_pid "$dp"
	mkdir -p "$d/proc/$dp"
	printf '%b' "$cmdline" > "$d/proc/$dp/cmdline"
	if [ -n "$status_line" ]; then
		printf '%b' "$status_line" > "$d/proc/$dp/status"
	fi
	cp "/proc/$dp/stat" "$d/proc/$dp/stat"
	if [ "$recorded_start" = "MATCH" ]; then
		recorded_start=$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; pid_start_time "$1"' _ "$dp")
	fi
	printf '%s %s %s\n' "$BOOT_ID" "$dp" "$recorded_start" > "$d/adb/onn_lossless/watcher.pid"
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; stop_watcher'
	kill -0 "$dp"
}

test_stop_watcher_interruptible_uid_and_start_time_toctou() {
	d=$(make_env)

	# 1. Interruptible sleep + populated start_time + Uid: 0 happy-path termination in <= 3s
	env_run "$d" BOOT_POLL_TIMEOUT=6 BOOT_SETTLE_SECS=0 STABILITY_SOAK_SECS=0 \
		AUDIO_RESTART_SETTLE_SECS=0 WATCHER_INTERVAL=60 WATCHER_SETTLE_SECS=0 sh "$d/mod/service.sh"
	wait_until 10 test -f "$d/adb/onn_lossless/watcher.pid"
	read -r _wboot wpid60 _wstart60 < "$d/adb/onn_lossless/watcher.pid"
	mkdir -p "$d/proc/$wpid60"
	cp "/proc/$wpid60/cmdline" "$d/proc/$wpid60/cmdline"
	cp "/proc/$wpid60/stat" "$d/proc/$wpid60/stat"
	printf 'Name:\tsh\nUid:\t0\t0\t0\t0\n' > "$d/proc/$wpid60/status"
	real_start=$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; pid_start_time "$1"' _ "$wpid60")
	printf '%s %s %s\n' "$BOOT_ID" "$wpid60" "$real_start" > "$d/adb/onn_lossless/watcher.pid"

	t0=$(date +%s)
	env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; stop_watcher'
	t1=$(date +%s)
	assert_cmd_fails kill -0 "$wpid60"
	[ $((t1 - t0)) -le 3 ]

	# 2. TOCTOU protections: wrong cmdline, wrong start_time, empty start_time, non-root Uid, missing status
	valid_cmd="/bin/sh\0$d/mod/service.sh\0--watch\0"
	assert_decoy_survives "$d" 'system_server\0' 'Uid:\t0\t0\t0\t0\n' 'MATCH'
	assert_decoy_survives "$d" "$valid_cmd" 'Uid:\t0\t0\t0\t0\n' '999999999'
	assert_decoy_survives "$d" "$valid_cmd" 'Uid:\t0\t0\t0\t0\n' ''
	assert_decoy_survives "$d" "$valid_cmd" 'Uid:\t1000\t1000\t1000\t1000\n' 'MATCH'
	assert_decoy_survives "$d" "$valid_cmd" '' 'MATCH'
}

test_customize_conflict_and_upgrade_clears_lockout() {
	d=$(make_env)

	mkdir -p "$d/adb/modules/$UPSTREAM_MOD_ID"
	if run_customize "$d" > "$d/out.txt" 2>&1; then return 1; fi
	assert_file_contains "$d/out.txt" 'conflicting module active'

	touch "$d/adb/modules/$UPSTREAM_MOD_ID/disable"
	mkdir -p "$d/adb/modules_update/$UPSTREAM_MOD_ID"
	if run_customize "$d" > "$d/out2.txt" 2>&1; then return 1; fi
	assert_file_contains "$d/out2.txt" 'conflicting module active'

	rm -rf "$d/adb/modules_update/$UPSTREAM_MOD_ID"
	printf 'onn/%s/14/TEST|22\n' "$STOCK_DEVICE" > "$d/adb/onn_lossless/failed_fingerprint"
	touch "$d/adb/onn_lossless/apply.pending"
	# Simulate Android unzip extracting bin/elf_patcher as 0644 AND a private installer mount
	# namespace (e.g. KSU/APatch modules_update.img) where PID 1 cannot see $MODPATH/bin/elf_patcher.
	chmod 0644 "$d/mod/bin/elf_patcher"
	run_customize "$d" MOCK_NSENTER_HIDE_MODPATH=1
	assert_eq "$(stat -c '%a' "$d/mod/bin/elf_patcher")" "755" "customize.sh set elf_patcher to 0755"
	assert_not_exists "$d/adb/onn_lossless/failed_fingerprint"
	assert_not_exists "$d/adb/onn_lossless/apply.pending"
}

test_uninstall_sync_state_removal_deferred_and_fallback() {
	# 1. Booted uninstall
	d=$(make_env)
	printf '2\n' > "$d/adb/onn_lossless/orig_mode"
	printf '3\n' > "$d/mode.state"
	env_run "$d" sh "$d/mod/uninstall.sh"
	assert_file_contains "$d/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"
	assert_file_contains "$d/events.log" '^digital_mode_set 2$'
	assert_not_exists "$d/adb/onn_lossless"

	# 2. Early boot (post-fs-data): $STATE removed synchronously while detached worker restores post-boot
	d2=$(make_env)
	register_unblock_dir "$d2"
	printf '1\n' > "$d2/adb/onn_lossless/orig_mode"
	printf '3\n' > "$d2/mode.state"
	printf '0\n' > "$d2/boot_completed.state"
	printf '1\n' > "$d2/droidaudio_down"

	env_run "$d2" UNINSTALL_BOOT_WAIT=10 UNINSTALL_SVC_TIMEOUT=10 UNINSTALL_POLL_SECS=1 sh "$d2/mod/uninstall.sh"
	assert_not_exists "$d2/adb/onn_lossless"

	printf '1\n' > "$d2/boot_completed.state"
	printf '0\n' > "$d2/droidaudio_down"
	wait_until 10 grep -q '^digital_mode_set 1$' "$d2/events.log"
	assert_file_contains "$d2/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"

	# 3. Corrupted install (compat.sh missing) fallback
	d3=$(make_env)
	rm -f "$d3/mod/common/compat.sh"
	env_run "$d3" sh "$d3/mod/uninstall.sh"
	assert_file_contains "$d3/events.log" "^cmd overlay disable --user 0 $OVERLAY_PKG$"
	assert_not_exists "$d3/adb/onn_lossless"
}

test_action_root_mntns_user_mode_and_large_dumpsys() {
	d=$(make_env)

	mkdir -p "$d/root_mntns"
	printf '<surroundSound><formats><format name="AUDIO_FORMAT_DOLBY_TRUEHD"/><format name="AUDIO_FORMAT_DTS_HD"/></formats></surroundSound>\n' \
		> "$d/root_mntns/audio_policy_configuration.xml"
	printf '{"Passthrough_Audio_Config": 1}\n' > "$d/root_mntns/aml_audio_config.json"
	{
		printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d/vendor/lib/hw/audio.primary.amlogic.so")"
		printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d/odm/etc/audio_policy_configuration.xml")"
		printf 'none %s ext4 rw 0 0\n' "$(readlink -f "$d/vendor/etc/aml_audio_config.json")"
	} >> "$d/proc/1/mounts"

	# 1. User intentionally set mode=1 (Auto) -> action.sh must NOT force BYPASS!
	#    Also pass _ONN_INSTALLER_MODE=1 in env with a broken caller-ns HAL vs valid PID-1-ns HAL
	#    to prove standalone action.sh clears _ONN_INSTALLER_MODE and stays in PID 1 mntns.
	cp "$d/vendor/lib/hw/audio.primary.amlogic.so" "$d/root_mntns/audio.primary.amlogic.so"
	python3 "$GEN_FIXTURES" hal "$d/vendor/lib/hw/audio.primary.amlogic.so" --broken-p1
	printf '1\n' > "$d/mode.state"
	printf 'AUTO\n' > "$d/hal_mode.state"
	out_user=$(env_run "$d" _ONN_INSTALLER_MODE=1 MOCK_ROOT_MNTNS_DIR="$d/root_mntns" sh "$d/mod/action.sh")
	printf '%s\n' "$out_user" > "$d/action_user.out"
	assert_file_contains "$d/action_user.out" 'Firmware:[[:space:]]*supported'
	assert_file_not_contains "$d/action_user.out" 'Recovered HAL Passthrough mode'
	assert_eq "$(cat "$d/mode.state")" "1" "action.sh respected user Auto mode"
	cp "$d/root_mntns/audio.primary.amlogic.so" "$d/vendor/lib/hw/audio.primary.amlogic.so"

	# 2. Mode=3 (Passthrough) with HAL stuck in AUTO + >140 KiB dumpsys -> recovers BYPASS & avoids E2BIG!
	printf '3\n' > "$d/mode.state"
	printf 'AUTO\n' > "$d/hal_mode.state"
	printf '1\n' > "$d/toggle_needed"
	printf 'onn/%s/14/TEST|22\n' "$STOCK_DEVICE" > "$d/adb/onn_lossless/failed_fingerprint"

	out=$(env_run "$d" MOCK_ROOT_MNTNS_DIR="$d/root_mntns" MOCK_LARGE_DUMPSYS=1 sh "$d/mod/action.sh")
	printf '%s\n' "$out" > "$d/action.out"

	assert_file_contains "$d/action.out" 'Recovered HAL Passthrough mode'
	assert_file_contains "$d/action.out" 'HAL mounted:       yes'
	assert_file_contains "$d/action.out" 'TrueHD in formats: yes'
	assert_file_contains "$d/action.out" 'DTS-HD in formats: yes'
	assert_file_contains "$d/action.out" 'Hidden options:    yes'
	assert_file_contains "$d/action.out" 'DTS-HD profile:    yes'
	# Must survive lowercase `- output 0:` -> `- output 1:` (OPUS), blank line before Profiles:,
	# and exclude Speaker (AAC_LC) + Route 1 Sink: HDMI Out (SBC)!
	assert_file_contains "$d/action.out" 'HDMI Out formats:.*AUDIO_FORMAT_DTS_HD'
	if grep 'HDMI Out formats:' "$d/action.out" | grep -Eq 'AUDIO_FORMAT_OPUS|AUDIO_FORMAT_AAC_LC|AUDIO_FORMAT_SBC'; then
		printf '    HDMI Out encodings bled from output/Speaker/Route section!\n' >&2
		return 1
	fi
	assert_not_exists "$d/adb/onn_lossless/failed_fingerprint"
}

test_service_pid_fallbacks() {
	d=$(make_env)

	printf '0\n' > "$d/pid.audioserver"
	: > "$d/pid.vendor.audio-hal"
	printf '444 445\n' > "$d/pidof.audioserver"
	printf '777\n' > "$d/pgrep.pid"

	res=$(env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; printf "%s|%s\n" "$(service_pid audioserver)" "$(service_pid vendor.audio-hal)"')
	assert_eq "$res" "444|777" "service_pid fallbacks"

	printf 'stopped\n' > "$d/svc.vendor.audio-hal"
	assert_cmd_fails env_run "$d" sh -c '. "$MODDIR/common/compat.sh"; service_pid vendor.audio-hal >/dev/null 2>&1'
}

test_pull_device_info_tool() {
	d=$(mktemp -d)
	register_dir "$d"

	cat > "$d/mock_adb" <<-'EOF'
	#!/bin/sh
	if [ "$1" = "get-state" ]; then
		if [ "${MOCK_ADB_MULTI:-0}" = 1 ]; then echo "error: more than one device/emulator" >&2; exit 1; fi
		echo "device"; exit 0
	fi
	if [ "$1" = "shell" ]; then
		shift
		case "$*" in
		*"/proc/1/mounts"*"/proc/mounts"*)
			[ "${MOCK_NO_MOUNTS:-0}" = 1 ] && exit 1
			printf 'none /vendor/lib/hw/audio.primary.amlogic.so ext4 rw 0 0\r\n'
			;;
		*"readlink -f"*)
			printf '/vendor/lib/hw/audio.primary.amlogic.so|/vendor/lib/hw/audio.primary.amlogic.so\r\n'
			;;
		"getprop ro.product.device") printf 'jarvis2\r\n' ;;
		"getprop ro.product.model") printf 'onn 4K Pro\r\n' ;;
		"getprop ro.build.fingerprint") printf 'onn/jarvis2/14/TEST\r\n' ;;
		"uname -r") printf '5.15.196\r\n' ;;
		"dumpsys media.audio_policy") printf 'HDMI Out\r\n' ;;
		"dumpsys media.audio_flinger") printf 'digital_audio_mode: BYPASS\r\n' ;;
		esac
		exit 0
	fi
	if [ "$1" = "pull" ]; then printf 'mock:%s\n' "$2" > "$3"; exit 0; fi
	exit 1
	EOF
	chmod +x "$d/mock_adb"

	if ADB="$d/mock_adb" MOCK_ADB_MULTI=1 sh "$REPO_ROOT/tools/pull_device_info.sh" "$d/out_err" > "$d/err.txt" 2>&1; then return 1; fi
	assert_file_contains "$d/err.txt" 'more than one device'

	ADB="$d/mock_adb" sh "$REPO_ROOT/tools/pull_device_info.sh" "$d/out" > "$d/out.txt" 2> "$d/warn.txt"
	assert_file_contains "$d/warn.txt" 'WARN: /vendor/lib/hw/audio.primary.amlogic.so is currently bind-mounted'
	assert_file_contains "$d/out/device_info.txt" '^device=jarvis2$'
	assert_exists "$d/out/libHwAudio_dtshd.so"
	assert_exists "$d/out/TvSettingsTwoPanel.apk"
	assert_eq "$(cat "$d/out/dumpsys_audio_flinger.txt")" "digital_audio_mode: BYPASS" "CR stripped"

	ADB="$d/mock_adb" MOCK_NO_MOUNTS=1 sh "$REPO_ROOT/tools/pull_device_info.sh" "$d/out2" > /dev/null 2> "$d/warn2.txt"
	assert_file_contains "$d/warn2.txt" 'WARN: could not read device mount table'
}

printf 'Running shell script integration tests...\n'
run_test test_manager_tool_detection_and_security_guards
run_test test_kptr_restrict_atomic_write_and_log_rotation
run_test test_digital_mode_parcel_parsing
run_test test_mounted_and_compat_check_cache
run_test test_ensure_bypass_1_to_3_toggle
run_test test_dtshd_standalone_clean_state_and_partial_mount
run_test test_dtshd_error_paths
run_test test_validate_policy_self_closing_guard
run_test test_apply_happy_path_ota_adapt_rerun_and_step1_lockout
run_test test_apply_stability_soak_and_same_boot_prop_rollback
run_test test_apply_flock_concurrency_and_boot_scoped_pending
run_test test_service_fast_exit_ota_one_shot_restore_and_vercode_unlock
run_test test_service_watcher_bypass_retry_user_mode_and_exhaustion
run_test test_stop_watcher_interruptible_uid_and_start_time_toctou
run_test test_customize_conflict_and_upgrade_clears_lockout
run_test test_uninstall_sync_state_removal_deferred_and_fallback
run_test test_action_root_mntns_user_mode_and_large_dumpsys
run_test test_service_pid_fallbacks
run_test test_pull_device_info_tool

printf 'Results: %d/%d tests passed.\n' $((TESTS_RUN - TESTS_FAILED)) "$TESTS_RUN"
[ "$TESTS_FAILED" -eq 0 ]
