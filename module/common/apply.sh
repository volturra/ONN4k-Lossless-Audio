# Pure library for applying, verifying, and rolling back lossless audio passthrough.
# Sourced by service.sh, which invokes apply_main once the box has finished booting.
#
# Roughly:
#   1. load t9015rate.ko so the HDMI audio link can run at 192 kHz
#   2. mount the patched audio HAL with DTS-HD support
#   3. mount a copy of the audio policy with TrueHD and DTS_HD added
#   4. mount a copy of aml_audio_config.json with hidden options turned on
#   5. flip the TrueHD prop on and the "always DD+" prop off
#   5b. DTS-HD MA lossless over HDMI HBR: patched libamladecs.so + replacement DTS decoder (common/dtshd.sh)
#   6. restart audio so it all takes effect
#   7. set the HAL to real Passthrough (BYPASS) mode so TrueHD/DTS-HD bitstreams go through raw
#   8. verify post-apply audio service PID stability before clearing the crash-guard flag
#   9. turn on (or disable on APK mismatch) the "Audio output mode" row in Settings
#
# If anything goes wrong partway, everything done so far is put back.

GEN_HAL=$STATE/audio.primary.amlogic.so
GEN_POLICY=$STATE/audio_policy_configuration.xml
GEN_AML_CONFIG=$STATE/aml_audio_config.json
HELPER=$MODDIR/kernel/t9015rate.ko

STABILITY_SOAK_SECS=$(cfg_val 10 "${STABILITY_SOAK_SECS:-}")
AUDIO_RESTART_SETTLE_SECS=$(cfg_val 3 "${AUDIO_RESTART_SETTLE_SECS:-}")

. "$MODDIR/common/dtshd.sh"

set_status() {
	local clean text
	clean=$(printf '%s' "$1" | tr '\r\n' '  ')
	text=$(printf '%s\n' "$clean" | sed 's/[&|\\]/\\&/g')
	atomic_write_mode_cmd "$MODDIR/module.prop" 0644 sed "s|^description=.*|description=$text|" "$MODDIR/module.prop" || true
	log "status: $clean"
}

redact_kptrs() {
	sed -E 's/(0x)?[fF]{4}[0-9a-fA-F]{12}/<redacted>/g'
}

wait_svc_state() {
	local svc="$1" want="$2" timeout="$3" i=0
	while [ "$i" -lt "$timeout" ]; do
		[ "$(getprop "init.svc.$svc" 2>/dev/null || true)" = "$want" ] && return 0
		sleep 1
		i=$((i + 1))
	done
	return 1
}

stop_svc() {
	"$SYS_BIN/stop" "$1" 2>/dev/null || true
	wait_svc_state "$1" stopped 5 || true
}

audio_services_running() {
	[ "$(getprop init.svc.vendor.audio-hal 2>/dev/null || true)" = running ] &&
		[ "$(getprop init.svc.audioserver 2>/dev/null || true)" = running ]
}

audio_stop() {
	# Stop audioserver and wait for it to exit BEFORE stopping vendor.audio-hal.
	stop_svc audioserver
	stop_svc vendor.audio-hal
}

audio_start_and_wait() {
	local elapsed=0 budget=30 hal_pid as_pid hal_pid2 as_pid2
	# Start vendor.audio-hal and wait briefly for it to come up before audioserver.
	"$SYS_BIN/start" vendor.audio-hal
	wait_svc_state vendor.audio-hal running 10 || true
	"$SYS_BIN/start" audioserver

	while [ "$elapsed" -lt "$budget" ]; do
		if audio_services_running && audio_flinger_ready; then
			hal_pid=$(service_pid vendor.audio-hal || true)
			as_pid=$(service_pid audioserver || true)
			if [ "$AUDIO_RESTART_SETTLE_SECS" -gt 0 ]; then
				sleep "$AUDIO_RESTART_SETTLE_SECS"
				elapsed=$((elapsed + AUDIO_RESTART_SETTLE_SECS))
			fi
			hal_pid2=$(service_pid vendor.audio-hal || true)
			as_pid2=$(service_pid audioserver || true)
			if audio_services_running &&
			   [ "$hal_pid" = "$hal_pid2" ] &&
			   [ "$as_pid" = "$as_pid2" ]; then
				LAST_HAL_PID="$hal_pid2"
				LAST_AS_PID="$as_pid2"
				if [ -z "$LAST_HAL_PID" ] || [ -z "$LAST_AS_PID" ]; then
					log "WARN: could not resolve audio service PIDs (hal='${LAST_HAL_PID}' as='${LAST_AS_PID}')"
				fi
				return 0
			fi
		fi
		sleep 1
		elapsed=$((elapsed + 1))
	done
	return 1
}

audio_restart() {
	audio_stop
	audio_start_and_wait
}

droidaudio_start_and_wait() {
	"$SYS_BIN/start" droidaudio
	wait_for_droidaudio 20 1
}

droidaudio_restart() {
	stop_svc droidaudio
	droidaudio_start_and_wait
}

load_orig_props_for_boot() {
	local cur_boot saved_boot
	[ -f "$ORIG_PROPS_FILE" ] || return 1
	cur_boot=$(current_boot_id)
	saved_boot=$(sed -n 's/^boot=//p' "$ORIG_PROPS_FILE" 2>/dev/null | head -n 1)
	if [ -n "$cur_boot" ] && [ "$saved_boot" = "$cur_boot" ]; then
		OLD_TRUEHD=$(sed -n 's/^truehd=//p' "$ORIG_PROPS_FILE" 2>/dev/null | head -n 1)
		OLD_FORCEDDP=$(sed -n 's/^forceddp=//p' "$ORIG_PROPS_FILE" 2>/dev/null | head -n 1)
		return 0
	fi
	return 1
}

# Capture stock prop values once per boot so re-running apply_main does not clobber them.
capture_orig_props() {
	local cur_boot
	if load_orig_props_for_boot; then
		return 0
	fi
	cur_boot=$(current_boot_id)
	OLD_TRUEHD=$(getprop "$TRUEHD_PROP" 2>/dev/null || true)
	OLD_FORCEDDP=$(getprop "$FORCEDDP_PROP" 2>/dev/null || true)
	atomic_write_cmd "$ORIG_PROPS_FILE" printf 'boot=%s\ntruehd=%s\nforceddp=%s\n' \
		"$cur_boot" "$OLD_TRUEHD" "$OLD_FORCEDDP" || true
}

restore_prop_value() {
	local prop="$1" val="$2"
	if [ -n "$val" ]; then
		"$RESETPROP" "$prop" "$val" 2>/dev/null || true
	else
		"$RESETPROP" --delete "$prop" 2>/dev/null || true
	fi
}

rollback() {
	local target
	log "rolling back"
	# Stop audio services FIRST so mmap'd vendor .so/config bind mounts are not EBUSY during umount.
	audio_stop
	stop_svc droidaudio

	for target in "$DTS_LIB" "$AMLADECS" "$AML_CONFIG" "$POLICY" "$AUDIO_HAL"; do
		unbind "$target" || log "WARN: could not unbind $target"
	done

	if [ -n "$RESETPROP" ] && [ -x "$RESETPROP" ] &&
	   { [ "${PROPS_MODIFIED:-0}" = 1 ] || load_orig_props_for_boot; }; then
		restore_prop_value "$TRUEHD_PROP" "${OLD_TRUEHD:-}"
		restore_prop_value "$FORCEDDP_PROP" "${OLD_FORCEDDP:-}"
	fi
	if t9015_helper_loaded; then
		"$SYS_BIN/rmmod" t9015rate 2>/dev/null || log "WARN: could not unload t9015rate"
	fi
	audio_start_and_wait || log "audio services did not restart after rollback"
	droidaudio_start_and_wait || log "vendor audio service did not restart after rollback"
	if restore_orig_mode; then
		rm -f "$ORIG_MODE_FILE"
	fi
	overlay_set disable || true
}

# action: "" (disable overlay only),
#         "lockout" (disable overlay + restore orig_mode once + record failed_fingerprint),
#         "rollback" (full rollback + record failed_fingerprint).
fail() {
	local reason="$1" action="${2:-}"
	log "FAILED: $reason"
	if [ "$action" = rollback ]; then
		rollback
	else
		overlay_set disable || true
		if [ "$action" = lockout ]; then
			restore_orig_mode_once
		fi
	fi
	if [ "$action" = rollback ] || [ "$action" = lockout ]; then
		if [ -n "${BUILD_FP:-}" ]; then
			atomic_write_cmd "$FAILED_FP_FILE" failed_fp_key "$BUILD_FP" || true
		fi
	fi
	rm -f "$PENDING"
	set_status "Inactive: $reason. Nothing is changed. Log: $LOG"
	return 1
}

# Inject DTS_HD into the audio policy:
#   1. Add DTS_HD profile to "compress offload" mixPort (DIRECT+COMPRESS_OFFLOAD,
#      no HW_AV_SYNC — avoids the audioserver crash from tunnel outputs)
#   2. Add DTS_HD profile to "ms12 direct" mixPort (DIRECT only)
#   3. Add DOLBY_TRUEHD and DTS_HD to the <surroundSound> format list
#   4. Add DTS and DTS_HD profiles to the HDMI Out device port so
#      AudioDeviceInfo.getEncodings() exposes them to apps
DTS_HD_ATTRS='samplingRates="44100 48000 88200 96000 192000" channelMasks="AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1"'
DTS_HD_PROFILE="<profile name=\"dtshd raw\" format=\"AUDIO_FORMAT_DTS_HD\" $DTS_HD_ATTRS />"

validate_policy() {
	cat_effective "$1" | run_awk '
		/<surroundSound>/ { in_ss = 1 }
		in_ss && /AUDIO_FORMAT_DOLBY_TRUEHD/ { ss_thd = 1 }
		in_ss && /AUDIO_FORMAT_DTS_HD/ { ss_dts = 1 }
		in_ss && /<\/surroundSound>/ { in_ss = 0 }

		/name="compress offload"/ && !/\/>/ { in_co = 1 }
		in_co && /AUDIO_FORMAT_DTS_HD/ { co_ok = 1 }
		in_co && (/<\/mixPort>/ || /<\/mixPorts>/) { in_co = 0 }

		/name="ms12 direct"/ && !/\/>/ { in_ms = 1 }
		in_ms && /AUDIO_FORMAT_DTS_HD/ { ms_ok = 1 }
		in_ms && (/<\/mixPort>/ || /<\/mixPorts>/) { in_ms = 0 }

		/tagName="HDMI Out"/ && /role="sink"/ && !/\/>/ { in_hdmi = 1 }
		in_hdmi && /AUDIO_FORMAT_DTS_HD/ { hdmi_ok = 1 }
		in_hdmi && (/<\/devicePort>/ || /<\/devicePorts>/) { in_hdmi = 0 }

		/<\/audioPolicyConfiguration>/ { has_end = 1 }

		END { exit !(ss_thd && ss_dts && co_ok && ms_ok && hdmi_ok && has_end) }
	' 2>/dev/null
}

make_policy() {
	local tmp="$GEN_POLICY.tmp.$$"
	rm -f "$tmp"
	run_awk -v dtshd_profile="$DTS_HD_PROFILE" -v dtshd_attrs="$DTS_HD_ATTRS" '
		# Insert DTS_HD profile into compress offload and ms12 direct mixPorts
		/name="compress offload"/ || /name="ms12 direct"/ { in_mix = 1; has_dtshd_mix = 0 }
		in_mix && /AUDIO_FORMAT_DTS_HD/ { has_dtshd_mix = 1 }
		in_mix && /<\/mixPort>/ {
			if (!has_dtshd_mix) {
				match($0, /^[ \t]*/)
				indent = substr($0, 1, RLENGTH) "    "
				print indent dtshd_profile
			}
			in_mix = 0
		}
		# Expand bare HDMI Out device port to include DTS and DTS_HD profiles
		/tagName="HDMI Out"/ && /role="sink"/ && /\/>/ {
			match($0, /^[ \t]*/)
			indent = substr($0, 1, RLENGTH)
			sub(/\/>/, ">", $0)
			print
			print indent "    <profile name=\"\" format=\"AUDIO_FORMAT_DTS\" samplingRates=\"32000 44100 48000\" channelMasks=\"AUDIO_CHANNEL_OUT_MONO AUDIO_CHANNEL_OUT_STEREO AUDIO_CHANNEL_OUT_5POINT1 AUDIO_CHANNEL_OUT_7POINT1\" />"
			print indent "    <profile name=\"\" format=\"AUDIO_FORMAT_DTS_HD\" " dtshd_attrs " />"
			print indent "</devicePort>"
			next
		}
		# Insert DTS_HD into surroundSound format list
		/<surroundSound>/ { in_ss = 1 }
		in_ss && /<\/formats>/ && !ss_done {
			match($0, /^[ \t]*/)
			indent = substr($0, 1, RLENGTH) "    "
			if (!has_truehd) print indent "<format name=\"AUDIO_FORMAT_DOLBY_TRUEHD\" />"
			if (!has_dtshd)  print indent "<format name=\"AUDIO_FORMAT_DTS_HD\" />"
			ss_done = 1
		}
		in_ss && /AUDIO_FORMAT_DOLBY_TRUEHD/ { has_truehd = 1 }
		in_ss && /AUDIO_FORMAT_DTS_HD/ { has_dtshd = 1 }
		{ print }
		/<\/surroundSound>/ { in_ss = 0 }
	' "$POLICY" > "$tmp" || { rm -f "$tmp"; return 1; }
	validate_policy "$tmp" || { rm -f "$tmp"; return 1; }
	finalize_staged_file "$tmp" "$GEN_POLICY" 0644 u:object_r:vendor_configs_file:s0
}

make_aml_config() {
	local tmp="$GEN_AML_CONFIG.tmp.$$"
	rm -f "$tmp"
	cat > "$tmp" <<-'EOF' || { rm -f "$tmp"; return 1; }
	{
	    "HDMITX_Src_Select": 4,
	    "HDMITX_Multi_CH_Src_Select": 3,
	    "HDMITX_HBR_Src_Select": 3,
	    "Passthrough_Audio_Config": 1,
	    "Dolby_DRC_Audio_Config": 1,
	    "Dts_DRC_Audio_Config": 1
	}
	EOF
	finalize_staged_file "$tmp" "$GEN_AML_CONFIG" 0644 u:object_r:vendor_configs_file:s0
}

verify_post_apply_stability() {
	local elapsed=0 cur_hal cur_as
	while [ "$elapsed" -lt "$STABILITY_SOAK_SECS" ]; do
		sleep 2
		elapsed=$((elapsed + 2))
		audio_services_running || return 1
		cur_hal=$(service_pid vendor.audio-hal || true)
		cur_as=$(service_pid audioserver || true)
		if [ -n "${LAST_HAL_PID:-}" ] && [ "$cur_hal" != "$LAST_HAL_PID" ]; then
			log "stability check failed: vendor.audio-hal PID changed ($LAST_HAL_PID -> $cur_hal)"
			return 1
		fi
		if [ -n "${LAST_AS_PID:-}" ] && [ "$cur_as" != "$LAST_AS_PID" ]; then
			log "stability check failed: audioserver PID changed ($LAST_AS_PID -> $cur_as)"
			return 1
		fi
	done
	return 0
}

# One-shot restore of the user's pre-module DroidAudio mode on crash-disable or OTA mismatch.
# Deletes $ORIG_MODE_FILE once restored so subsequent boots never clobber later user changes.
restore_orig_mode_once() {
	if [ -f "$ORIG_MODE_FILE" ]; then
		wait_for_droidaudio 30 1 || true
		if restore_orig_mode; then
			rm -f "$ORIG_MODE_FILE"
		fi
	fi
}

# Single source of truth for preflight fast-exit conditions (used by service.sh to skip the 60s
# audio readiness poll when _apply_main_locked will exit immediately).
preflight_should_fast_exit() {
	if pending_is_cross_boot || is_fp_locked_out || upstream_conflict_active 0 || ! compat_check 1; then
		return 0
	fi
	if [ -z "$RESETPROP" ] || [ ! -x "$RESETPROP" ]; then
		return 0
	fi
	return 1
}

log_redacted() {
	if [ -n "$1" ]; then
		printf '%s\n' "$1" | redact_kptrs >> "$LOG"
	fi
}

_apply_main_locked() {
	local cur_boot base adj_base mode insmod_err hal_need_bind=0 stage_rc hal_out hal_reason
	ensure_state_dir
	BUILD_FP=$(getprop ro.build.fingerprint 2>/dev/null || true)
	OLD_TRUEHD=""
	OLD_FORCEDDP=""
	PROPS_MODIFIED=0
	LAST_HAL_PID=""
	LAST_AS_PID=""
	DTSHD_MOUNTED=0
	BYPASS_OK=0

	log "---- boot $(getprop ro.boot.bootreason 2>/dev/null || true) uptime $(cut -d' ' -f1 "$PROC_ROOT/uptime" 2>/dev/null || echo 0)s fp=$BUILD_FP"

	cur_boot=$(current_boot_id)
	if [ -f "$PENDING" ]; then
		if pending_is_cross_boot; then
			rm -f "$PENDING"
			stop_watcher
			overlay_set disable || true
			touch "$MODDIR/disable"
			restore_orig_mode_once
			set_status "Disabled itself: the box rebooted while passthrough was being applied. Re-enable in Magisk and reboot to try again. Log: $LOG"
			return 1
		fi
		rm -f "$PENDING"
		log "WARN: stale same-boot apply.pending found; continuing"
	fi

	if is_fp_locked_out "$BUILD_FP"; then
		stop_watcher
		fail "previous apply failed on this firmware ($BUILD_FP); tap Action in Magisk to retry"
		return 1
	fi

	if upstream_conflict_active 0; then
		stop_watcher
		fail "conflicting module $UPSTREAM_MOD_ID is active; disable or remove it in Magisk"
		return 1
	fi

	if ! compat_check 1; then
		stop_watcher
		restore_orig_mode_once
		fail "$COMPAT_REASON"
		return 1
	fi

	if [ -z "$RESETPROP" ] || [ ! -x "$RESETPROP" ]; then
		stop_watcher
		fail "resetprop not found"
		return 1
	fi

	if ! compat_runtime; then
		# Do not kill an active watcher if a manual re-run hits a transient runtime readiness check.
		if module_active; then
			log "WARN: runtime readiness check failed while already active ($COMPAT_REASON)"
			return 1
		fi
		fail "$COMPAT_REASON"
		return 1
	fi

	# Validate and stage patched HAL in a single pass BEFORE stopping watcher, arming $PENDING,
	# loading kernel modules, or mutating mounts.
	if mounted "$AUDIO_HAL"; then
		stage_rc=0
		hal_out=$(run_elf_patcher check-hal "$AUDIO_HAL" 2>&1) || stage_rc=$?
		if [ "$stage_rc" -ne 0 ] || [ "$hal_out" != patched ]; then
			[ "$stage_rc" -ne 0 ] && [ -n "$hal_out" ] && log "check-hal: $hal_out"
			if [ "$stage_rc" -eq 0 ]; then
				hal_reason="mounted audio HAL is not patched"
			else
				hal_reason=$(hal_patcher_error_reason "$stage_rc")
			fi
			restore_orig_mode_once
			fail "$hal_reason"
			return 1
		fi
		log "patched HAL already mounted"
	else
		stage_rc=0
		patch_and_stage_elf patch-hal "$AUDIO_HAL" "$GEN_HAL" 0644 u:object_r:vendor_file:s0 || stage_rc=$?
		if [ "$stage_rc" -eq "$PATCH_RC_OK" ]; then
			hal_need_bind=1
		elif [ "$stage_rc" -eq "$PATCH_RC_ALREADY_PATCHED" ]; then
			log "audio HAL already patched on disk; skipping bind mount"
		else
			[ -n "$PATCH_ERR" ] && log "patch-hal: $PATCH_ERR"
			if [ "$stage_rc" -eq "$PATCH_RC_STAGE_ERR" ]; then
				hal_reason="could not stage or label the patched HAL"
			else
				hal_reason=$(hal_patcher_error_reason "$stage_rc")
			fi
			restore_orig_mode_once
			fail "$hal_reason"
			return 1
		fi
	fi

	# Read-only validation and staging passed: stop any previous watcher and arm crash guard
	# right before mutating kernel modules, mounts, or audio services.
	stop_watcher
	atomic_write_text "$PENDING" "${cur_boot:-unknown}" || touch "$PENDING"
	sync

	# 1. Kernel helper for 192 kHz HDMI audio (needed for TrueHD), adapting .data offset dynamically
	if ! t9015_helper_loaded; then
		base=$(t9015_data_base)
		is_nonzero_hex_addr "$base" || { fail "could not read the codec driver's address" lockout; return 1; }
		if ! adj_base=$(run_elf_patcher find-t9015-offset "$T9015_KO" "$base" 2>&1) ||
		   ! is_nonzero_hex_addr "$adj_base"; then
			log_redacted "$adj_base"
			fail "could not compute the codec driver's .data offset" lockout
			return 1
		fi
		if ! insmod_err=$("$SYS_BIN/insmod" "$HELPER" data_base="$adj_base" 2>&1); then
			log_redacted "$insmod_err"
			dmesg 2>/dev/null | grep t9015rate | tail -n 3 | redact_kptrs >> "$LOG" || true
			fail "kernel helper refused to load" lockout
			return 1
		fi
		log "kernel helper loaded"
	fi

	# 2. Mount the on-device patched HAL staged above
	if [ "$hal_need_bind" = 1 ]; then
		bind "$GEN_HAL" "$AUDIO_HAL" || { fail "could not mount the patched HAL" rollback; return 1; }
		log "patched HAL mounted"
	fi

	# 3. Audio policy with TrueHD and DTS_HD in surround formats, mixPorts, and HDMI Out
	if ! mounted "$POLICY" && ! validate_policy "$POLICY"; then
		make_policy || { fail "could not build the edited audio policy" rollback; return 1; }
		bind "$GEN_POLICY" "$POLICY" || { fail "could not mount the edited audio policy" rollback; return 1; }
		log "audio policy mounted"
	fi

	# 4. HAL config with hidden options enabled
	if ! mounted "$AML_CONFIG" && ! aml_config_has_passthrough "$AML_CONFIG"; then
		make_aml_config || { fail "could not write the audio HAL config" rollback; return 1; }
		bind "$GEN_AML_CONFIG" "$AML_CONFIG" || { fail "could not mount the audio HAL config" rollback; return 1; }
		log "audio HAL config mounted"
	fi

	# 5. Props for TrueHD (memory only, gone on reboot)
	capture_orig_props
	PROPS_MODIFIED=1
	"$RESETPROP" "$TRUEHD_PROP" true || { fail "could not set $TRUEHD_PROP" rollback; return 1; }
	"$RESETPROP" "$FORCEDDP_PROP" false || { fail "could not set $FORCEDDP_PROP" rollback; return 1; }
	log "props set ($TRUEHD_PROP was '$OLD_TRUEHD', $FORCEDDP_PROP was '$OLD_FORCEDDP')"

	# 5b. DTS-HD MA lossless (HBR). Non-fatal: if the wrapper is not the expected build this is
	#     skipped and DTS Core passthrough keeps working with the stock libraries.
	apply_dtshd || log "DTS-HD MA lossless not enabled (see above); DTS Core only"

	# 6. Restart audio services so they pick up the new HAL and policy
	audio_restart || { fail "audio services did not come back" rollback; return 1; }
	droidaudio_restart || { fail "vendor audio service did not come back" rollback; return 1; }
	log "audio services restarted (hal_pid=${LAST_HAL_PID:-?} as_pid=${LAST_AS_PID:-?})"

	# 7. Record the user's original DroidAudio mode once (right before mutating it), then set BYPASS.
	mode=$(digital_mode_get 2>/dev/null || true)
	if [ ! -f "$ORIG_MODE_FILE" ] && is_valid_mode "$mode"; then
		atomic_write_text "$ORIG_MODE_FILE" "$mode" || true
	fi
	if ensure_bypass_mode; then
		BYPASS_OK=1
		log "DroidAudio mode set (was: $(mode_name "$mode"), now: $(mode_name "$(digital_mode_get 2>/dev/null || true)"), HAL: BYPASS)"
	else
		BYPASS_OK=0
		log "WARN: HAL did not enter BYPASS after 1->3 toggle (mode=$(mode_name "$(digital_mode_get 2>/dev/null || true)"), HAL=$(hal_mode)); watcher will retry"
	fi

	# 8. Hold crash-guard flag across a short stability soak so delayed audio-HAL crash loops roll back.
	if ! verify_post_apply_stability; then
		fail "audio services crashed shortly after apply" rollback
		return 1
	fi

	rm -f "$PENDING" "$FAILED_FP_FILE"

	# 9. Settings row (explicitly disable overlay if an OTA changed TvSettingsTwoPanel.apk)
	if settings_overlay_compatible; then
		if overlay_set enable; then
			log "Settings row enabled"
		fi
	else
		overlay_set disable || true
		log "Settings overlay disabled (TvSettings APK mismatch)"
	fi

	if [ "$DTSHD_MOUNTED" = 1 ]; then
		set_status "Active. TrueHD/Atmos + DTS-HD MA lossless passthrough enabled. Use surround sound settings (Auto/Manual) as normal. Log: $LOG"
	else
		set_status "Active. TrueHD/Atmos lossless + DTS Core passthrough (DTS-HD MA not available on this build). Log: $LOG"
	fi
	return 0
}

apply_main() {
	local rc owned_lock=0
	if [ "${_APPLY_LOCK_HELD:-0}" != "1" ]; then
		if ! acquire_apply_lock; then
			log "apply already in progress on this boot; skipping concurrent run"
			return 1
		fi
		owned_lock=1
	fi
	if _apply_main_locked; then
		rc=0
	else
		rc=$?
	fi
	if [ "$owned_lock" = "1" ]; then
		release_apply_lock
	fi
	return "$rc"
}
