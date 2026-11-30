# DTS-HD MA lossless over HDMI HBR. Sourced by apply.sh (or standalone after compat.sh).
#
# Two pieces, applied together or not at all:
#   1. libamladecs.so (the Amlogic decoder wrapper): dynamically locate the 52-byte Thumb-2
#      signature via bin/elf_patcher, patch 3 spots, and mount the copy:
#        +0x00  MOV.W R0,#0xB000000 -> #0xC000000   raw inner format DTS -> DTS_HD
#        +0x26  MOVS  R1,#2        -> #8            raw channels 8 -> HAL picks the HBR device
#        +0x2e  IT NE; MOVWNE R3,#0xBB80 -> NOPs    stop clamping the raw sample rate to 48 kHz
#   2. libHwAudio_dtshd.so replacement: builds IEC61937-5 type IV (DTS-HD) HBR bursts.
#      Source: src/dtshd/dtshd_passthrough.c
# If the wrapper's signature is not uniquely found (other firmware), nothing is changed and
# DTS Core passthrough keeps working with the stock libraries.

GEN_AMLADECS=$STATE/libamladecs.so
GEN_DTS_LIB=$STATE/libHwAudio_dtshd.so

unbind_partial_dtshd() {
	log "DTS-HD: partial mount detected, unbinding before remount"
	unbind "$1" || true
	if mounted "$1"; then
		log "DTS-HD: could not unbind partial mount, skipping"
		return 1
	fi
	return 0
}

unbind_orphaned_dts() {
	unbind "$DTS_LIB" || log "DTS-HD: WARN could not unbind orphaned HBR decoder"
}

# Returns 0 and sets DTSHD_MOUNTED=1 when both pieces are active. Never fatal.
apply_dtshd() {
	DTSHD_MOUNTED=0
	local lib="$MODDIR/hal/libHwAudio_dtshd.so"
	local adecs_mounted=0 dts_mounted=0 need_adecs_bind=0 stage_rc=0
	if [ -z "$BB" ] || [ ! -x "$BB" ]; then
		log "DTS-HD: busybox not available, skipping"
		return 1
	fi
	if ! is_exec_file "$ELF_PATCHER"; then
		log "DTS-HD: ELF patcher not available, skipping"
		return 1
	fi
	[ -f "$lib" ] || { log "DTS-HD: replacement decoder not in module, skipping"; return 1; }
	mounted "$AMLADECS" && adecs_mounted=1
	mounted "$DTS_LIB" && dts_mounted=1

	if [ ! -f "$AMLADECS" ] || [ ! -f "$DTS_LIB" ]; then
		[ "$dts_mounted" = 1 ] && unbind_orphaned_dts
		log "DTS-HD: wrapper or decoder lib not found, skipping"
		return 1
	fi

	if [ "$adecs_mounted" = 1 ] && [ "$dts_mounted" = 1 ]; then
		log "DTS-HD: already mounted"
		DTSHD_MOUNTED=1
		return 0
	fi

	# If a partial mount has the wrapper mounted without the HBR decoder, unbind before re-patching.
	if [ "$adecs_mounted" = 1 ]; then
		unbind_partial_dtshd "$AMLADECS" || return 1
	fi

	ensure_state_dir
	# Single elf_patcher invocation in PID 1 mntns: 0 = stock patched & staged, 3 = already patched.
	patch_and_stage_elf patch-amladecs "$AMLADECS" "$GEN_AMLADECS" 0644 u:object_r:vendor_file:s0 || stage_rc=$?
	if [ "$stage_rc" -eq "$PATCH_RC_OK" ]; then
		need_adecs_bind=1
	elif [ "$stage_rc" -eq "$PATCH_RC_ALREADY_PATCHED" ]; then
		if [ "$dts_mounted" = 1 ]; then
			log "DTS-HD: wrapper already patched on disk and HBR decoder mounted"
			DTSHD_MOUNTED=1
			return 0
		fi
	else
		[ "$dts_mounted" = 1 ] && unbind_orphaned_dts
		if [ "$stage_rc" -ge 126 ]; then
			log "DTS-HD: $(patcher_exec_error_reason "$stage_rc")"
		elif [ "$stage_rc" -eq "$PATCH_RC_STAGE_ERR" ]; then
			[ -n "$PATCH_ERR" ] && log "DTS-HD: patch-amladecs: $PATCH_ERR"
			log "DTS-HD: failed staging or labeling patched libraries"
		elif [ -n "$PATCH_ERR" ]; then
			log "DTS-HD: $PATCH_ERR (DTS Core still works)"
		else
			log "DTS-HD: libamladecs.so is not compatible, skipping (DTS Core still works)"
		fi
		return 1
	fi

	if ! stage_file "$lib" "$GEN_DTS_LIB" 0644 u:object_r:vendor_file:s0; then
		[ "$dts_mounted" = 1 ] && unbind_orphaned_dts
		log "DTS-HD: failed staging or labeling patched libraries"
		return 1
	fi

	if [ "$dts_mounted" = 1 ]; then
		unbind_partial_dtshd "$DTS_LIB" || return 1
	fi

	if [ "$need_adecs_bind" = 1 ]; then
		if ! bind "$GEN_AMLADECS" "$AMLADECS"; then
			log "DTS-HD: could not mount patched wrapper"
			return 1
		fi
	fi
	if ! bind "$GEN_DTS_LIB" "$DTS_LIB"; then
		if [ "$need_adecs_bind" = 1 ]; then
			log "DTS-HD: could not mount decoder lib, undoing wrapper mount"
			unbind "$AMLADECS" || true
		else
			log "DTS-HD: could not mount decoder lib"
		fi
		return 1
	fi
	DTSHD_MOUNTED=1
	if [ "$need_adecs_bind" = 1 ]; then
		log "DTS-HD: patched wrapper + HBR decoder mounted"
	else
		log "DTS-HD: wrapper already patched on disk; HBR decoder mounted"
	fi
	return 0
}
