#!/bin/sh
# On-device ADB verification helper for onn 4K Pro Lossless Audio (PRs #1-#3 + PR #4 telemetry).
#
# Commands:
#   preflight   Read-only pre-flash verification (dry-runs bin/elf_patcher in an isolated temp dir)
#   postflash   Read-only post-flash/post-reboot verification (mounts, props, BYPASS, policy, watcher, logs)
#   recovery    Opt-in live test of action.sh user-mode preservation & BYPASS recovery (--confirm-mutate)
#   all         Run preflight + postflash (read-only) into one report directory
#
# Usage:
#   ./tools/verify_on_device.sh [-s <serial>] [-o <out_dir>] [--pull-blobs] [--confirm-mutate] <command>
set -eu
umask 077
LC_ALL=C
export LC_ALL

case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
SCRIPT_DIR=$(CDPATH='' cd -- "${_d:-/}" && pwd)
REPO_ROOT=$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)
CONSTANTS_FILE="$REPO_ROOT/module/common/constants.sh"

if [ ! -f "$CONSTANTS_FILE" ]; then
	echo "ERROR: missing $CONSTANTS_FILE (run from repo checkout)" >&2
	exit 1
fi
# shellcheck source=../module/common/constants.sh
. "$CONSTANTS_FILE"

MOD_PATH="/data/adb/modules/$MOD_ID"
STATE_DIR="$DEFAULT_STATE_DIR"
LOCAL_PATCHER="$REPO_ROOT/module/bin/elf_patcher"
ADB="${ADB:-adb}"
PYTHON="${PYTHON:-python3}"

ADB_SERIAL=""
OUT_DIR=""
PULL_BLOBS=0
CONFIRM_MUTATE=0
CMD=""

PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0
SKIP_COUNT=0

ROOT_MODE="none"
DEV_DEVICE=""
DEV_MODEL=""
DEV_FP=""
DEV_KERNEL=""
REMOTE_SHELL_TMP=""
REMOTE_ROOT_TMP=""
STATE_ERR_FILE=""
EDID_CAPTURED=0
_DRY_MODE=""
_DRY_DIR=""
_RPATCHER=""
RECOVERY_ORIG_MODE=""
RECOVERY_ORIG_HAL=""
RECOVERY_RESTORE_ARMED=0
RECOVERY_HAL_STOPPED=0
RECOVERY_WATCHER_WAS_RUNNING=0
ADB_OUT=""
REMOTE_OUT=""
REMOTE_RC=0

MOD_DIR_OK=0
MOD_DISABLED=0
MOD_REMOVED=0
MOD_PATCHER_OK=0
MOD_SCRIPTS_OK=0
MOD_COMMON_OK=0
MOD_LEGACY_HAL=0

usage() {
	cat <<EOF
Usage: $0 [options] <preflight|postflash|recovery|all>

Commands:
  preflight         Read-only pre-flash checks & elf_patcher dry-run in an isolated temp dir
  postflash         Read-only post-flash/post-reboot verification & diagnostics bundle
  recovery          Live action.sh Auto-mode & HAL-restart BYPASS recovery test (--confirm-mutate)
  all               Run preflight + postflash (read-only)

Options:
  -s <serial>       Target specific ADB device serial
  -o <out_dir>      Directory for verification report bundle
  --pull-blobs      Also run tools/pull_device_info.sh into <out_dir>/blobs
  --confirm-mutate  Acknowledge temporary audio mode & vendor.audio-hal restart for 'recovery'
  -h, --help        Show this help
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
	-s)
		if [ $# -lt 2 ] || [ -z "$2" ]; then usage >&2; exit 2; fi
		ADB_SERIAL="$2"
		shift 2
		;;
	-o)
		if [ $# -lt 2 ] || [ -z "$2" ]; then usage >&2; exit 2; fi
		OUT_DIR="$2"
		shift 2
		;;
	--pull-blobs)
		PULL_BLOBS=1
		shift
		;;
	--confirm-mutate)
		CONFIRM_MUTATE=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	-*)
		echo "ERROR: unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	*)
		if [ -n "$CMD" ]; then
			echo "ERROR: unexpected extra argument: $1" >&2
			usage >&2
			exit 2
		fi
		CMD="$1"
		shift
		;;
	esac
done

case "$CMD" in
preflight | postflash | recovery | all) ;;
*)
	usage >&2
	exit 2
	;;
esac

if [ "$CMD" = "recovery" ] && [ "$CONFIRM_MUTATE" != 1 ]; then
	echo "ERROR: 'recovery' temporarily mutates DroidAudio mode and restarts vendor.audio-hal; pass --confirm-mutate to proceed" >&2
	exit 2
fi

sh_quote() {
	printf "'%s'" "$(printf '%s\n' "$1" | sed "s/'/'\\\\''/g")"
}

# Portable POSIX ERE kernel-pointer redaction (no GNU \b; LC_ALL=C already exported for non-UTF-8 safety).
# The unprefixed 64-bit kernel VA rule runs twice intentionally so adjacent pointers sharing one delimiter
# (e.g. "ffffffc001000048 ffffffc001000050") are both matched after pass 1 consumes the separator.
redact_kptrs() {
	sed -E \
		-e 's/0[xX][0-9a-fA-F]{16}/<redacted>/g' \
		-e 's/(^|[^0-9a-fA-F])[fF]{4}[0-9a-fA-F]{12}([^0-9a-fA-F]|$)/\1<redacted>\2/g' \
		-e 's/(^|[^0-9a-fA-F])[fF]{4}[0-9a-fA-F]{12}([^0-9a-fA-F]|$)/\1<redacted>\2/g'
}

host_sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum -- "$1" | awk '{print $1}' | sed 's/^\\//'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 -- "$1" | awk '{print $1}' | sed 's/^\\//'
	elif command -v "$PYTHON" >/dev/null 2>&1; then
		"$PYTHON" -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
	else
		return 1
	fi
}

refuse_symlink() {
	if [ -L "$1" ]; then
		echo "ERROR: refusing to write through symlink: $1" >&2
		exit 1
	fi
}

write_report_file() {
	refuse_symlink "$1"
	cat > "$1"
}

append_report_file() {
	refuse_symlink "$1"
	cat >> "$1"
}

emit_summary() {
	printf '%s\n' "$1"
	printf '%s\n' "$1" | append_report_file "$OUT_DIR/summary.txt"
}

adb_cmd() {
	if [ -n "$ADB_SERIAL" ]; then
		"$ADB" -s "$ADB_SERIAL" "$@"
	else
		"$ADB" "$@"
	fi
}

# Run a device shell command preserving adb's exit status (no trailing pipe masking $?),
# redirecting </dev/null so adb never drains caller stdin, and stripping CR into ADB_OUT.
# Args: <mode: shell|root|best> <keep_err: 0|1> <cmd>
adb_exec() {
	_mode="$1"
	_keep_err="$2"
	_cmd="$3"
	_eff_mode="$_mode"
	_raw=""
	_rc=0

	if [ "$_eff_mode" = "best" ]; then
		if [ "$ROOT_MODE" != "none" ]; then
			_eff_mode="root"
		else
			_eff_mode="shell"
		fi
	fi

	if [ "$_eff_mode" = "root" ]; then
		case "$ROOT_MODE" in
		direct) _sh_arg="$_cmd" ;;
		su_c)   _sh_arg="su -c $(sh_quote "$_cmd")" ;;
		su_0)   _sh_arg="su 0 sh -c $(sh_quote "$_cmd")" ;;
		*)
			ADB_OUT=""
			return 125
			;;
		esac
	else
		_sh_arg="$_cmd"
	fi

	if [ "$_keep_err" = "1" ]; then
		_raw=$(adb_cmd shell "$_sh_arg" </dev/null 2>&1) || _rc=$?
	else
		_raw=$(adb_cmd shell "$_sh_arg" </dev/null 2>/dev/null) || _rc=$?
	fi
	ADB_OUT=$(printf '%s\n' "$_raw" | tr -d '\r')
	return "$_rc"
}

# Run a device command and reliably capture its remote exit code via __ONN_RC sentinel.
# Modes: shell | root | best | mntns (PID 1 mount namespace via manager busybox nsenter).
# Sets REMOTE_OUT (CR-stripped, sentinel removed) and REMOTE_RC (125 on ADB/transport drop, 124 if no nsenter).
adb_remote_rc() {
	_r_mode="$1"
	_r_keep_err="$2"
	_r_cmd="$3"
	_wrapped="(
${_r_cmd}
)
printf '\n__ONN_RC=%d\n' \$?"

	if [ "$_r_mode" = "mntns" ]; then
		_qwrap=$(sh_quote "$_wrapped")
		_mnt_cmd="
			for _d in $MANAGER_BIN_DIRS; do
				if [ -f \"\$_d/busybox\" ] && [ -x \"\$_d/busybox\" ]; then
					exec \"\$_d/busybox\" nsenter -t 1 -m -- /system/bin/sh -c $_qwrap
				fi
			done
			printf '__ONN_NO_MNTNS\n__ONN_RC=124\n'
		"
		_exec_mode="root"
		_exec_cmd="$_mnt_cmd"
	else
		_exec_mode="$_r_mode"
		_exec_cmd="$_wrapped"
	fi

	REMOTE_OUT=""
	REMOTE_RC=125
	if ! adb_exec "$_exec_mode" "$_r_keep_err" "$_exec_cmd"; then
		REMOTE_OUT="$ADB_OUT"
		return 1
	fi

	_parsed_rc=$(printf '%s\n' "$ADB_OUT" | sed -n 's/^__ONN_RC=\([0-9][0-9]*\)$/\1/p' | tail -n 1)
	if [ -z "$_parsed_rc" ]; then
		REMOTE_OUT="$ADB_OUT"
		REMOTE_RC=125
		return 1
	fi
	REMOTE_OUT=$(printf '%s\n' "$ADB_OUT" | sed '/^__ONN_RC=[0-9][0-9]*$/d')
	REMOTE_RC="$_parsed_rc"
	return 0
}

# Run a root remote snippet with the verified installed module's compat.sh sourced (fails closed if sourcing fails).
adb_remote_compat_rc() {
	_c_keep_err="$1"
	_c_body="$2"
	adb_remote_rc root "$_c_keep_err" "
		_ONN_INSTALLER_MODE=0
		MODDIR=$(sh_quote "$MOD_PATH")
		. \"\$MODDIR/common/compat.sh\" || exit 1
		${_c_body}
	"
}

is_valid_tmp_under() {
	_prefix="$1"
	_cand="$2"
	case "$_cand" in
	"${_prefix}"*)
		_tail="${_cand#"$_prefix"}"
		case "$_tail" in
		"" | *[!A-Za-z0-9._-]* | *..*) return 1 ;;
		*) return 0 ;;
		esac
		;;
	*) return 1 ;;
	esac
}

is_hex_offset() {
	case "$1" in
	0x | 0x*[!0-9a-fA-F]*) return 1 ;;
	0x[0-9a-fA-F]*) return 0 ;;
	*) return 1 ;;
	esac
}

service_set_digital_mode_raw() {
	adb_remote_rc root 0 "/system/bin/service call $(sh_quote "$DROIDAUDIO") $DROIDAUDIO_CALL_SET i32 $1 s16 ''"
}

cleanup_state_err() {
	if [ -n "$STATE_ERR_FILE" ] && [ ! -L "$STATE_ERR_FILE" ]; then
		rm -f -- "$STATE_ERR_FILE" || true
		STATE_ERR_FILE=""
	fi
}

cleanup_remote_tmps() {
	if [ -n "$REMOTE_ROOT_TMP" ] && is_valid_tmp_under "/data/adb/onn_verify." "$REMOTE_ROOT_TMP"; then
		adb_exec root 0 "rm -rf -- $(sh_quote "$REMOTE_ROOT_TMP")" || true
		REMOTE_ROOT_TMP=""
	fi
	if [ -n "$REMOTE_SHELL_TMP" ] && is_valid_tmp_under "/data/local/tmp/onn_verify." "$REMOTE_SHELL_TMP"; then
		adb_exec shell 0 "rm -rf -- $(sh_quote "$REMOTE_SHELL_TMP")" || true
		REMOTE_SHELL_TMP=""
	fi
}

# Wait for vendor.audio-hal to leave 'stopping' (if stopping), start it if stopped (retrying inside the loop
# if stopping exceeded 10s), and wait until vendor.audio-hal, audioserver, audio_flinger, and HAL digital_audio_mode
# are all settled and responsive.
wait_hal_ready() {
	# shellcheck disable=SC2016
	adb_remote_compat_rc 0 '
		_i=0
		while [ "$_i" -lt 10 ]; do
			[ "$(getprop init.svc.vendor.audio-hal)" != "stopping" ] && break
			sleep 1
			_i=$((_i + 1))
		done
		_i=0
		while [ "$_i" -lt 15 ]; do
			_st=$(getprop init.svc.vendor.audio-hal)
			if [ "$_st" = "stopped" ] || [ -z "$_st" ]; then
				start vendor.audio-hal
			fi
			if [ "$(getprop init.svc.vendor.audio-hal)" = "running" ] &&
			   [ "$(getprop init.svc.audioserver)" = "running" ] &&
			   audio_flinger_ready &&
			   [ -n "$(hal_mode 2>/dev/null || true)" ]; then
				_hp1=$(service_pid vendor.audio-hal 2>/dev/null || true)
				sleep 1
				_hp2=$(service_pid vendor.audio-hal 2>/dev/null || true)
				if [ "$(getprop init.svc.vendor.audio-hal)" = "running" ] &&
				   [ "$(getprop init.svc.audioserver)" = "running" ] &&
				   [ -n "$(hal_mode 2>/dev/null || true)" ] &&
				   { [ -z "$_hp1" ] || [ "$_hp1" = "$_hp2" ]; }; then
					echo READY
					exit 0
				fi
			fi
			sleep 1
			_i=$((_i + 1))
		done
		echo READY_TIMEOUT
		exit 1
	' && [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "READY" ]
}

# Restore original DroidAudio mode AND HAL BYPASS state (performing 1 -> 3 toggle when
# original mode was 3/BYPASS and HAL dropped to AUTO after restart).
restore_original_audio_state() {
	if [ "$RECOVERY_ORIG_MODE" = "3" ] && [ "$RECOVERY_ORIG_HAL" = "BYPASS" ]; then
		_cur_m=$(get_device_digital_mode || true)
		_cur_h=$(get_device_hal_mode || true)
		if [ "$_cur_m" = "3" ] && [ "$_cur_h" = "BYPASS" ]; then
			return 0
		fi
		service_set_digital_mode_raw 1 || return 1
		[ "$REMOTE_RC" -eq 0 ] || return 1
		sleep 1
		service_set_digital_mode_raw 3 || return 1
		[ "$REMOTE_RC" -eq 0 ] || return 1
		sleep 1
		_cur_m=$(get_device_digital_mode || true)
		_cur_h=$(get_device_hal_mode || true)
		[ "$_cur_m" = "3" ] && [ "$_cur_h" = "BYPASS" ]
		return $?
	fi
	set_device_digital_mode "$RECOVERY_ORIG_MODE"
}

# Restart the paused watcher daemon if it was running before recovery.
# Arg $1: emergency=0 (normal run_recovery path: logs warn to summary) | emergency=1 (cleanup trap: stderr only).
restart_watcher_if_needed() {
	_emerg="${1:-0}"
	if [ "$RECOVERY_WATCHER_WAS_RUNNING" != 1 ]; then
		return 0
	fi
	RECOVERY_WATCHER_WAS_RUNNING=0
	adb_remote_compat_rc 0 "
		_hp=\$(service_pid vendor.audio-hal 2>/dev/null || true)
		if [ -z \"\$_hp\" ] && [ $(sh_quote "$RECOVERY_ORIG_MODE") != '3' ]; then
			echo NO_PID_NON_PASSTHROUGH
			exit 0
		fi
		(
			cd / 2>/dev/null || true
			trap '' HUP
			exec /system/bin/sh \"\$MODDIR/service.sh\" --watch \"\$_hp\"
		) </dev/null >/dev/null 2>&1 &
		_i=0
		while [ \"\$_i\" -lt 5 ]; do
			if [ -f \"\$WATCHER_PID_FILE\" ]; then
				read -r _rb _rp _rs < \"\$WATCHER_PID_FILE\" 2>/dev/null || true
				if is_valid_pid \"\$_rp\" && watcher_pid_matches \"\$_rp\" \"\$_rs\"; then
					printf 'STARTED|%s\n' \"\$_hp\"
					exit 0
				fi
			fi
			sleep 1
			_i=\$((_i + 1))
		done
		printf 'STARTED_NO_PIDFILE|%s\n' \"\$_hp\"
	" || true
	_wmsg=""
	case "$REMOTE_RC:$REMOTE_OUT" in
	0:STARTED\|*) return 0 ;;
	0:NO_PID_NON_PASSTHROUGH)
		_wmsg="Skipped restarting watcher: vendor.audio-hal PID unavailable (avoiding boot-retry override of mode=$RECOVERY_ORIG_MODE)"
		;;
	*)
		_wmsg="Watcher restart did not confirm live watcher.pid (${REMOTE_OUT:-rc=$REMOTE_RC})"
		;;
	esac
	if [ "$_emerg" = 1 ]; then
		echo "WARN: $_wmsg" >&2
	else
		warn "$_wmsg"
	fi
}

# Run recovery teardown explicitly before returning from run_recovery() so HAL/audio/watcher
# restoration completes and logs into summary.txt BEFORE --pull-blobs and == Summary ==.
finish_recovery_restore() {
	if [ "$RECOVERY_HAL_STOPPED" = 1 ]; then
		if wait_hal_ready; then
			RECOVERY_HAL_STOPPED=0
		else
			fail "Failed to bring vendor.audio-hal back to ready state during recovery teardown"
			RECOVERY_HAL_STOPPED=0
		fi
	fi
	if [ "$RECOVERY_RESTORE_ARMED" = 1 ] && [ -n "$RECOVERY_ORIG_MODE" ]; then
		if restore_original_audio_state; then
			pass "Verified original audio state restored (DroidAudio=$RECOVERY_ORIG_MODE, HAL=${RECOVERY_ORIG_HAL:-unknown})"
		else
			fail "Failed to restore original audio state (DroidAudio=$RECOVERY_ORIG_MODE, HAL=${RECOVERY_ORIG_HAL:-unknown})"
		fi
		RECOVERY_RESTORE_ARMED=0
	fi
	restart_watcher_if_needed 0
}

# Emergency EXIT/signal safety net (never mutates summary.txt post-Summary or aborts under set -e).
cleanup() {
	if [ "$RECOVERY_HAL_STOPPED" = 1 ]; then
		wait_hal_ready || echo "WARN: cleanup could not bring vendor.audio-hal back to ready state" >&2
		RECOVERY_HAL_STOPPED=0
	fi
	if [ "$RECOVERY_RESTORE_ARMED" = 1 ] && [ -n "$RECOVERY_ORIG_MODE" ]; then
		restore_original_audio_state || echo "WARN: cleanup could not restore original audio state (mode=$RECOVERY_ORIG_MODE)" >&2
		RECOVERY_RESTORE_ARMED=0
	fi
	restart_watcher_if_needed 1 || true
	cleanup_state_err
	cleanup_remote_tmps
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

record_line() {
	_tag="$1"
	_msg=$(printf '%s\n' "$2" | redact_kptrs)
	emit_summary "$(printf '  %-4s  %s' "$_tag" "$_msg")"
}

pass() { PASS_COUNT=$((PASS_COUNT + 1)); record_line "PASS" "$1"; }
fail() { FAIL_COUNT=$((FAIL_COUNT + 1)); record_line "FAIL" "$1"; }
warn() { WARN_COUNT=$((WARN_COUNT + 1)); record_line "WARN" "$1"; }
skip() { SKIP_COUNT=$((SKIP_COUNT + 1)); record_line "SKIP" "$1"; }

section() {
	emit_summary "$(printf '\n== %s ==' "$1")"
}

platform_supported() {
	_pair="$1"
	set -f
	for _line in $SUPPORTED_PLATFORMS; do
		if [ "$_line" = "$_pair" ]; then
			set +f
			return 0
		fi
	done
	set +f
	return 1
}

get_device_digital_mode() {
	adb_remote_rc best 0 "/system/bin/service call $(sh_quote "$DROIDAUDIO") $DROIDAUDIO_CALL_GET" || return 1
	[ "$REMOTE_RC" -eq 0 ] || return 1
	_hex=$(printf '%s\n' "$REMOTE_OUT" | tr '\r\n\t' '   ' | { cat; printf '\n'; } |
		sed -n "$DROIDAUDIO_PARCEL_SED")
	case "$_hex" in
	[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
		printf '%d\n' "$((0x$_hex))"
		return 0
		;;
	*)
		return 1
		;;
	esac
}

set_device_digital_mode() {
	_target_mode="$1"
	service_set_digital_mode_raw "$_target_mode" || return 1
	[ "$REMOTE_RC" -eq 0 ] || return 1
	_readback=$(get_device_digital_mode || true)
	[ "$_readback" = "$_target_mode" ]
}

parse_hal_mode() {
	sed -n "$HAL_MODE_SED" "$@" | head -n 1
}

get_device_hal_mode() {
	adb_remote_rc best 0 "dumpsys media.audio_flinger" || return 1
	[ "$REMOTE_RC" -eq 0 ] || return 1
	printf '%s\n' "$REMOTE_OUT" | parse_hal_mode
}

# Structural audio_policy_configuration.xml validation on host awk using shared POLICY_VALIDATE_AWK.
validate_policy_xml_host() {
	awk "$POLICY_VALIDATE_AWK"
}

capture_edid_telemetry() {
	_edid_out="$OUT_DIR/edid_info.txt"
	# shellcheck disable=SC2016
	adb_remote_rc best 0 '
		for _p in \
			/proc/asound/cards \
			/sys/class/amhdmitx/amhdmitx0/aud_cap \
			/sys/class/amhdmitx/amhdmitx0/rawedid \
			/sys/class/amhdmitx/amhdmitx0/disp_cap
		do
			printf "=== %s ===\n" "$_p"
			cat "$_p" 2>/dev/null || echo "<unavailable>"
			printf "\n"
		done
	' || true
	if [ "$REMOTE_RC" -ge 124 ]; then
		fail "Could not capture HDMI EDID & sound card telemetry (rc=$REMOTE_RC)"
		return 0
	fi
	printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$_edid_out"
	EDID_CAPTURED=1

	_edid_only=$(awk '/^=== \/sys\/class\/amhdmitx\//{p=1; next} p && !/^===/{print}' < "$_edid_out")
	if printf '%s\n' "$_edid_only" | grep -qE '[0-9a-fA-F]{8}|LPCM|TrueHD|DTS|AC-3|2160p|1080p'; then
		pass "Captured HDMI EDID & sound card telemetry -> $_edid_out"
	else
		warn "Captured $_edid_out, but HDMI TX EDID nodes were empty or unreadable (TV/AVR off or non-root?)"
	fi
}

# Stream logcat -d through a POSIX ERE filter with a fail-closed sentinel and bounded tail (read-only, zero temp files).
# Args: <grep_flags> <pattern> <tail_lines>
capture_logcat_filtered() {
	_lc_flags="$1"
	_lc_pat="$2"
	_lc_tail="$3"
	adb_remote_rc root 0 "
		{ logcat -d 2>/dev/null || printf '\n__ONN_LOGCAT_FAIL__\n'; } |
			grep $_lc_flags $(sh_quote "${_lc_pat}|^__ONN_LOGCAT_FAIL__\$") |
			tail -n $_lc_tail
	" || return 1
	[ "$REMOTE_RC" -eq 0 ] || return 1
	if printf '%s\n' "$REMOTE_OUT" | grep -q '^__ONN_LOGCAT_FAIL__$'; then
		REMOTE_RC=1
		return 1
	fi
	return 0
}

# Shared remote module-integrity probe (checks intermediate bin/ and common/ dirs for symlinks too).
# Sets MOD_DIR_OK, MOD_DISABLED, MOD_REMOVED, MOD_PATCHER_OK, MOD_SCRIPTS_OK, MOD_COMMON_OK, MOD_LEGACY_HAL.
probe_module_integrity() {
	MOD_DIR_OK=0
	MOD_DISABLED=0
	MOD_REMOVED=0
	MOD_PATCHER_OK=0
	MOD_SCRIPTS_OK=0
	MOD_COMMON_OK=0
	MOD_LEGACY_HAL=0

	adb_remote_rc root 0 "
		_mp=$(sh_quote "$MOD_PATH")
		_dir=0; _dis=0; _rem=0; _pat=0; _scr=0; _com=0; _leg=0
		if [ -d \"\$_mp\" ] && [ ! -L \"\$_mp\" ]; then
			_dir=1
			[ -f \"\$_mp/disable\" ] && _dis=1
			[ -f \"\$_mp/remove\" ] && _rem=1
			if [ -d \"\$_mp/bin\" ] && [ ! -L \"\$_mp/bin\" ] &&
			   [ -f \"\$_mp/bin/elf_patcher\" ] && [ ! -L \"\$_mp/bin/elf_patcher\" ] && [ -x \"\$_mp/bin/elf_patcher\" ]; then
				_pat=1
			fi
			_scr=1
			for _s in service.sh action.sh uninstall.sh; do
				if [ ! -f \"\$_mp/\$_s\" ] || [ -L \"\$_mp/\$_s\" ] || [ ! -x \"\$_mp/\$_s\" ]; then
					_scr=0
					break
				fi
			done
			if [ -d \"\$_mp/common\" ] && [ ! -L \"\$_mp/common\" ] &&
			   [ -f \"\$_mp/common/compat.sh\" ] && [ ! -L \"\$_mp/common/compat.sh\" ] &&
			   [ -f \"\$_mp/common/constants.sh\" ] && [ ! -L \"\$_mp/common/constants.sh\" ]; then
				_com=1
			fi
			for _f in audio.primary.amlogic.patched.so audio.primary.amlogic.patched.us.so; do
				if [ -e \"\$_mp/hal/\$_f\" ] || [ -L \"\$_mp/hal/\$_f\" ]; then
					_leg=1
					break
				fi
			done
		fi
		printf '%d|%d|%d|%d|%d|%d|%d\n' \"\$_dir\" \"\$_dis\" \"\$_rem\" \"\$_pat\" \"\$_scr\" \"\$_com\" \"\$_leg\"
	" || return 1
	[ "$REMOTE_RC" -eq 0 ] || return 1

	case "$REMOTE_OUT" in
	[01]\|[01]\|[01]\|[01]\|[01]\|[01]\|[01])
		IFS='|' read -r MOD_DIR_OK MOD_DISABLED MOD_REMOVED MOD_PATCHER_OK MOD_SCRIPTS_OK MOD_COMMON_OK MOD_LEGACY_HAL <<EOF
$REMOTE_OUT
EOF
		return 0
		;;
	*)
		return 1
		;;
	esac
}

# Validate running watcher.pid (strictly matching compat.sh watcher_pid_matches: requires boot_id, uid 0, cmdline, AND numeric start_time).
probe_watcher_status() {
	adb_remote_rc root 0 "
		_wf=$(sh_quote "$STATE_DIR/watcher.pid")
		[ -f \"\$_wf\" ] || { echo NO_FILE; exit 0; }
		_cur_boot=\$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)
		[ -n \"\$_cur_boot\" ] || { echo NO_BOOT_ID; exit 0; }
		read -r _wb _wp _ws < \"\$_wf\" 2>/dev/null || { echo BAD_FMT; exit 0; }
		case \"\$_wp\" in '' | *[!0-9]*) echo BAD_PID; exit 0 ;; esac
		[ \"\$_wp\" -gt 1 ] || { echo BAD_PID; exit 0; }
		case \"\$_ws\" in '' | *[!0-9]*) echo BAD_START; exit 0 ;; esac
		[ \"\$_wb\" = \"\$_cur_boot\" ] || { echo STALE_BOOT; exit 0; }
		kill -0 \"\$_wp\" 2>/dev/null || { echo DEAD_PID; exit 0; }
		grep -q '^Uid:[[:space:]]*0[[:space:]]' \"/proc/\$_wp/status\" 2>/dev/null || { echo NONROOT_PID; exit 0; }
		tr '\\0' ' ' < \"/proc/\$_wp/cmdline\" 2>/dev/null | grep -qF $(sh_quote "$MOD_PATH/service.sh --watch") || { echo WRONG_CMD; exit 0; }
		_cur_st=\$(sed -n 's/.*) //p' \"/proc/\$_wp/stat\" 2>/dev/null | cut -d' ' -f20)
		[ -n \"\$_cur_st\" ] && [ \"\$_cur_st\" = \"\$_ws\" ] || { echo START_MISMATCH; exit 0; }
		printf 'OK|%s\n' \"\$_wp\"
	" && [ "$REMOTE_RC" -eq 0 ]
}

check_adb_and_root() {
	section "Connection & Environment"
	if ! command -v "$ADB" >/dev/null 2>&1; then
		echo "ERROR: $ADB not found in PATH" >&2
		exit 1
	fi
	STATE_ERR_FILE="$OUT_DIR/.adb_state.err"
	refuse_symlink "$STATE_ERR_FILE"
	if ! _state=$(adb_cmd get-state </dev/null 2>"$STATE_ERR_FILE"); then
		_state_err=$(cat "$STATE_ERR_FILE" 2>/dev/null || true)
		cleanup_state_err
		echo "ERROR: ADB device unavailable ($_state_err)" >&2
		exit 1
	fi
	cleanup_state_err
	_state=$(printf '%s\n' "$_state" | tr -d '\r\n')
	if [ "$_state" != "device" ]; then
		echo "ERROR: ADB state is '$_state' (expected 'device')" >&2
		exit 1
	fi
	pass "ADB device connected (state=$_state${ADB_SERIAL:+, serial=$ADB_SERIAL})"

	ROOT_MODE="none"
	if adb_exec shell 0 'id -u' && [ "$ADB_OUT" = "0" ]; then
		ROOT_MODE="direct"
	elif adb_exec shell 0 "su -c 'id -u'" && [ "$ADB_OUT" = "0" ]; then
		ROOT_MODE="su_c"
	elif adb_exec shell 0 "su 0 sh -c 'id -u'" && [ "$ADB_OUT" = "0" ]; then
		ROOT_MODE="su_0"
	fi

	if [ "$ROOT_MODE" = "none" ]; then
		warn "Root shell (su) not available; root-only checks will be skipped"
	else
		pass "Root access verified (mode=$ROOT_MODE)"
	fi

	DEV_DEVICE=""; DEV_MODEL=""; DEV_FP=""; DEV_KERNEL=""
	# shellcheck disable=SC2016
	if adb_exec shell 0 'printf "%s\n%s\n%s\n%s\n" "$(getprop ro.product.device)" "$(getprop ro.product.model)" "$(getprop ro.build.fingerprint)" "$(uname -r)"'; then
		{
			IFS= read -r DEV_DEVICE || true
			IFS= read -r DEV_MODEL || true
			IFS= read -r DEV_FP || true
			IFS= read -r DEV_KERNEL || true
		} <<EOF
$ADB_OUT
EOF
	fi
	{
		printf 'device=%s\n' "$DEV_DEVICE"
		printf 'model=%s\n' "$DEV_MODEL"
		printf 'fingerprint=%s\n' "$DEV_FP"
		printf 'kernel=%s\n' "$DEV_KERNEL"
		printf 'root_mode=%s\n' "$ROOT_MODE"
	} | write_report_file "$OUT_DIR/device_info.txt"

	if platform_supported "$DEV_DEVICE|$DEV_KERNEL"; then
		pass "Platform supported: device=$DEV_DEVICE kernel=$DEV_KERNEL"
	else
		fail "Unsupported platform: device=$DEV_DEVICE kernel=$DEV_KERNEL"
	fi
}

# Shared dry-run helper for check-hal/patch-hal and check-amladecs/patch-amladecs.
# Args: <exec_mode: root|shell> <rpatcher> <label> <check_subcmd> <patch_subcmd> <target_path> <tmp_out> <is_fatal:0|1>
dry_run_patch_elf() {
	_dr_mode="$1"
	_dr_bin="$2"
	_dr_lbl="$3"
	_dr_chk="$4"
	_dr_pat="$5"
	_dr_tgt="$6"
	_dr_tmp="$7"
	_dr_fatal="$8"

	adb_remote_rc "$_dr_mode" 1 "$(sh_quote "$_dr_bin") $_dr_chk $(sh_quote "$_dr_tgt")" || true
	case "$REMOTE_RC:$REMOTE_OUT" in
	0:stock)
		pass "elf_patcher $_dr_chk: stock ($_dr_tgt)"
		adb_remote_rc "$_dr_mode" 1 "
			_pout=\$($(sh_quote "$_dr_bin") $_dr_pat $(sh_quote "$_dr_tgt") $(sh_quote "$_dr_tmp") 2>&1)
			_prc=\$?
			if [ \"\$_prc\" -eq 0 ]; then
				_chk=\$($(sh_quote "$_dr_bin") $_dr_chk $(sh_quote "$_dr_tmp") 2>&1)
				_crc=\$?
				_s1=\$(sha256sum $(sh_quote "$_dr_tgt") 2>/dev/null | cut -d' ' -f1)
				_s2=\$(sha256sum $(sh_quote "$_dr_tmp") 2>/dev/null | cut -d' ' -f1)
				printf 'OK|%s|%s|%s\n' \"\$_chk\" \"\$_s1\" \"\$_s2\"
				exit \"\$_crc\"
			else
				printf 'ERR|%s|%s\n' \"\$_prc\" \"\$_pout\"
				exit \"\$_prc\"
			fi
		" || true
		case "$REMOTE_RC:$REMOTE_OUT" in
		0:OK\|patched\|*)
			IFS='|' read -r _ _ _s1 _s2 <<EOF
$REMOTE_OUT
EOF
			pass "elf_patcher $_dr_pat dry-run succeeded (re-check=patched)"
			printf '%s_stock_sha256=%s\n%s_patched_sha256=%s\n' "$_dr_lbl" "$_s1" "$_dr_lbl" "$_s2" |
				append_report_file "$OUT_DIR/device_info.txt"
			;;
		*)
			if [ "$_dr_fatal" = "1" ] || [ "$REMOTE_RC" -ge 124 ]; then
				fail "elf_patcher $_dr_pat dry-run failed (rc=$REMOTE_RC): $REMOTE_OUT"
			else
				warn "elf_patcher $_dr_pat dry-run failed (rc=$REMOTE_RC): $REMOTE_OUT"
			fi
			;;
		esac
		;;
	0:patched)
		pass "elf_patcher $_dr_chk: already patched ($_dr_tgt)"
		;;
	4:*)
		if [ "$_dr_lbl" = "hal" ]; then
			fail "Audio HAL lacks TrueHD passthrough switch (exit 4): $REMOTE_OUT"
		elif [ "$_dr_fatal" = "1" ]; then
			fail "elf_patcher $_dr_chk failed (rc=$REMOTE_RC): $REMOTE_OUT"
		else
			warn "$_dr_tgt not compatible with $_dr_pat (rc=$REMOTE_RC: $REMOTE_OUT); DTS Core fallback"
		fi
		;;
	*)
		if [ "$_dr_fatal" = "1" ] || [ "$REMOTE_RC" -ge 124 ]; then
			fail "elf_patcher $_dr_chk failed (rc=$REMOTE_RC): $REMOTE_OUT"
		else
			warn "$_dr_tgt not compatible with $_dr_pat (rc=$REMOTE_RC: $REMOTE_OUT); DTS Core fallback"
		fi
		;;
	esac
}

# Stage local module/bin/elf_patcher safely on device for preflight dry-runs.
# Sets _DRY_MODE, _DRY_DIR, _RPATCHER and returns 0 on success.
stage_remote_patcher() {
	_DRY_MODE=""
	_DRY_DIR=""
	_RPATCHER=""

	if ! adb_remote_rc shell 0 'mktemp -d /data/local/tmp/onn_verify.XXXXXX' ||
	   [ "$REMOTE_RC" -ne 0 ] || ! is_valid_tmp_under "/data/local/tmp/onn_verify." "$REMOTE_OUT"; then
		fail "Could not create safe remote temp dir in /data/local/tmp (got: '$REMOTE_OUT')"
		return 1
	fi
	REMOTE_SHELL_TMP="$REMOTE_OUT"
	_staged_shell="$REMOTE_SHELL_TMP/elf_patcher"

	if ! _push_err=$(adb_cmd push "$LOCAL_PATCHER" "$_staged_shell" </dev/null 2>&1); then
		fail "Failed to push elf_patcher to device: $_push_err"
		return 1
	fi

	if [ "$ROOT_MODE" = "none" ]; then
		adb_exec shell 0 "chmod 0700 $(sh_quote "$_staged_shell")" || true
		_DRY_MODE="shell"
		_DRY_DIR="$REMOTE_SHELL_TMP"
		_RPATCHER="$_staged_shell"
		return 0
	fi

	# Prevent shell (UID 2000) -> root (UID 0) TOCTOU: copy into 0700 root:root /data/adb/onn_verify.*,
	# immediately delete shell staging dir, and verify SHA-256 matches local binary before exec as root.
	_local_sha=$(host_sha256 "$LOCAL_PATCHER" || true)
	if [ -z "$_local_sha" ]; then
		fail "Could not compute local SHA-256 of $LOCAL_PATCHER"
		return 1
	fi
	if ! adb_remote_rc root 0 "
		_src=$(sh_quote "$_staged_shell")
		[ -f \"\$_src\" ] && [ ! -L \"\$_src\" ] || exit 1
		_rd=\$(mktemp -d /data/adb/onn_verify.XXXXXX) || exit 1
		chmod 0700 \"\$_rd\"
		cp -- \"\$_src\" \"\$_rd/elf_patcher\" || { rm -rf -- \"\$_rd\"; exit 1; }
		chmod 0700 \"\$_rd/elf_patcher\"
		_rsha=\$(sha256sum \"\$_rd/elf_patcher\" 2>/dev/null | cut -d' ' -f1)
		printf '%s|%s\n' \"\$_rd\" \"\$_rsha\"
	" || [ "$REMOTE_RC" -ne 0 ]; then
		fail "Failed to stage elf_patcher into root-owned /data/adb dir (rc=$REMOTE_RC)"
		return 1
	fi
	_cand_rd=""
	_cand_sha=""
	IFS='|' read -r _cand_rd _cand_sha <<EOF
$REMOTE_OUT
EOF

	# Immediately remove unprivileged staging dir now that root has its private copy
	adb_exec shell 0 "rm -rf -- $(sh_quote "$REMOTE_SHELL_TMP")" || true
	REMOTE_SHELL_TMP=""

	if ! is_valid_tmp_under "/data/adb/onn_verify." "$_cand_rd"; then
		fail "Could not create safe root temp dir in /data/adb (got: '$_cand_rd')"
		return 1
	fi
	REMOTE_ROOT_TMP="$_cand_rd"
	if [ "$_cand_sha" != "$_local_sha" ]; then
		fail "Root-staged elf_patcher SHA-256 mismatch (expected $_local_sha, got ${_cand_sha:-empty})"
		return 1
	fi

	_DRY_MODE="root"
	_DRY_DIR="$REMOTE_ROOT_TMP"
	_RPATCHER="$REMOTE_ROOT_TMP/elf_patcher"
	return 0
}

check_t9015_dry_run() {
	_t_mode="$1"
	_t_bin="$2"

	adb_remote_rc "$_t_mode" 1 "$(sh_quote "$_t_bin") find-t9015-offset $(sh_quote "$DEFAULT_T9015_KO")" || true
	if [ "$REMOTE_RC" -ne 0 ] || ! is_hex_offset "$REMOTE_OUT"; then
		fail "elf_patcher find-t9015-offset failed (rc=$REMOTE_RC): $REMOTE_OUT"
		return 0
	fi
	pass "elf_patcher find-t9015-offset: $REMOTE_OUT ($DEFAULT_T9015_KO)"
	printf 't9015_play_off=%s\n' "$REMOTE_OUT" | append_report_file "$OUT_DIR/device_info.txt"

	adb_remote_rc "$_t_mode" 0 "
		_is_va() {
			[ \"\${#1}\" -eq 18 ] || return 1
			case \"\$1\" in
			0[xX][fF][fF][fF][fF][89a-fA-F]*[08]) ;;
			*) return 1 ;;
			esac
			case \"\${1#??}\" in
			*[!0-9a-fA-F]*) return 1 ;;
			esac
			return 0
		}
		_live=\$(cat /sys/module/amlogic_snd_codec_t9015/sections/.data 2>/dev/null || true)
		_src=synthetic
		_base=0xffffffc001000000
		if _is_va \"\$_live\"; then
			_base=\"\$_live\"
			_src=live
		fi
		_adj=\$($(sh_quote "$_t_bin") find-t9015-offset $(sh_quote "$DEFAULT_T9015_KO") \"\$_base\" 2>/dev/null)
		_rc=\$?
		if [ \"\$_rc\" -eq 0 ] && _is_va \"\$_adj\"; then
			printf 'OK|%s\n' \"\$_src\"
		else
			echo ERR
		fi
	" || true
	case "$REMOTE_RC:$REMOTE_OUT" in
	0:OK\|*) pass "elf_patcher find-t9015-offset 64-bit kernel VA validated (${REMOTE_OUT#OK|} base)" ;;
	*)       fail "elf_patcher find-t9015-offset 64-bit VA check failed (${REMOTE_OUT:-rc=$REMOTE_RC})" ;;
	esac
}

run_preflight() {
	section "Pre-Flash Checks & On-Device ELF Patcher Dry-Run"

	# 1. Upstream module conflict & install/runtime prerequisites (root-only checks skip cleanly if unrooted)
	if [ "$ROOT_MODE" = "none" ]; then
		skip "Upstream module conflict & root-manager tool checks (requires root)"
	else
		if adb_remote_rc root 0 "
			_hits=''
			for _d in /data/adb/modules/$(sh_quote "$UPSTREAM_MOD_ID") /data/adb/modules_update/$(sh_quote "$UPSTREAM_MOD_ID"); do
				if [ -d \"\$_d\" ] && [ ! -f \"\$_d/disable\" ] && [ ! -f \"\$_d/remove\" ]; then
					_hits=\"\${_hits}\$_d \"
				fi
			done
			if [ -n \"\$_hits\" ]; then printf 'CONFLICT|%s\n' \"\$_hits\"; else echo NONE; fi
		" && [ "$REMOTE_RC" -eq 0 ]; then
			case "$REMOTE_OUT" in
			NONE)        pass "No conflicting upstream module ($UPSTREAM_MOD_ID) active" ;;
			CONFLICT\|*) fail "Conflicting upstream module active: ${REMOTE_OUT#CONFLICT|}" ;;
			*)           fail "Unexpected upstream conflict probe output: $REMOTE_OUT" ;;
			esac
		else
			fail "Could not check upstream module conflict (rc=$REMOTE_RC)"
		fi

		# Probe manager busybox + resetprop (strictly mirroring compat.sh's locked-PATH & trusted MAGISKTMP model)
		if adb_remote_rc root 0 "
			_is_trusted_mtmp() {
				case \"\$1\" in '' | *..* | *:* | *[[:space:]]*) return 1 ;; esac
				if [ -x /system/bin/readlink ]; then
					_c=\$(/system/bin/readlink -f -- \"\$1\" 2>/dev/null || true)
				else
					_c=\$(readlink -f -- \"\$1\" 2>/dev/null || true)
				fi
				case \"\$_c\" in
				/debug_ramdisk | /sbin) ;;
				/dev/*/*) return 1 ;;
				/dev/[!/.]*) ;;
				*) return 1 ;;
				esac
				[ -d \"\$_c\" ] && [ -f \"\$_c/resetprop\" ] && [ -x \"\$_c/resetprop\" ]
			}
			_bb_ok=0; _rp_ok=0; _mtmp_found=''
			for _d in $MANAGER_BIN_DIRS; do
				[ -f \"\$_d/busybox\" ] && [ -x \"\$_d/busybox\" ] && _bb_ok=1
				[ -f \"\$_d/resetprop\" ] && [ -x \"\$_d/resetprop\" ] && _rp_ok=1
			done
			for _rp in /debug_ramdisk/resetprop /sbin/resetprop /system/bin/resetprop /vendor/bin/resetprop; do
				[ -f \"\$_rp\" ] && [ -x \"\$_rp\" ] && _rp_ok=1
			done
			if [ \"\$_rp_ok\" = 0 ]; then
				for _mb in /debug_ramdisk/magisk /sbin/magisk /system/bin/magisk; do
					if [ -f \"\$_mb\" ] && [ -x \"\$_mb\" ]; then
						_mtmp=\$(\"\$_mb\" --path 2>/dev/null || true)
						if _is_trusted_mtmp \"\$_mtmp\"; then _mtmp_found=\"\$_mtmp\"; _rp_ok=1; break; fi
					fi
				done
			fi
			if [ \"\$_rp_ok\" = 0 ]; then
				_pm=\$(command -v magisk 2>/dev/null || true)
				case \"\$_pm\" in
				/debug_ramdisk/magisk | /sbin/magisk | /dev/[!/.]*/magisk)
					case \"\$_pm\" in
					/dev/*/*/magisk) ;;
					*)
						if [ -f \"\$_pm\" ] && [ -x \"\$_pm\" ]; then
							_mtmp=\$(\"\$_pm\" --path 2>/dev/null || true)
							if _is_trusted_mtmp \"\$_mtmp\"; then _mtmp_found=\"\$_mtmp\"; _rp_ok=1; fi
						fi
						;;
					esac
					;;
				esac
			fi
			if [ \"\$_rp_ok\" = 0 ]; then
				PATH=\"\${_mtmp_found:+\$_mtmp_found:}/system/bin:/vendor/bin:/sbin:/debug_ramdisk:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk\"
				_path_rp=\$(command -v resetprop 2>/dev/null || true)
				case \"\$_path_rp\" in
				/*) [ -f \"\$_path_rp\" ] && [ -x \"\$_path_rp\" ] && _rp_ok=1 ;;
				esac
			fi
			if [ \"\$_bb_ok\" = 1 ] && [ \"\$_rp_ok\" = 1 ]; then echo OK
			elif [ \"\$_bb_ok\" = 0 ]; then echo NO_BUSYBOX
			else echo NO_RESETPROP; fi
		" && [ "$REMOTE_RC" -eq 0 ]; then
			case "$REMOTE_OUT" in
			OK)           pass "Root manager tools available (busybox + resetprop)" ;;
			NO_BUSYBOX)   fail "Manager busybox not found in $MANAGER_BIN_DIRS" ;;
			NO_RESETPROP) fail "resetprop not found in root manager, trusted MAGISKTMP, or system paths" ;;
			*)            fail "Unexpected root-tool check output: $REMOTE_OUT" ;;
			esac
		else
			fail "Could not probe manager busybox/resetprop (rc=$REMOTE_RC)"
		fi

		if adb_remote_rc root 0 '
			[ -r /sys/module/amlogic_snd_codec_t9015/sections/.data ] || { echo NO_T9015_SYSFS; exit 0; }
			grep -q AMLAUGESOUND /proc/asound/cards 2>/dev/null || { echo NO_SOUNDCARD; exit 0; }
			echo OK
		' && [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "OK" ]; then
			pass "Runtime kernel/audio prerequisites ready (T9015 sysfs + AMLAUGESOUND)"
		else
			fail "Runtime kernel/audio prerequisite failed (${REMOTE_OUT:-rc=$REMOTE_RC})"
		fi

		if _da_pre=$(get_device_digital_mode); then
			pass "DroidAudio service responding (current mode=$_da_pre)"
		else
			fail "DroidAudio service ($DROIDAUDIO) did not answer call $DROIDAUDIO_CALL_GET"
		fi
	fi

	# 2. Local elf_patcher binary validation + safe staging + dry-runs (clean up temp dirs right after dry-run)
	_patcher_ready=0
	if [ ! -f "$LOCAL_PATCHER" ] || [ -L "$LOCAL_PATCHER" ]; then
		fail "Local patcher missing or symlink: $LOCAL_PATCHER (run src/patcher/build.sh)"
	elif command -v "$PYTHON" >/dev/null 2>&1 && [ -f "$REPO_ROOT/build-zip.py" ]; then
		if _ver_err=$("$PYTHON" "$REPO_ROOT/build-zip.py" --verify-patcher "$LOCAL_PATCHER" 2>&1); then
			pass "Local module/bin/elf_patcher validated as static ARMv7 ET_EXEC"
			_patcher_ready=1
		else
			fail "Local module/bin/elf_patcher validation failed: $_ver_err"
		fi
	else
		warn "$PYTHON or build-zip.py not found; skipping local ELF header pre-check"
		_patcher_ready=1
	fi

	if [ "$_patcher_ready" = 1 ] && stage_remote_patcher; then
		dry_run_patch_elf "$_DRY_MODE" "$_RPATCHER" "hal" "check-hal" "patch-hal" \
			"$DEFAULT_AUDIO_HAL" "$_DRY_DIR/hal_patched.so" 1
		dry_run_patch_elf "$_DRY_MODE" "$_RPATCHER" "amladecs" "check-amladecs" "patch-amladecs" \
			"$DEFAULT_AMLADECS" "$_DRY_DIR/amladecs_patched.so" 0
		check_t9015_dry_run "$_DRY_MODE" "$_RPATCHER"
	fi
	cleanup_remote_tmps

	# 3. Policy, aml_audio_config.json, and TvSettings APK compatibility
	if adb_remote_rc best 0 "grep -q '<surroundSound>' $(sh_quote "$DEFAULT_POLICY") && echo YES" &&
	   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "YES" ]; then
		pass "Audio policy has <surroundSound> ($DEFAULT_POLICY)"
	else
		fail "Audio policy missing <surroundSound> or unreadable ($DEFAULT_POLICY)"
	fi

	adb_remote_rc best 0 "
		if grep -q Passthrough_Audio_Config $(sh_quote "$DEFAULT_AML_CONFIG") 2>/dev/null; then
			echo PASSTHROUGH
		else
			sha256sum $(sh_quote "$DEFAULT_AML_CONFIG") 2>/dev/null | cut -d' ' -f1
		fi
	" || true
	if [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "PASSTHROUGH" ]; then
		pass "Audio HAL config already has Passthrough_Audio_Config"
	elif [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "$AML_CONFIG_STOCK_SHA256" ]; then
		pass "Audio HAL config matches stock SHA-256"
	else
		fail "Audio HAL config mismatch (got: ${REMOTE_OUT:-unreadable})"
	fi

	adb_remote_rc best 0 "sha256sum $(sh_quote "$DEFAULT_TVSETTINGS_APK") 2>/dev/null | cut -d' ' -f1" || true
	if [ "$REMOTE_RC" -ge 124 ]; then
		fail "Could not hash TvSettingsTwoPanel.apk (rc=$REMOTE_RC)"
	elif [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "$TVSETTINGS_SHA256" ]; then
		pass "TvSettingsTwoPanel.apk matches settings overlay SHA-256"
	else
		warn "TvSettingsTwoPanel.apk SHA-256 differs (${REMOTE_OUT:-unreadable}); settings overlay will auto-disable safely"
	fi

	# 4. Capture HDMI EDID & audio cards (PR #4 readiness)
	capture_edid_telemetry
}

run_postflash() {
	section "Post-Flash & Runtime Verification (Read-Only)"

	if [ "$ROOT_MODE" = "none" ]; then
		fail "Post-flash verification requires root access (su)"
		return 0
	fi

	# 1. Granular module integrity & legacy HAL absence (LEGACY_HAL never masks elf_patcher/compat_check!)
	if ! probe_module_integrity; then
		fail "Module integrity probe failed (rc=$REMOTE_RC): $REMOTE_OUT"
	elif [ "$MOD_DIR_OK" != 1 ]; then
		fail "Module directory missing or symlink at $MOD_PATH"
	else
		_mod_issues=0
		if [ "$MOD_DISABLED" = 1 ]; then
			fail "Module is disabled ($MOD_PATH/disable exists)"
			_mod_issues=1
		fi
		if [ "$MOD_REMOVED" = 1 ]; then
			fail "Module is flagged for removal ($MOD_PATH/remove exists)"
			_mod_issues=1
		fi
		if [ "$MOD_PATCHER_OK" != 1 ]; then
			fail "$MOD_PATH/bin/elf_patcher missing, symlink, or not executable"
			_mod_issues=1
		fi
		if [ "$MOD_SCRIPTS_OK" != 1 ]; then
			fail "Module entrypoint scripts missing, symlink, or not executable (expected 0755)"
			_mod_issues=1
		fi
		if [ "$MOD_COMMON_OK" != 1 ]; then
			fail "Module common library missing or symlink ($MOD_PATH/common/)"
			_mod_issues=1
		fi
		if [ "$MOD_LEGACY_HAL" = 1 ]; then
			fail "Legacy pre-patched HAL blob still present in $MOD_PATH/hal/"
			_mod_issues=1
		fi
		if [ "$_mod_issues" = 0 ]; then
			pass "Module installed cleanly (bin/elf_patcher & scripts executable; no legacy HAL blobs)"
		fi
	fi

	# Capture module.prop and kptr-redacted apply.log (read-only)
	if adb_remote_rc root 0 "cat $(sh_quote "$MOD_PATH/module.prop") 2>/dev/null || true" && [ "$REMOTE_RC" -eq 0 ]; then
		printf '%s\n' "$REMOTE_OUT" | write_report_file "$OUT_DIR/module.prop"
	fi
	if adb_remote_rc root 0 "cat $(sh_quote "$STATE_DIR/apply.log") 2>/dev/null || true" && [ "$REMOTE_RC" -eq 0 ]; then
		printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/apply.log"
	fi

	# 2. State hygiene (explicit CLEAN sentinel so mid-run ADB drop fails closed)
	if adb_remote_rc root 0 "
		_s=''
		[ -f $(sh_quote "$STATE_DIR/apply.pending") ] && _s=\"\${_s}pending \"
		[ -f $(sh_quote "$STATE_DIR/failed_fingerprint") ] && _s=\"\${_s}failed_fp \"
		if [ -n \"\$_s\" ]; then printf 'DIRTY|%s\n' \"\$_s\"; else echo CLEAN; fi
	" && [ "$REMOTE_RC" -eq 0 ]; then
		case "$REMOTE_OUT" in
		CLEAN)    pass "No stale apply.pending or failed_fingerprint lockout" ;;
		DIRTY\|*) fail "Abnormal state files present in $STATE_DIR: ${REMOTE_OUT#DIRTY|}" ;;
		*)        fail "Unexpected state hygiene output: $REMOTE_OUT" ;;
		esac
	else
		fail "Could not check state hygiene in $STATE_DIR (rc=$REMOTE_RC)"
	fi

	# 3. Kernel helper t9015rate loaded + running audio services + redacted dmesg
	if adb_remote_rc root 0 "grep -q '^t9015rate ' /proc/modules && echo YES" &&
	   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "YES" ]; then
		pass "Kernel helper t9015rate is loaded (/proc/modules)"
	else
		fail "Kernel helper t9015rate is NOT loaded (/proc/modules)"
	fi
	if adb_remote_rc root 0 "dmesg 2>/dev/null | grep -i t9015 || true" && [ "$REMOTE_RC" -eq 0 ]; then
		printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/dmesg_t9015.txt"
	fi

	# shellcheck disable=SC2016
	if adb_remote_rc root 0 'printf "%s|%s\n" "$(getprop init.svc.vendor.audio-hal)" "$(getprop init.svc.audioserver)"' &&
	   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "running|running" ]; then
		pass "Audio services running (vendor.audio-hal + audioserver)"
	else
		fail "Audio services not both running (${REMOTE_OUT:-rc=$REMOTE_RC})"
	fi

	# 4. Effective files & mounts in PID 1 mount namespace (gated on verified non-symlink elf_patcher)
	_mounts=""
	_mounts_ok=0
	if adb_remote_rc root 0 'cat /proc/1/mounts 2>/dev/null' && [ "$REMOTE_RC" -eq 0 ] && [ -n "$REMOTE_OUT" ]; then
		_mounts="$REMOTE_OUT"
		_mounts_ok=1
		printf '%s\n' "$_mounts" | write_report_file "$OUT_DIR/proc_1_mounts.txt"
	else
		fail "Could not read /proc/1/mounts (rc=$REMOTE_RC)"
	fi

	if [ "$MOD_PATCHER_OK" = 1 ]; then
		if adb_remote_rc mntns 0 "$(sh_quote "$MOD_PATH/bin/elf_patcher") check-hal $(sh_quote "$DEFAULT_AUDIO_HAL")" &&
		   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "patched" ]; then
			pass "Effective audio HAL in PID 1 mntns verified patched"
		else
			fail "Effective audio HAL in PID 1 mntns is NOT patched (rc=$REMOTE_RC, out=${REMOTE_OUT:-empty})"
		fi
	else
		skip "Effective audio HAL check skipped (bin/elf_patcher failed safety validation)"
	fi

	# Fetch effective policy XML from PID 1 mntns and validate structurally using HOST awk
	# (stock Android 14 /system/bin does not ship awk).
	if adb_remote_rc mntns 0 "cat $(sh_quote "$DEFAULT_POLICY")" && [ "$REMOTE_RC" -eq 0 ]; then
		if printf '%s\n' "$REMOTE_OUT" | validate_policy_xml_host; then
			pass "Effective audio policy structurally valid (surroundSound, mixPorts, HDMI Out)"
		else
			fail "Effective audio policy failed structural validation (missing required TrueHD/DTS-HD sections)"
		fi
	else
		fail "Could not read effective audio policy in PID 1 mntns (rc=$REMOTE_RC)"
	fi

	if adb_remote_rc mntns 0 "grep -q Passthrough_Audio_Config $(sh_quote "$DEFAULT_AML_CONFIG") && echo YES" &&
	   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "YES" ]; then
		pass "Effective aml_audio_config.json enables Passthrough_Audio_Config"
	else
		fail "Effective aml_audio_config.json missing Passthrough_Audio_Config (rc=$REMOTE_RC)"
	fi

	# DTS-HD MA pair all-or-nothing check (fails closed if mounts or readlink unavailable; allows DTS Core fallback)
	if [ "$MOD_PATCHER_OK" = 1 ]; then
		_adecs_state=""
		if adb_remote_rc mntns 0 "$(sh_quote "$MOD_PATH/bin/elf_patcher") check-amladecs $(sh_quote "$DEFAULT_AMLADECS")" &&
		   [ "$REMOTE_RC" -eq 0 ]; then
			_adecs_state="$REMOTE_OUT"
		else
			_adecs_state="err:$REMOTE_RC"
		fi
		_adecs_canon=""
		_dts_canon=""
		_canon_ok=0
		if adb_remote_rc mntns 0 "
			_a=\$(readlink -f $(sh_quote "$DEFAULT_AMLADECS") 2>/dev/null || echo $(sh_quote "$DEFAULT_AMLADECS"))
			_d=\$(readlink -f $(sh_quote "$DEFAULT_DTS_LIB") 2>/dev/null || echo $(sh_quote "$DEFAULT_DTS_LIB"))
			printf '%s|%s\n' \"\$_a\" \"\$_d\"
		" && [ "$REMOTE_RC" -eq 0 ]; then
			IFS='|' read -r _adecs_canon _dts_canon <<EOF
$REMOTE_OUT
EOF
			[ -n "$_adecs_canon" ] && [ -n "$_dts_canon" ] && _canon_ok=1
		fi

		if [ "$_mounts_ok" != 1 ] || [ "$_canon_ok" != 1 ]; then
			fail "DTS-HD MA mount status could not be verified (mounts_ok=$_mounts_ok, canon_ok=$_canon_ok, libamladecs=$_adecs_state)"
		else
			_adecs_mounted=0
			_dts_mounted=0
			if printf '%s\n' "$_mounts" | grep -qF " $_adecs_canon "; then
				_adecs_mounted=1
			fi
			if printf '%s\n' "$_mounts" | grep -qF " $_dts_canon "; then
				_dts_mounted=1
			fi
			if [ "$_adecs_state" = "patched" ] && [ "$_dts_mounted" = 1 ]; then
				pass "DTS-HD MA HBR pair active (libamladecs patched + libHwAudio_dtshd mounted)"
			elif { [ "$_adecs_state" = "stock" ] || [ "$_adecs_state" = "err:1" ]; } &&
			     [ "$_adecs_mounted" = 0 ] && [ "$_dts_mounted" = 0 ]; then
				warn "DTS-HD MA HBR pair inactive (DTS Core fallback; libamladecs=$_adecs_state, both unmounted)"
			else
				fail "DTS-HD MA inconsistent/partial mount (libamladecs=$_adecs_state, adecs_mounted=$_adecs_mounted, dts_mounted=$_dts_mounted)"
			fi
		fi
	else
		skip "DTS-HD MA pair check skipped (bin/elf_patcher failed safety validation)"
	fi

	# 5. Runtime properties (read via root so vendor_default_prop SELinux cannot hide them)
	adb_remote_rc root 0 "printf '%s|%s\n' \"\$(getprop $(sh_quote "$TRUEHD_PROP"))\" \"\$(getprop $(sh_quote "$FORCEDDP_PROP"))\"" || true
	if [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "true|false" ]; then
		pass "Runtime properties set ($TRUEHD_PROP=true, $FORCEDDP_PROP=false)"
	else
		fail "Runtime properties wrong ($TRUEHD_PROP|$FORCEDDP_PROP = ${REMOTE_OUT:-rc=$REMOTE_RC}, want true|false)"
	fi

	# 6. Capture dumpsys once; verify DroidAudio mode, HAL BYPASS, and audio policy formats
	if adb_remote_rc root 0 "dumpsys media.audio_flinger" && [ "$REMOTE_RC" -eq 0 ]; then
		printf '%s\n' "$REMOTE_OUT" | write_report_file "$OUT_DIR/dumpsys_audio_flinger.txt"
	else
		printf '' | write_report_file "$OUT_DIR/dumpsys_audio_flinger.txt"
	fi
	_da_mode=$(get_device_digital_mode || true)
	_h_mode=$(parse_hal_mode "$OUT_DIR/dumpsys_audio_flinger.txt" || true)
	if [ "$_da_mode" = "3" ] && [ "$_h_mode" = "BYPASS" ]; then
		pass "DroidAudio mode=3 (Passthrough) and HAL digital_audio_mode=BYPASS"
	elif [ "$_da_mode" = "3" ]; then
		fail "DroidAudio mode=3 (Passthrough) but HAL digital_audio_mode='${_h_mode:-unknown}' (expected BYPASS)"
	elif [ -n "$_da_mode" ]; then
		warn "DroidAudio mode=$_da_mode (not Passthrough/3; HAL=${_h_mode:-unknown}) — check user sound setting"
	else
		fail "Could not read DroidAudio mode (HAL=${_h_mode:-unknown})"
	fi

	if adb_remote_rc root 0 "dumpsys media.audio_policy" && [ "$REMOTE_RC" -eq 0 ]; then
		printf '%s\n' "$REMOTE_OUT" | write_report_file "$OUT_DIR/dumpsys_audio_policy.txt"
	else
		printf '' | write_report_file "$OUT_DIR/dumpsys_audio_policy.txt"
	fi
	if grep -q 'AUDIO_FORMAT_DOLBY_TRUEHD' "$OUT_DIR/dumpsys_audio_policy.txt" &&
	   grep -q 'AUDIO_FORMAT_DTS_HD' "$OUT_DIR/dumpsys_audio_policy.txt"; then
		pass "dumpsys media.audio_policy exposes DOLBY_TRUEHD and DTS_HD"
	else
		fail "dumpsys media.audio_policy missing DOLBY_TRUEHD or DTS_HD"
	fi

	# 7. Watcher liveness, boot_id, uid 0, cmdline, AND mandatory numeric start_time
	if probe_watcher_status; then
		case "$REMOTE_OUT" in
		OK\|*) pass "Audio HAL watcher alive (pid=${REMOTE_OUT#OK|}, boot_id & start_time match)" ;;
		*)     fail "Audio HAL watcher check failed ($REMOTE_OUT)" ;;
		esac
	else
		fail "Could not check watcher status (rc=$REMOTE_RC)"
	fi

	# 8. Read-only module compat_check (never runs mutating action.sh during postflash!)
	if [ "$MOD_DIR_OK" = 1 ] && [ "$MOD_COMMON_OK" = 1 ] && [ "$MOD_PATCHER_OK" = 1 ]; then
		# shellcheck disable=SC2016
		if adb_remote_compat_rc 0 'if compat_check; then echo SUPPORTED; else printf "UNSUPPORTED|%s\n" "$COMPAT_REASON"; fi' &&
		   [ "$REMOTE_RC" -eq 0 ] && [ "$REMOTE_OUT" = "SUPPORTED" ]; then
			pass "Read-only module compat_check passed (Firmware: supported)"
		else
			fail "Read-only module compat_check failed (rc=$REMOTE_RC, out=${REMOTE_OUT:-empty})"
		fi
	else
		skip "Read-only module compat_check skipped (module common/bin failed safety validation)"
	fi

	# 9. Logcat audio context (250-line tail) + SEPARATE untruncated full-logcat crash scan
	if capture_logcat_filtered "-iE" \
		"dtshd|libHwAudio_dtshd|audio\.primary\.amlogic|android\.hardwar|vendor\.audio-hal|audioserver|t9015|Fatal signal|>>> " \
		250; then
		printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/logcat_audio.txt"
		if capture_logcat_filtered "-E" \
			"(Fatal signal.*(audioserver|android\.hardwar|audio\.service|vendor\.audio-hal)|>>> .*(audioserver|android\.hardware\.audio|vendor\.audio-hal))" \
			100; then
			if [ -n "$REMOTE_OUT" ]; then
				printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/logcat_crashes.txt"
				fail "Fatal crash detected in audio services in logcat (see $OUT_DIR/logcat_crashes.txt)"
			else
				pass "No audio service fatal crashes found in logcat"
			fi
		else
			fail "Could not scan logcat for fatal crashes (rc=$REMOTE_RC)"
		fi
	else
		fail "Could not capture logcat (rc=$REMOTE_RC)"
	fi

	# 10. HDMI EDID telemetry (use in-memory EDID_CAPTURED flag so reused -o dirs still capture fresh data)
	if [ "$EDID_CAPTURED" != 1 ]; then
		capture_edid_telemetry
	fi
}

run_recovery() {
	section "Live BYPASS & User-Mode Recovery Test (--confirm-mutate)"

	if [ "$ROOT_MODE" = "none" ]; then
		fail "Recovery test requires root access (su)"
		return 0
	fi
	if ! probe_module_integrity ||
	   [ "$MOD_DIR_OK" != 1 ] || [ "$MOD_DISABLED" = 1 ] || [ "$MOD_REMOVED" = 1 ] ||
	   [ "$MOD_PATCHER_OK" != 1 ] || [ "$MOD_SCRIPTS_OK" != 1 ] || [ "$MOD_COMMON_OK" != 1 ]; then
		fail "Module is missing, disabled, or failed integrity validation; run postflash first"
		return 0
	fi
	if ! adb_remote_rc root 0 "
		[ ! -f $(sh_quote "$STATE_DIR/apply.pending") ] &&
		grep -q '^t9015rate ' /proc/modules && echo YES
	" || [ "$REMOTE_RC" -ne 0 ] || [ "$REMOTE_OUT" != "YES" ]; then
		fail "Module runtime is not active or apply.pending exists; run postflash first"
		return 0
	fi

	RECOVERY_ORIG_MODE=$(get_device_digital_mode || true)
	RECOVERY_ORIG_HAL=$(get_device_hal_mode || true)
	case "$RECOVERY_ORIG_MODE" in
	0 | 1 | 2 | 3 | 4)
		RECOVERY_RESTORE_ARMED=1
		pass "Recorded original audio state (DroidAudio=$RECOVERY_ORIG_MODE, HAL=${RECOVERY_ORIG_HAL:-unknown}; will restore on exit)"
		;;
	*)
		fail "Could not read valid original DroidAudio mode (got: '$RECOVERY_ORIG_MODE')"
		return 0
		;;
	esac

	# Pause live service.sh --watch daemon atomically via compat.sh's stop_watcher
	# (eliminates cross-ADB TOCTOU, handles SIGKILL fallback, and fails closed if watcher refuses to stop).
	# shellcheck disable=SC2016
	if adb_remote_compat_rc 0 '
		_was=0
		_wb=""; _wp=""; _ws=""
		if [ -f "$WATCHER_PID_FILE" ]; then
			read -r _wb _wp _ws < "$WATCHER_PID_FILE" 2>/dev/null || true
			_cb=$(current_boot_id 2>/dev/null || true)
			if [ -n "$_cb" ] && [ "$_wb" = "$_cb" ] && is_valid_pid "$_wp" && watcher_pid_matches "$_wp" "$_ws"; then
				_was=1
			fi
		fi
		if [ "$_was" = 1 ]; then
			stop_watcher
			if watcher_pid_matches "$_wp" "$_ws"; then
				echo STOP_FAILED
			else
				echo STOPPED
			fi
		else
			echo NOT_RUNNING
		fi
	' && [ "$REMOTE_RC" -eq 0 ]; then
		case "$REMOTE_OUT" in
		STOPPED)     RECOVERY_WATCHER_WAS_RUNNING=1 ;;
		NOT_RUNNING) RECOVERY_WATCHER_WAS_RUNNING=0 ;;
		*)
			fail "Could not stop running audio HAL watcher before recovery ($REMOTE_OUT)"
			RECOVERY_RESTORE_ARMED=0
			return 0
			;;
		esac
	else
		fail "Could not inspect/stop audio HAL watcher before recovery (rc=$REMOTE_RC)"
		RECOVERY_RESTORE_ARMED=0
		return 0
	fi

	# Step 1: Switch to Automatic (1) and confirm action.sh exits 0 and respects user mode
	if ! set_device_digital_mode 1; then
		fail "Failed to set DroidAudio mode to 1 (Automatic)"
		finish_recovery_restore
		return 0
	fi
	sleep 1
	adb_remote_rc root 1 "/system/bin/sh $(sh_quote "$MOD_PATH/action.sh")" || true
	_act1_rc="$REMOTE_RC"
	printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/recovery_action_auto.txt"
	_mode_after_auto=$(get_device_digital_mode || true)
	if [ "$_act1_rc" -eq 0 ] && [ "$_mode_after_auto" = "1" ] &&
	   ! grep -q 'Recovered HAL Passthrough mode' "$OUT_DIR/recovery_action_auto.txt"; then
		pass "action.sh exited 0 and respected user Automatic (1) mode without forcing BYPASS"
	else
		fail "action.sh failed or clobbered Automatic mode (rc=$_act1_rc, mode=${_mode_after_auto:-unknown})"
	fi

	# Step 2: Switch to Passthrough (3), cleanly stop -> wait stopped -> start vendor.audio-hal,
	# verify a real non-empty changed PID (when _old_pid was known) plus settled audioserver/audio_flinger/hal_mode/DroidAudio,
	# then run action.sh and verify BYPASS recovery.
	if ! set_device_digital_mode 3; then
		fail "Failed to set DroidAudio mode to 3 (Passthrough)"
		finish_recovery_restore
		return 0
	fi
	RECOVERY_HAL_STOPPED=1
	# shellcheck disable=SC2016
	adb_remote_compat_rc 0 '
		_old_pid=$(service_pid vendor.audio-hal 2>/dev/null || true)
		stop vendor.audio-hal
		_i=0
		_stopped_or_bounced=0
		while [ "$_i" -lt 10 ]; do
			if [ "$(getprop init.svc.vendor.audio-hal)" = "stopped" ]; then
				_stopped_or_bounced=1
				break
			fi
			if [ -n "$_old_pid" ]; then
				_cur_pid=$(service_pid vendor.audio-hal 2>/dev/null || true)
				if [ -n "$_cur_pid" ] && [ "$_cur_pid" != "$_old_pid" ]; then
					_stopped_or_bounced=1
					break
				fi
			fi
			sleep 1
			_i=$((_i + 1))
		done
		[ "$_stopped_or_bounced" = 1 ] || { echo STOP_TIMEOUT; exit 1; }
		[ "$(getprop init.svc.vendor.audio-hal)" = "running" ] || start vendor.audio-hal
		_i=0
		while [ "$_i" -lt 15 ]; do
			if [ "$(getprop init.svc.vendor.audio-hal)" = "running" ] &&
			   [ "$(getprop init.svc.audioserver)" = "running" ] &&
			   audio_flinger_ready &&
			   [ -n "$(hal_mode 2>/dev/null || true)" ] &&
			   digital_mode_get >/dev/null 2>&1; then
				_new_pid=$(service_pid vendor.audio-hal 2>/dev/null || true)
				_pid_ok=0
				if [ -z "$_old_pid" ]; then
					_pid_ok=1
				elif [ -n "$_new_pid" ] && [ "$_new_pid" != "$_old_pid" ]; then
					_pid_ok=1
				fi
				if [ "$_pid_ok" = 1 ]; then
					# Brief settle check: confirm HAL/audioserver did not immediately die or reattach
					_as1=$(service_pid audioserver 2>/dev/null || true)
					sleep 1
					_new_pid2=$(service_pid vendor.audio-hal 2>/dev/null || true)
					_as2=$(service_pid audioserver 2>/dev/null || true)
					if [ "$(getprop init.svc.vendor.audio-hal)" = "running" ] &&
					   [ "$(getprop init.svc.audioserver)" = "running" ] &&
					   [ -n "$(hal_mode 2>/dev/null || true)" ] &&
					   { [ -z "$_new_pid" ] || [ "$_new_pid" = "$_new_pid2" ]; } &&
					   { [ -z "$_as1" ] || [ "$_as1" = "$_as2" ]; }; then
						printf "RESTARTED|%s|%s\n" "$_old_pid" "$_new_pid"
						exit 0
					fi
				fi
			fi
			sleep 1
			_i=$((_i + 1))
		done
		echo START_TIMEOUT
		exit 1
	' || true
	case "$REMOTE_RC:$REMOTE_OUT" in
	0:RESTARTED\|*)
		RECOVERY_HAL_STOPPED=0
		;;
	*)
		fail "vendor.audio-hal did not restart cleanly (${REMOTE_OUT:-rc=$REMOTE_RC})"
		finish_recovery_restore
		return 0
		;;
	esac

	_h_before=$(get_device_hal_mode || true)
	adb_remote_rc root 1 "/system/bin/sh $(sh_quote "$MOD_PATH/action.sh")" || true
	_act2_rc="$REMOTE_RC"
	printf '%s\n' "$REMOTE_OUT" | redact_kptrs | write_report_file "$OUT_DIR/recovery_action_bypass.txt"
	sleep 1
	_h_after=$(get_device_hal_mode || true)
	if [ "$_act2_rc" -ne 0 ] || [ "$_h_after" != "BYPASS" ]; then
		fail "HAL did not reach BYPASS via action.sh after vendor.audio-hal restart (rc=$_act2_rc, before=${_h_before:-unknown}, after=${_h_after:-unknown})"
	elif [ "$_h_before" = "BYPASS" ]; then
		warn "HAL remained BYPASS after vendor.audio-hal restart (recovery path not triggered; after=BYPASS)"
	elif grep -q 'Recovered HAL Passthrough mode' "$OUT_DIR/recovery_action_bypass.txt"; then
		pass "Post-HAL-restart recovery verified (before=${_h_before:-unknown} -> after=BYPASS)"
	else
		fail "action.sh exited 0 and HAL is BYPASS, but did not log recovery (before=${_h_before:-unknown})"
	fi

	# Step 3: Always restore HAL, original DroidAudio/BYPASS state, and watcher BEFORE --pull-blobs and == Summary ==
	finish_recovery_restore
}

# Prepare report directory (strip trailing slashes before symlink check; refuse '/';
# only chmod 0700 directories created by us so existing shared dirs like '.' or '/tmp' are not mutated).
OUT_DIR_CREATED=0
if [ -z "$OUT_DIR" ]; then
	OUT_DIR=$(mktemp -d "./verify_report_$(date '+%Y%m%d_%H%M%S').XXXXXX")
	OUT_DIR_CREATED=1
else
	while :; do
		case "$OUT_DIR" in
		/) echo "ERROR: output directory cannot be '/'" >&2; exit 1 ;;
		*/) OUT_DIR="${OUT_DIR%/}" ;;
		*) break ;;
		esac
	done
	case "$OUT_DIR" in
	-*) OUT_DIR="./$OUT_DIR" ;;
	esac
	refuse_symlink "$OUT_DIR"
	if [ ! -d "$OUT_DIR" ]; then
		mkdir -p -- "$OUT_DIR"
		OUT_DIR_CREATED=1
	fi
fi
if [ "$OUT_DIR_CREATED" = 1 ]; then
	chmod 0700 -- "$OUT_DIR"
fi
printf '' | write_report_file "$OUT_DIR/summary.txt"

check_adb_and_root

case "$CMD" in
preflight)
	run_preflight
	;;
postflash)
	run_postflash
	;;
recovery)
	run_recovery
	;;
all)
	run_preflight
	run_postflash
	;;
esac

if [ "$PULL_BLOBS" = 1 ]; then
	section "Pulling Device Audio Blobs"
	if [ -e "$OUT_DIR/blobs" ] || [ -L "$OUT_DIR/blobs" ]; then
		fail "Refusing to write blobs into pre-existing path: $OUT_DIR/blobs"
	elif [ -L "$OUT_DIR/pull_blobs.log" ]; then
		fail "Refusing to write through symlink: $OUT_DIR/pull_blobs.log"
	elif [ ! -f "$REPO_ROOT/tools/pull_device_info.sh" ]; then
		warn "tools/pull_device_info.sh not found"
	elif ! mkdir -- "$OUT_DIR/blobs" 2>/dev/null; then
		fail "Could not create $OUT_DIR/blobs"
	else
		_eff_serial="${ADB_SERIAL:-${ANDROID_SERIAL:-}}"
		_pull_rc=0
		if [ -n "$_eff_serial" ]; then
			ANDROID_SERIAL="$_eff_serial" ADB="$ADB" \
				sh "$REPO_ROOT/tools/pull_device_info.sh" "$OUT_DIR/blobs" > "$OUT_DIR/pull_blobs.log" 2>&1 || _pull_rc=$?
		else
			(
				unset ANDROID_SERIAL
				ADB="$ADB" sh "$REPO_ROOT/tools/pull_device_info.sh" "$OUT_DIR/blobs"
			) > "$OUT_DIR/pull_blobs.log" 2>&1 || _pull_rc=$?
		fi
		if [ "$_pull_rc" -ne 0 ]; then
			warn "tools/pull_device_info.sh exited non-zero (rc=$_pull_rc; see $OUT_DIR/pull_blobs.log)"
		elif grep -q 'WARN: could not pull' "$OUT_DIR/pull_blobs.log"; then
			warn "tools/pull_device_info.sh could not pull some binaries (non-root adbd SELinux? see $OUT_DIR/pull_blobs.log)"
		else
			pass "Pulled device binaries -> $OUT_DIR/blobs"
		fi
	fi
fi

section "Summary"
emit_summary "PASS=$PASS_COUNT FAIL=$FAIL_COUNT WARN=$WARN_COUNT SKIP=$SKIP_COUNT  Report: $OUT_DIR"

[ "$FAIL_COUNT" -eq 0 ]
