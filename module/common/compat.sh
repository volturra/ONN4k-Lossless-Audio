# Shared runtime helpers for customize.sh, service.sh, action.sh, uninstall.sh and apply.sh.
#
# t9015rate.ko targets one exact kernel ABI; HAL, libamladecs.so, and T9015 .data offsets
# are validated and adapted dynamically on-device by bin/elf_patcher.

_COMPAT_BASE=${MODDIR:-${MODPATH:-}}
. "$_COMPAT_BASE/common/constants.sh"

# Allow path/timing overrides ONLY in non-root host unit tests (strict positive non-zero UID).
# In production (uid 0 on Android), standalone scripts lock PATH (preserving verified MAGISKTMP)
# and umask, and execute elf_patcher in PID 1's mount namespace. When _ONN_INSTALLER_MODE=1
# (set only by customize.sh), preserve the installer's PATH/umask and invoke elf_patcher in
# the installer's mount namespace (where $MODPATH may live on a private modules_update image).
_read_current_uid() {
	if [ -x /system/bin/id ]; then
		/system/bin/id -u 2>/dev/null || echo 0
	elif [ -x /usr/bin/id ]; then
		/usr/bin/id -u 2>/dev/null || echo 0
	else
		sed -n 's/^Uid:[[:space:]]*[0-9]*[[:space:]]*\([0-9]*\).*/\1/p' /proc/self/status 2>/dev/null | head -n 1
	fi
}

_is_trusted_magisk_dir() {
	local raw="$1" canon=""
	case "$raw" in
	"" | *..* | *:* | *[[:space:]]*) return 1 ;;
	esac
	if [ -x /system/bin/readlink ]; then
		canon=$(/system/bin/readlink -f -- "$raw" 2>/dev/null || true)
	else
		canon=$(readlink -f -- "$raw" 2>/dev/null || true)
	fi
	case "$canon" in
	/debug_ramdisk | /sbin) ;;
	/dev/*/*) return 1 ;;
	/dev/[!/.]*) ;;
	*) return 1 ;;
	esac
	[ -d "$canon" ] || return 1
	if [ -f "$canon/magisk" ] && [ -x "$canon/magisk" ]; then
		printf '%s\n' "$canon"
		return 0
	fi
	if [ -f "$canon/resetprop" ] && [ -x "$canon/resetprop" ]; then
		printf '%s\n' "$canon"
		return 0
	fi
	return 1
}

_detect_magisk_tmp() {
	local cand="" mbin path_magisk=""
	# Probe hardcoded root-owned magisk binaries first (never trust raw env MAGISKTMP).
	for mbin in /debug_ramdisk/magisk /sbin/magisk /system/bin/magisk; do
		if [ -f "$mbin" ] && [ -x "$mbin" ]; then
			cand=$("$mbin" --path 2>/dev/null || true)
			if _is_trusted_magisk_dir "$cand"; then
				return 0
			fi
		fi
	done
	# Before PATH lockdown, check if magisk is in a single-level /dev/<name> dir (randomized MAGISKTMP).
	path_magisk=$(command -v magisk 2>/dev/null || true)
	case "$path_magisk" in
	/debug_ramdisk/magisk | /sbin/magisk | /dev/[!/.]*/magisk)
		case "$path_magisk" in
		/dev/*/*/magisk) ;;
		*)
			if [ -f "$path_magisk" ] && [ -x "$path_magisk" ]; then
				cand=$("$path_magisk" --path 2>/dev/null || true)
				if _is_trusted_magisk_dir "$cand"; then
					return 0
				fi
			fi
			;;
		esac
		;;
	esac
	return 1
}

_ONN_UID=$(_read_current_uid)
_ONN_TEST_MODE=0
_MAGISK_TMP=""
_ONN_INSTALLER_MODE_SAVED=${_ONN_INSTALLER_MODE:-0}
unset _ONN_INSTALLER_MODE

case "$_ONN_UID" in
"" | 0 | *[!0-9]*) _ONN_IS_NONROOT=0 ;;
*) _ONN_IS_NONROOT=1 ;;
esac

if [ "$_ONN_IS_NONROOT" = "1" ] && [ "${ONN_LOSSLESS_TEST_MODE:-0}" = "1" ]; then
	_ONN_TEST_MODE=1
else
	_MAGISK_TMP=$(_detect_magisk_tmp || true)
	if [ "$_ONN_INSTALLER_MODE_SAVED" != "1" ]; then
		PATH="${_MAGISK_TMP:+$_MAGISK_TMP:}/system/bin:/vendor/bin:/sbin:/debug_ramdisk:/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk"
		export PATH
		umask 022
	fi
fi

cfg_val() {
	if [ "$_ONN_TEST_MODE" = "1" ] && [ -n "${2:-}" ]; then
		printf '%s\n' "$2"
	else
		printf '%s\n' "$1"
	fi
}

SYS_BIN=$(cfg_val /system/bin "${SYS_BIN:-}")
PROC_ROOT=$(cfg_val /proc "${PROC_ROOT:-}")
SYS_ROOT=$(cfg_val /sys "${SYS_ROOT:-}")
ADB_ROOT=$(cfg_val /data/adb "${ADB_ROOT:-}")
STATE=$(cfg_val "$ADB_ROOT/onn_lossless" "${STATE:-}")
T9015_KO=$(cfg_val "$DEFAULT_T9015_KO" "${T9015_KO:-}")
AUDIO_HAL=$(cfg_val "$DEFAULT_AUDIO_HAL" "${AUDIO_HAL:-}")
AMLADECS=$(cfg_val "$DEFAULT_AMLADECS" "${AMLADECS:-}")
DTS_LIB=$(cfg_val "$DEFAULT_DTS_LIB" "${DTS_LIB:-}")
POLICY=$(cfg_val "$DEFAULT_POLICY" "${POLICY:-}")
AML_CONFIG=$(cfg_val "$DEFAULT_AML_CONFIG" "${AML_CONFIG:-}")
TVSETTINGS_APK=$(cfg_val "$DEFAULT_TVSETTINGS_APK" "${TVSETTINGS_APK:-}")
ELF_PATCHER=$(cfg_val "$_COMPAT_BASE/bin/elf_patcher" "${ELF_PATCHER:-}")

LOG=$STATE/apply.log
PENDING=$STATE/apply.pending
LOCK_FILE=$STATE/apply.lock
ORIG_MODE_FILE=$STATE/orig_mode
ORIG_PROPS_FILE=$STATE/orig_props
FAILED_FP_FILE=$STATE/failed_fingerprint
WATCHER_PID_FILE=$STATE/watcher.pid

# Normalized return codes for patch_and_stage_elf() (distinct from elf_patcher EXIT_USAGE=2).
PATCH_RC_OK=0
PATCH_RC_INCOMPAT=1
PATCH_RC_STAGE_ERR=2
PATCH_RC_ALREADY_PATCHED=3
PATCH_RC_NO_TRUEHD=4
_ELF_EXIT_WRITE_ERR=5

COMPAT_REASON=""
PATCH_ERR=""
_COMPAT_L1_RC=""
_COMPAT_L1_REASON=""
_COMPAT_L2_RC=""
_COMPAT_L2_REASON=""
_APPLY_LOCK_HELD=0

is_exec_file() {
	[ -n "${1:-}" ] && [ ! -L "$1" ] && [ -f "$1" ] && [ -x "$1" ]
}

# Ordered root-manager tool lookup (preferring the active manager when env vars indicate it).
find_manager_tool() {
	local tool="$1" dir
	if [ -n "${KSU:-}" ] || [ -n "${KSU_VER_CODE:-}" ]; then
		set -- "$ADB_ROOT/ksu/bin" "$ADB_ROOT/ap/bin" "$ADB_ROOT/magisk"
	elif [ -n "${APATCH:-}" ] || [ -n "${APATCH_VER_CODE:-}" ]; then
		set -- "$ADB_ROOT/ap/bin" "$ADB_ROOT/ksu/bin" "$ADB_ROOT/magisk"
	else
		set -- "$ADB_ROOT/magisk" "$ADB_ROOT/ksu/bin" "$ADB_ROOT/ap/bin"
	fi
	for dir in "$@"; do
		if [ -f "$dir/$tool" ] && [ -x "$dir/$tool" ]; then
			printf '%s\n' "$dir/$tool"
			return 0
		fi
	done
	return 1
}

detect_busybox() {
	if [ "$_ONN_TEST_MODE" = "1" ] && [ -n "${BB:-}" ] && [ -f "$BB" ] && [ -x "$BB" ]; then
		printf '%s\n' "$BB"
		return 0
	fi
	find_manager_tool busybox
}

detect_resetprop() {
	local candidate found
	if [ "$_ONN_TEST_MODE" = "1" ] && [ -n "${RESETPROP:-}" ] && [ -f "$RESETPROP" ] && [ -x "$RESETPROP" ]; then
		printf '%s\n' "$RESETPROP"
		return 0
	fi
	# Prefer KSU/APatch binaries when running under those managers; otherwise prefer active Magisk tmpfs first.
	if [ -n "${KSU:-}" ] || [ -n "${KSU_VER_CODE:-}" ] || [ -n "${APATCH:-}" ] || [ -n "${APATCH_VER_CODE:-}" ]; then
		if find_manager_tool resetprop; then
			return 0
		fi
	fi
	if [ -n "$_MAGISK_TMP" ] && [ -f "$_MAGISK_TMP/resetprop" ] && [ -x "$_MAGISK_TMP/resetprop" ]; then
		printf '%s\n' "$_MAGISK_TMP/resetprop"
		return 0
	fi
	for candidate in /debug_ramdisk/resetprop /sbin/resetprop "$SYS_BIN/resetprop"; do
		if [ -f "$candidate" ] && [ -x "$candidate" ]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	if find_manager_tool resetprop; then
		return 0
	fi
	found=$(command -v resetprop 2>/dev/null || true)
	case "$found" in
	/*)
		if [ -f "$found" ] && [ -x "$found" ]; then
			printf '%s\n' "$found"
			return 0
		fi
		;;
	esac
	return 1
}

BB=$(detect_busybox || true)
RESETPROP=$(detect_resetprop || true)

# Run awk via detected BusyBox (stock Android /system/bin does not ship awk).
run_awk() {
	if [ -n "$BB" ] && [ -x "$BB" ]; then
		"$BB" awk "$@"
	else
		awk "$@"
	fi
}

in_root_mntns() {
	if [ -n "$BB" ] && [ -x "$BB" ]; then
		"$BB" nsenter -t 1 -m -- "$@"
	else
		"$@"
	fi
}

bind() { in_root_mntns "$SYS_BIN/mount" --bind "$1" "$2"; }

unbind() {
	if mounted "$1"; then
		in_root_mntns "$SYS_BIN/umount" "$1" 2>/dev/null ||
			in_root_mntns "$SYS_BIN/umount" -l "$1" 2>/dev/null
	fi
}

file_sha256() {
	sha256sum "$1" 2>/dev/null | cut -d' ' -f1
}

ensure_state_dir() {
	mkdir -p "$STATE"
	chmod 0700 "$STATE" 2>/dev/null || true
}

atomic_write_mode_cmd() {
	local dst="$1" mode="$2" tmp="$1.tmp.$$"
	shift 2
	rm -f "$tmp"
	if "$@" > "$tmp" && [ -s "$tmp" ] &&
	   { [ -z "$mode" ] || chmod "$mode" "$tmp"; } &&
	   mv "$tmp" "$dst"; then
		return 0
	fi
	rm -f "$tmp"
	return 1
}

atomic_write_cmd() {
	local dst="$1"
	shift
	atomic_write_mode_cmd "$dst" "" "$@"
}

atomic_write_text() {
	atomic_write_mode_cmd "$1" "" printf '%s\n' "$2"
}

rotate_log_if_needed() {
	if [ -f "$LOG" ] && [ "$(wc -c < "$LOG" 2>/dev/null || echo 0)" -gt 65536 ]; then
		atomic_write_cmd "$LOG" tail -n 300 "$LOG" || true
	fi
}

log() {
	ensure_state_dir
	rotate_log_if_needed
	echo "$(date '+%F %T') $*" >> "$LOG"
}

finalize_staged_file() {
	local tmp="$1" dst="$2" mode="$3" ctx="$4"
	if chmod "$mode" "$tmp" &&
	   chcon "$ctx" "$tmp" &&
	   mv "$tmp" "$dst"; then
		return 0
	fi
	rm -f "$tmp"
	return 1
}

stage_file() {
	local src="$1" dst="$2" mode="$3" ctx="$4" tmp="$2.tmp.$$"
	rm -f "$tmp"
	if cp "$src" "$tmp"; then
		finalize_staged_file "$tmp" "$dst" "$mode" "$ctx"
		return $?
	fi
	rm -f "$tmp"
	return 1
}

run_elf_patcher() {
	# In installer mode (customize.sh), $MODPATH/bin/elf_patcher may reside in a private
	# mount namespace (e.g. KSU/APatch modules_update.img) invisible to PID 1.
	if [ "$_ONN_INSTALLER_MODE_SAVED" = "1" ]; then
		"$ELF_PATCHER" "$@"
		return $?
	fi
	in_root_mntns "$ELF_PATCHER" "$@"
}

patcher_exec_error_reason() {
	printf 'ELF patcher failed to execute (exit %s)\n' "$1"
}

hal_patcher_error_reason() {
	local rc="$1"
	if [ "$rc" -ge 126 ]; then
		patcher_exec_error_reason "$rc"
	elif [ "$rc" -eq "$PATCH_RC_NO_TRUEHD" ]; then
		printf '%s\n' "audio HAL has no TrueHD passthrough switch"
	else
		printf '%s\n' "audio HAL is not compatible with on-device patcher"
	fi
}

# Run elf_patcher <subcmd> <src> <dst.tmp.$$> (in PID 1's mount namespace outside installer mode)
# and stage into <dst>. Returns PATCH_RC_* (0/1/2/3/4) or >=126 on exec failure.
patch_and_stage_elf() {
	local subcmd="$1" src="$2" dst="$3" mode="$4" ctx="$5" tmp="$3.tmp.$$" rc=0
	PATCH_ERR=""
	rm -f "$tmp"
	PATCH_ERR=$(run_elf_patcher "$subcmd" "$src" "$tmp" 2>&1) || rc=$?
	if [ "$rc" -ne 0 ]; then
		rm -f "$tmp"
		if [ "$rc" -eq "$_ELF_EXIT_WRITE_ERR" ]; then
			return "$PATCH_RC_STAGE_ERR"
		fi
		if [ "$rc" -eq "$PATCH_RC_ALREADY_PATCHED" ] || [ "$rc" -eq "$PATCH_RC_NO_TRUEHD" ] || [ "$rc" -ge 126 ]; then
			return "$rc"
		fi
		return "$PATCH_RC_INCOMPAT"
	fi
	if ! finalize_staged_file "$tmp" "$dst" "$mode" "$ctx"; then
		return "$PATCH_RC_STAGE_ERR"
	fi
	return "$PATCH_RC_OK"
}

# DroidAudio service: call 21 = setDigitalAudioMode, call 22 = getDigitalAudioMode
# Modes: 0 PCM, 1 Auto, 2 Manual, 3 Passthrough, 4 Always
DROIDAUDIO=vendor.amlogic.hardware.droidaudio.IDroidAudio/default

# Canonical 8-byte-aligned 64-bit AArch64 kernel VA (>= 0xffff800000000000, 16 hex digits).
is_nonzero_hex_addr() {
	[ "${#1}" -eq 18 ] || return 1
	case "$1" in
	0[xX][fF][fF][fF][fF][89a-fA-F]*[08]) ;;
	*) return 1 ;;
	esac
	case "${1#??}" in
	*[!0-9a-fA-F]*) return 1 ;;
	esac
	return 0
}

is_valid_pid() {
	case "$1" in
	"" | *[!0-9]*) return 1 ;;
	esac
	[ "$1" -gt 1 ]
}

t9015_helper_loaded() {
	grep -q '^t9015rate ' "$PROC_ROOT/modules" 2>/dev/null
}

module_active() {
	t9015_helper_loaded || mounted "$AUDIO_HAL"
}

t9015_data_base() {
	local kptr sect base old
	kptr="$PROC_ROOT/sys/kernel/kptr_restrict"
	sect="$SYS_ROOT/module/amlogic_snd_codec_t9015/sections/.data"

	# First try reading directly without touching system-wide kptr_restrict.
	base=$(cat "$sect" 2>/dev/null || true)
	if is_nonzero_hex_addr "$base"; then
		printf '%s\n' "$base"
		return 0
	fi

	# Only lower kptr_restrict if readable, valid numeric, and writable; restore via trap.
	if [ ! -r "$kptr" ] || [ ! -w "$kptr" ]; then
		printf '%s\n' "$base"
		return 0
	fi
	old=$(cat "$kptr" 2>/dev/null || true)
	case "$old" in
	"" | *[!0-9]*)
		printf '%s\n' "$base"
		return 0
		;;
	esac

	(
		trap 'printf "%s\n" "$old" 2>/dev/null > "$kptr" || true' EXIT
		trap 'exit 130' INT
		trap 'exit 143' TERM
		trap 'exit 129' HUP
		# Prefer kptr_restrict=1 (readable by CAP_SYSLOG root, still hidden from apps).
		if [ "$old" -gt 1 ]; then
			printf '1\n' 2>/dev/null > "$kptr" || true
			base=$(cat "$sect" 2>/dev/null || true)
		fi
		# Fall back to 0 only if level 1 still masked the address.
		if ! is_nonzero_hex_addr "$base" && [ "$old" -gt 0 ]; then
			printf '0\n' 2>/dev/null > "$kptr" || true
			base=$(cat "$sect" 2>/dev/null || true)
		fi
		printf '%s\n' "$base"
	)
}

digital_mode_get() {
	local hex
	# Anchor immediately after Parcel( (with optional hex-dump offset 0x00000000:) so a non-zero
	# Binder exception status word can never match a trailing 00000000 payload word.
	hex=$({ "$SYS_BIN/service" call "$DROIDAUDIO" 22 2>/dev/null | tr '\r\n' '  '; printf '\n'; } |
		sed -n 's/.*Parcel( *\(0x00000000: *\)\{0,1\}00000000 \([0-9a-fA-F]\{8\}\)[^0-9a-fA-F].*/\2/p')
	case "$hex" in
	[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
		printf '%d\n' "$((0x$hex))"
		return 0
		;;
	*)
		return 1
		;;
	esac
}

digital_mode_set() {
	"$SYS_BIN/service" call "$DROIDAUDIO" 21 i32 "$1" s16 "" >/dev/null 2>&1 &&
		[ "$(digital_mode_get 2>/dev/null || true)" = "$1" ]
}

wait_for_droidaudio() {
	local timeout="$1" poll="${2:-1}" elapsed=0
	while [ "$elapsed" -lt "$timeout" ]; do
		digital_mode_get >/dev/null 2>&1 && return 0
		sleep "$poll"
		elapsed=$((elapsed + poll))
	done
	return 1
}

audio_flinger_ready() {
	"$SYS_BIN/service" check media.audio_flinger 2>/dev/null | grep -q ': found'
}

hal_mode() {
	"$SYS_BIN/dumpsys" media.audio_flinger 2>/dev/null |
		sed -n 's/.*digital_audio_mode *: *\([A-Z_][A-Z_]*\).*/\1/p' | head -n 1
}

# Ensure HAL reports BYPASS (DroidAudio mode 3). After vendor.audio-hal restarts, the HAL
# drops back to AUTO even when DroidAudio still thinks it is 3; a 1 -> 3 toggle re-pushes BYPASS.
ensure_bypass_mode() {
	digital_mode_set 3 || true
	if [ "$(hal_mode)" = "BYPASS" ]; then
		return 0
	fi
	digital_mode_set 1 || true
	sleep 1
	digital_mode_set 3 || true
	[ "$(hal_mode)" = "BYPASS" ]
}

mode_name() {
	case "$1" in
	0) echo PCM ;; 1) echo Automatic ;; 2) echo Manual ;;
	3) echo Passthrough ;; 4) echo Always ;; *) echo unknown ;;
	esac
}

is_valid_mode() {
	case "$1" in
	0 | 1 | 2 | 3 | 4) return 0 ;;
	*) return 1 ;;
	esac
}

overlay_set() {
	"$SYS_BIN/cmd" overlay "$1" --user 0 "$OVERLAY_PKG" >/dev/null 2>&1
}

restore_mode_value() {
	if is_valid_mode "$1"; then
		digital_mode_set "$1" || return 1
	fi
	return 0
}

restore_orig_mode() {
	local orig_mode
	[ -f "$ORIG_MODE_FILE" ] || return 0
	orig_mode=$(cat "$ORIG_MODE_FILE" 2>/dev/null || true)
	restore_mode_value "$orig_mode"
}

current_boot_id() {
	cat "$PROC_ROOT/sys/kernel/random/boot_id" 2>/dev/null || true
}

# Extract process start time (field 22 of /proc/<pid>/stat, field 20 after last ')').
pid_start_time() {
	local stat_file="$PROC_ROOT/$1/stat"
	[ -r "$stat_file" ] || return 1
	sed -n 's/.*) //p' "$stat_file" 2>/dev/null | run_awk '{print $20}' 2>/dev/null
}

# Fail-closed uid-0 verification via /proc/<pid>/status before sending signals.
pid_is_root() {
	local status_file="$PROC_ROOT/$1/status"
	[ -r "$status_file" ] || return 1
	grep -q '^Uid:[[:space:]]*0[[:space:]]' "$status_file" 2>/dev/null
}

watcher_pid_matches() {
	local wpid="$1" saved_start="$2" cmdline cur_start pat
	kill -0 "$wpid" 2>/dev/null || return 1
	pid_is_root "$wpid" || return 1
	[ -r "$PROC_ROOT/$wpid/cmdline" ] || return 1
	cmdline=$(tr '\0' ' ' < "$PROC_ROOT/$wpid/cmdline" 2>/dev/null || true)
	if [ -n "${MODDIR:-}" ]; then
		pat="$MODDIR/service.sh --watch"
	else
		pat="/service.sh --watch"
	fi
	case "$cmdline" in
	*"$pat"*) ;;
	*) return 1 ;;
	esac
	case "$saved_start" in
	"" | *[!0-9]*) return 1 ;;
	esac
	cur_start=$(pid_start_time "$wpid" || true)
	if [ -z "$cur_start" ] || [ "$cur_start" != "$saved_start" ]; then
		return 1
	fi
	return 0
}

# Safely terminate a running watcher recorded in $WATCHER_PID_FILE.
# Verifies boot_id, PID sanity (>1 and != $$), uid 0, cmdline, and start_time before SIGTERM and SIGKILL.
stop_watcher() {
	local saved_boot wpid saved_start cur_boot i
	[ -f "$WATCHER_PID_FILE" ] || return 0
	read -r saved_boot wpid saved_start < "$WATCHER_PID_FILE" 2>/dev/null || true
	cur_boot=$(current_boot_id)

	if [ -z "$cur_boot" ] || [ "$saved_boot" != "$cur_boot" ] ||
	   ! is_valid_pid "$wpid" || [ "$wpid" -eq "$$" ]; then
		rm -f "$WATCHER_PID_FILE"
		return 0
	fi

	if watcher_pid_matches "$wpid" "$saved_start"; then
		kill "$wpid" 2>/dev/null || true
		i=0
		while [ "$i" -lt 5 ] && watcher_pid_matches "$wpid" "$saved_start"; do
			sleep 1
			i=$((i + 1))
		done
		if watcher_pid_matches "$wpid" "$saved_start"; then
			kill -9 "$wpid" 2>/dev/null || true
		fi
	fi
	rm -f "$WATCHER_PID_FILE"
	return 0
}

# Kernel-enforced non-blocking mutex via flock on FD 9 (automatically released on exit/SIGKILL/reboot).
acquire_apply_lock() {
	ensure_state_dir
	command exec 2>/dev/null 9>"$LOCK_FILE" || return 1
	if [ -n "$BB" ] && [ -x "$BB" ]; then
		if "$BB" flock -n 9 2>/dev/null; then
			_APPLY_LOCK_HELD=1
			return 0
		fi
	elif command -v flock >/dev/null 2>&1; then
		if flock -n 9 2>/dev/null; then
			_APPLY_LOCK_HELD=1
			return 0
		fi
	fi
	exec 9>&-
	_APPLY_LOCK_HELD=0
	return 1
}

release_apply_lock() {
	if [ "${_APPLY_LOCK_HELD:-0}" = "1" ]; then
		exec 9>&- 2>/dev/null || true
		_APPLY_LOCK_HELD=0
	fi
}

module_vercode() {
	local prop="${1:-${MODDIR:-}/module.prop}"
	[ -f "$prop" ] || { printf '0\n'; return 0; }
	sed -n 's/^versionCode=//p' "$prop" 2>/dev/null | head -n 1 | tr -d '\r'
}

failed_fp_key() {
	local fp="${1:-$(getprop ro.build.fingerprint 2>/dev/null || true)}" vercode
	vercode=$(module_vercode "${MODDIR:-}/module.prop")
	printf '%s|%s\n' "$fp" "${vercode:-0}"
}

is_fp_locked_out() {
	local fp="${1:-$(getprop ro.build.fingerprint 2>/dev/null || true)}"
	[ -n "$fp" ] && [ -f "$FAILED_FP_FILE" ] &&
		[ "$(cat "$FAILED_FP_FILE" 2>/dev/null || true)" = "$(failed_fp_key "$fp")" ]
}

pending_is_cross_boot() {
	local pending_boot cur_boot
	[ -f "$PENDING" ] || return 1
	pending_boot=$(cat "$PENDING" 2>/dev/null || true)
	cur_boot=$(current_boot_id)
	[ -z "$pending_boot" ] || [ -z "$cur_boot" ] || [ "$pending_boot" != "$cur_boot" ]
}

_mod_dir_active() {
	[ -d "$1" ] && [ ! -f "$1/disable" ] && [ ! -f "$1/remove" ]
}

upstream_conflict_active() {
	_mod_dir_active "$ADB_ROOT/modules/$UPSTREAM_MOD_ID" && return 0
	[ "${1:-0}" = "1" ] && _mod_dir_active "$ADB_ROOT/modules_update/$UPSTREAM_MOD_ID"
}

mounted() {
	local target
	target=$(readlink -f "$1" 2>/dev/null || true)
	[ -n "$target" ] || return 1
	grep -qF " $target " "$PROC_ROOT/1/mounts" 2>/dev/null
}

service_pid() {
	local svc="$1" pid
	pid=$(getprop "init.svc_debug_pid.$svc" 2>/dev/null || true)
	if ! is_valid_pid "$pid"; then
		pid=""
		case "$svc" in
		audioserver)
			pid=$(pidof audioserver 2>/dev/null | run_awk '{print $1}' 2>/dev/null || true)
			;;
		vendor.audio-hal)
			if [ -n "$BB" ] && [ -x "$BB" ]; then
				pid=$("$BB" pgrep -f '^/vendor/bin/hw/android\.hardware\.audio\.service' 2>/dev/null | head -n 1 || true)
				if [ -z "$pid" ]; then
					pid=$("$BB" pgrep -f 'android\.hardware\.audio\.service' 2>/dev/null | head -n 1 || true)
				fi
			fi
			;;
		esac
	fi
	is_valid_pid "$pid" || return 1
	printf '%s\n' "$pid"
}

parse_hdmi_out_encodings() {
	run_awk '
		!hdmi_done && /HDMI Out/ { in_hdmi = 1 }
		in_hdmi && !/HDMI Out/ && (/^[ \t]*- ([Dd]evice|[Mm]ix|[Rr]oute|[Oo]utput|[Ii]nput)/ || /DevicePort/ || /MixPort/ || /OtherPort/ || /^[^ \t]/ || (seen_fmt && /^[ \t]*$/)) {
			in_hdmi = 0
			if (seen_fmt) hdmi_done = 1
		}
		in_hdmi && /AUDIO_FORMAT_/ {
			seen_fmt = 1
			line = $0
			while (match(line, /AUDIO_FORMAT_[A-Z0-9_]+/)) {
				fmt = substr(line, RSTART, RLENGTH)
				if (!seen[fmt]++) {
					out = (out ? out ", " : "") fmt
				}
				line = substr(line, RSTART + RLENGTH)
			}
		}
		END { if (out) print out; else print "none detected" }
	' 2>/dev/null
}

# Read file from PID 1's mount namespace when bind-mounted (handles isolated app/manager namespaces).
cat_effective() {
	if mounted "$1"; then
		in_root_mntns cat "$1" 2>/dev/null
	else
		cat "$1" 2>/dev/null
	fi
}

surround_has_format() {
	cat_effective "$1" | run_awk -v fmt="$2" '
		/<surroundSound>/ { s = 1 }
		s && index($0, fmt) > 0 { f = 1 }
		/<\/surroundSound>/ { s = 0 }
		END { exit !f }
	' 2>/dev/null
}

surround_has_truehd() { surround_has_format "$1" AUDIO_FORMAT_DOLBY_TRUEHD; }
surround_has_dtshd() { surround_has_format "$1" AUDIO_FORMAT_DTS_HD; }

aml_config_has_passthrough() {
	cat_effective "${1:-$AML_CONFIG}" | grep -q Passthrough_Audio_Config
}

settings_overlay_compatible() {
	[ -f "$TVSETTINGS_APK" ] && [ "$(file_sha256 "$TVSETTINGS_APK")" = "$TVSETTINGS_SHA256" ]
}

_platform_supported() {
	local pair="$1" line
	for line in $SUPPORTED_PLATFORMS; do
		[ "$line" = "$pair" ] && return 0
	done
	return 1
}

# compat_check [skip_hal]: 0 (default) runs full read-only check including check-hal;
# 1 skips check-hal when the caller (service.sh / apply.sh) validates+patches HAL in one pass.
compat_check() {
	local skip_hal="${1:-0}" device kernel out rc

	if [ -z "$_COMPAT_L1_RC" ]; then
		_COMPAT_L1_RC=1
		device=$(getprop ro.product.device 2>/dev/null || true)
		kernel=$(uname -r)

		if [ -z "$BB" ] || [ ! -x "$BB" ]; then
			_COMPAT_L1_REASON="busybox not found (Magisk/KernelSU/APatch)"
		elif ! is_exec_file "$ELF_PATCHER"; then
			_COMPAT_L1_REASON="ELF patcher binary not found or not executable"
		elif ! _platform_supported "$device|$kernel"; then
			_COMPAT_L1_REASON="unsupported build (device=$device kernel=$kernel)"
		elif [ ! -f "$T9015_KO" ]; then
			_COMPAT_L1_REASON="T9015 codec driver not found"
		else
			rc=0
			out=$(run_elf_patcher find-t9015-offset "$T9015_KO" 2>&1) || rc=$?
			if [ "$rc" -ge 126 ]; then
				_COMPAT_L1_REASON=$(patcher_exec_error_reason "$rc")
			elif [ "$rc" -ne 0 ] || case "$out" in 0x | 0x*[!0-9a-fA-F]*) true ;; 0x[0-9a-fA-F]*) false ;; *) true ;; esac; then
				_COMPAT_L1_REASON="T9015 codec driver layout is not compatible"
			elif [ ! -f "$AUDIO_HAL" ]; then
				_COMPAT_L1_REASON="audio HAL not found"
			elif ! grep -q '<surroundSound>' "$POLICY" 2>/dev/null; then
				_COMPAT_L1_REASON="audio policy has no surround format list"
			elif [ ! -f "$AML_CONFIG" ]; then
				_COMPAT_L1_REASON="audio HAL config not found"
			elif ! aml_config_has_passthrough "$AML_CONFIG" &&
			     [ "$(file_sha256 "$AML_CONFIG")" != "$AML_CONFIG_STOCK_SHA256" ]; then
				_COMPAT_L1_REASON="audio HAL config is not the stock file"
			else
				_COMPAT_L1_RC=0
				_COMPAT_L1_REASON=""
			fi
		fi
	fi

	if [ "$_COMPAT_L1_RC" -ne 0 ]; then
		COMPAT_REASON="$_COMPAT_L1_REASON"
		return 1
	fi
	if [ "$skip_hal" = 1 ]; then
		COMPAT_REASON=""
		return 0
	fi

	if [ -z "$_COMPAT_L2_RC" ]; then
		rc=0
		out=$(run_elf_patcher check-hal "$AUDIO_HAL" 2>&1) || rc=$?
		if [ "$rc" -ne 0 ] || { [ "$out" != stock ] && [ "$out" != patched ]; }; then
			_COMPAT_L2_RC=1
			_COMPAT_L2_REASON=$(hal_patcher_error_reason "$rc")
		else
			_COMPAT_L2_RC=0
			_COMPAT_L2_REASON=""
		fi
	fi

	COMPAT_REASON="$_COMPAT_L2_REASON"
	return "$_COMPAT_L2_RC"
}

compat_runtime() {
	[ -r "$SYS_ROOT/module/amlogic_snd_codec_t9015/sections/.data" ] || {
		COMPAT_REASON="T9015 codec driver is not loaded"
		return 1
	}
	grep -q AMLAUGESOUND "$PROC_ROOT/asound/cards" 2>/dev/null || {
		COMPAT_REASON="Amlogic sound card is not registered"
		return 1
	}
	[ -n "$(digital_mode_get 2>/dev/null || true)" ] || {
		COMPAT_REASON="vendor audio service is not answering"
		return 1
	}
	return 0
}
