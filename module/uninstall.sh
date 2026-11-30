#!/system/bin/sh
# Everything else goes away on the next reboot. Clean up the overlay, restore the
# user's original DroidAudio mode if saved, stop any watcher, and remove state.
case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
MODDIR=$(CDPATH='' cd -- "${_d:-/}" && pwd)

safe_remove_state() {
	case "$STATE" in
	*/onn_lossless) rm -rf "$STATE" ;;
	esac
}

if [ ! -f "$MODDIR/common/compat.sh" ] || [ ! -f "$MODDIR/common/constants.sh" ]; then
	# Minimal emergency fallback if common/compat.sh is missing from a corrupted install.
	if [ -x /system/bin/id ]; then
		_uid=$(/system/bin/id -u 2>/dev/null || echo 0)
	elif [ -x /usr/bin/id ]; then
		_uid=$(/usr/bin/id -u 2>/dev/null || echo 0)
	else
		_uid=$(sed -n 's/^Uid:[[:space:]]*[0-9]*[[:space:]]*\([0-9]*\).*/\1/p' /proc/self/status 2>/dev/null | head -n 1)
	fi
	case "$_uid" in
	"" | 0 | *[!0-9]*) _nonroot=0 ;;
	*) _nonroot=1 ;;
	esac
	if [ "$_nonroot" = "1" ] && [ "${ONN_LOSSLESS_TEST_MODE:-0}" = "1" ]; then
		SYS_BIN=${SYS_BIN:-/system/bin}
		STATE=${STATE:-${ADB_ROOT:-/data/adb}/onn_lossless}
	else
		PATH=/system/bin:/vendor/bin:/sbin
		export PATH
		SYS_BIN=/system/bin
		STATE=/data/adb/onn_lossless
	fi
	safe_remove_state
	"$SYS_BIN/cmd" overlay disable --user 0 com.onn.truehd.settingsoverlay >/dev/null 2>&1 || true
	exit 0
fi

_ONN_INSTALLER_MODE=0
. "$MODDIR/common/compat.sh"

UNINSTALL_BOOT_WAIT=$(cfg_val 300 "${UNINSTALL_BOOT_WAIT:-}")
UNINSTALL_SVC_TIMEOUT=$(cfg_val 60 "${UNINSTALL_SVC_TIMEOUT:-}")
UNINSTALL_POLL_SECS=$(cfg_val 2 "${UNINSTALL_POLL_SECS:-}")

stop_watcher

SAVED_ORIG_MODE=""
if [ -f "$ORIG_MODE_FILE" ]; then
	SAVED_ORIG_MODE=$(cat "$ORIG_MODE_FILE" 2>/dev/null || true)
fi

# Remove $STATE synchronously now that SAVED_ORIG_MODE is captured in memory,
# preventing orphaned state on early teardown or wiping a subsequent reinstall's state.
safe_remove_state

restore_after_boot() {
	local elapsed=0
	while [ "$elapsed" -lt "$UNINSTALL_BOOT_WAIT" ]; do
		[ "$(getprop sys.boot_completed 2>/dev/null || true)" = "1" ] && break
		sleep "$UNINSTALL_POLL_SECS"
		elapsed=$((elapsed + UNINSTALL_POLL_SECS))
	done
	wait_for_droidaudio "$UNINSTALL_SVC_TIMEOUT" "$UNINSTALL_POLL_SECS" || true

	overlay_set disable || true
	restore_mode_value "$SAVED_ORIG_MODE" || true
}

# Magisk/KSU/APatch run uninstall.sh during early boot (post-fs-data) before system_server
# and DroidAudio are up. Detach a background worker from / so we never deadlock early boot
# or keep $MODDIR busy, while still restoring overlay and orig_mode once Android finishes booting.
if [ "$(getprop sys.boot_completed 2>/dev/null || true)" = "1" ]; then
	restore_after_boot
else
	(
		cd / 2>/dev/null || true
		trap '' HUP
		restore_after_boot
	) </dev/null >/dev/null 2>&1 &
fi
