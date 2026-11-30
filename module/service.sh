#!/system/bin/sh
case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
MODDIR=$(CDPATH='' cd -- "${_d:-/}" && pwd)
_ONN_KEEP_ENV=0
. "$MODDIR/common/compat.sh"

BOOT_POLL_TIMEOUT=$(cfg_val 60 "${BOOT_POLL_TIMEOUT:-}")
BOOT_SETTLE_SECS=$(cfg_val 2 "${BOOT_SETTLE_SECS:-}")
WATCHER_INTERVAL=$(cfg_val 15 "${WATCHER_INTERVAL:-}")
WATCHER_SETTLE_SECS=$(cfg_val 2 "${WATCHER_SETTLE_SECS:-}")
DISABLE_WATCHER=$(cfg_val 0 "${DISABLE_WATCHER:-}")
SH_BIN=$(cfg_val /system/bin/sh "${SH_BIN:-/bin/sh}")

cleanup_watcher_pid() {
	local expected="$1" current
	if [ -f "$WATCHER_PID_FILE" ]; then
		current=$(cat "$WATCHER_PID_FILE" 2>/dev/null || true)
		if [ "$current" = "$expected" ]; then
			rm -f "$WATCHER_PID_FILE"
		fi
	fi
}

watch_sleep() {
	[ "$1" -gt 0 ] || return 0
	sleep "$1" &
	_WATCHER_SLEEP_PID=$!
	wait "$_WATCHER_SLEEP_PID" 2>/dev/null || true
	_WATCHER_SLEEP_PID=""
}

watcher_should_continue() {
	_mod_dir_active "$MODDIR" && mounted "$AUDIO_HAL"
}

# Lightweight PID watcher: if vendor.audio-hal restarts mid-uptime (or Step 7 failed to reach BYPASS),
# its digital mode resets from BYPASS back to AUTO even though DroidAudio still reports mode 3.
# Detect PID changes and automatically re-push BYPASS via 1 -> 3 toggle with bounded retries,
# while respecting intentional user changes away from Passthrough mode (3).
watch_audio_hal() {
	local last_pid="$1" cur_boot start_time cur_pid cur_mode da_mode pending_pid="" retries=0 settled
	cur_boot=$(current_boot_id)
	start_time=$(pid_start_time "$$" || true)
	_WATCHER_PID_ENTRY="$cur_boot $$ $start_time"
	_WATCHER_SLEEP_PID=""

	trap '' HUP
	trap 'if [ -n "$_WATCHER_SLEEP_PID" ]; then kill "$_WATCHER_SLEEP_PID" 2>/dev/null || true; fi; cleanup_watcher_pid "$_WATCHER_PID_ENTRY"; exit 0' TERM INT

	ensure_state_dir
	if [ -n "$cur_boot" ]; then
		atomic_write_text "$WATCHER_PID_FILE" "$_WATCHER_PID_ENTRY" || true
	fi

	while watcher_should_continue; do
		watch_sleep "$WATCHER_INTERVAL"
		watcher_should_continue || break

		cur_pid=$(service_pid vendor.audio-hal || true)
		if [ -n "$cur_pid" ] && [ "$cur_pid" != "$last_pid" ]; then
			if [ "$cur_pid" != "$pending_pid" ]; then
				log "watcher: vendor.audio-hal check (pid ${last_pid:-?} -> $cur_pid)"
				pending_pid="$cur_pid"
				retries=0
				watch_sleep "$WATCHER_SETTLE_SECS"
			fi
			settled=0
			# On mid-uptime HAL restarts (last_pid non-empty), only re-push BYPASS if DroidAudio
			# is still in Passthrough mode (3); respect intentional user changes to PCM/Auto/Manual.
			da_mode=$(digital_mode_get 2>/dev/null || true)
			if [ -n "$last_pid" ] && [ -n "$da_mode" ] && [ "$da_mode" != "3" ]; then
				log "watcher: DroidAudio mode is $(mode_name "$da_mode") ($da_mode); respecting user setting"
				settled=1
			else
				cur_mode=$(hal_mode)
				if [ "$cur_mode" = "BYPASS" ]; then
					log "watcher: HAL already in BYPASS mode"
					settled=1
				elif ensure_bypass_mode; then
					log "watcher: restored HAL BYPASS mode"
					settled=1
				else
					retries=$((retries + 1))
					cur_mode=$(hal_mode)
					if [ "$retries" -ge 3 ]; then
						log "watcher: WARN could not restore HAL BYPASS after $retries attempts (HAL=$cur_mode)"
						settled=1
					else
						log "watcher: HAL not yet in BYPASS (attempt $retries/3, HAL=$cur_mode); will retry"
					fi
				fi
			fi
			if [ "$settled" = 1 ]; then
				last_pid="$cur_pid"
				pending_pid=""
				retries=0
			fi
		fi
	done

	cleanup_watcher_pid "$_WATCHER_PID_ENTRY"
}

if [ "${1:-}" = "--watch" ]; then
	watch_audio_hal "${2:-}"
	exit 0
fi

. "$MODDIR/common/apply.sh"

until [ "$(getprop sys.boot_completed 2>/dev/null || true)" = 1 ]; do
	sleep 2
done

if ! preflight_should_fast_exit; then
	# Poll until audio kernel driver, ALSA card, AudioFlinger, and DroidAudio are ready (up to 60s).
	elapsed=0
	while [ "$elapsed" -lt "$BOOT_POLL_TIMEOUT" ]; do
		if compat_runtime && audio_flinger_ready; then
			break
		fi
		sleep 2
		elapsed=$((elapsed + 2))
	done
	if [ "$BOOT_SETTLE_SECS" -gt 0 ]; then
		sleep "$BOOT_SETTLE_SECS"
	fi
fi

# Hold the kernel flock across BOTH apply_main and watcher startup so overlapping runs
# cannot race between apply completion and $WATCHER_PID_FILE creation.
if ! acquire_apply_lock; then
	log "apply already in progress on this boot; skipping concurrent run"
	exit 0
fi
trap 'release_apply_lock' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

if apply_main && [ "$DISABLE_WATCHER" != 1 ] && mounted "$AUDIO_HAL"; then
	init_pid=""
	if [ "${BYPASS_OK:-0}" = 1 ]; then
		init_pid="${LAST_HAL_PID:-}"
	fi
	(
		exec 9>&-
		cd / 2>/dev/null || true
		trap '' HUP
		exec "$SH_BIN" "$MODDIR/service.sh" --watch "$init_pid"
	) </dev/null >/dev/null 2>&1 &
	# Wait briefly for the watcher to record $WATCHER_PID_FILE before releasing the apply lock.
	w=0
	while [ "$w" -lt 2 ] && [ ! -f "$WATCHER_PID_FILE" ]; do
		sleep 1
		w=$((w + 1))
	done
fi
release_apply_lock
