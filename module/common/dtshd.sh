# DTS-HD MA lossless over HDMI HBR. Sourced by apply.sh (or standalone after compat.sh).
#
# Two pieces, applied together or not at all:
#   1. libamladecs.so (the Amlogic decoder wrapper): copy the device's own file, verify every
#      original byte, patch 3 spots, mount the copy. file offset = VA - 0x10000
#        0x6490  MOV.W R0,#0xB000000 -> #0xC000000   raw inner format DTS -> DTS_HD
#        0x64b6  MOVS  R1,#2        -> #8            raw channels 8 -> HAL picks the HBR device
#        0x64be  IT NE; MOVWNE R3,#0xBB80 -> NOPs    stop clamping the raw sample rate to 48 kHz
#   2. libHwAudio_dtshd.so replacement: builds IEC61937-5 type IV (DTS-HD) HBR bursts.
#      Source: src/dtshd/dtshd_passthrough.c
# If the wrapper's bytes are not exactly what we expect (other firmware), nothing is changed and
# DTS Core passthrough keeps working with the stock libraries.

GEN_AMLADECS=$STATE/libamladecs.so
GEN_DTS_LIB=$STATE/libHwAudio_dtshd.so

is_valid_hex() {
	local h="$1"
	[ -n "$h" ] || return 1
	[ $((${#h} % 2)) -eq 0 ] || return 1
	case "$h" in
	*[!0-9a-fA-F]*) return 1 ;;
	esac
	return 0
}

hex_lower() {
	printf '%s' "$1" | "$BB" tr 'A-F' 'a-f'
}

# hex string -> raw bytes on stdout (rejects empty, odd-length, or non-hex input)
hex2bin() {
	local h="$1" pair
	is_valid_hex "$h" || return 1
	while [ -n "$h" ]; do
		pair=${h%"${h#??}"}
		printf '%b' "\\0$(printf '%03o' "0x$pair")"
		h=${h#??}
	done
}

# bytes_at FILE OFFSET COUNT -> lowercase hex string
bytes_at() {
	"$BB" dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null | "$BB" od -An -tx1 | "$BB" tr -d ' \n'
}

# patch_at FILE OFFSET OLDHEX NEWHEX -> 0 if applied, 1 if original bytes did not match
patch_at() {
	local f="$1" off="$2" old new
	is_valid_hex "$3" || return 1
	is_valid_hex "$4" || return 1
	old=$(hex_lower "$3")
	new=$(hex_lower "$4")
	[ ${#old} -eq ${#new} ] || return 1
	[ "$(bytes_at "$f" "$off" $((${#old} / 2)))" = "$old" ] || return 1
	hex2bin "$new" | "$BB" dd of="$f" bs=1 seek="$off" conv=notrunc 2>/dev/null || return 1
	[ "$(bytes_at "$f" "$off" $((${#new} / 2)))" = "$new" ]
}

# Returns 0 and sets DTSHD_MOUNTED=1 when both pieces are mounted. Never fatal.
apply_dtshd() {
	DTSHD_MOUNTED=0
	local lib="$MODDIR/hal/libHwAudio_dtshd.so"
	local tmp_adecs="$GEN_AMLADECS.tmp.$$"
	if [ -z "$BB" ] || [ ! -x "$BB" ]; then
		log "DTS-HD: busybox not available, skipping"
		return 1
	fi
	[ -f "$lib" ] || { log "DTS-HD: replacement decoder not in module, skipping"; return 1; }
	if [ ! -f "$AMLADECS" ] || [ ! -f "$DTS_LIB" ]; then
		log "DTS-HD: wrapper or decoder lib not found, skipping"
		return 1
	fi

	if mounted "$AMLADECS" && mounted "$DTS_LIB"; then
		log "DTS-HD: already mounted"
		DTSHD_MOUNTED=1
		return 0
	fi
	# Clean up any partial 1-of-2 mount before remounting both together.
	if mounted "$AMLADECS" || mounted "$DTS_LIB"; then
		log "DTS-HD: partial mount detected, unbinding before remount"
		unbind "$DTS_LIB" || true
		unbind "$AMLADECS" || true
		if mounted "$DTS_LIB" || mounted "$AMLADECS"; then
			log "DTS-HD: could not unbind partial mount, skipping"
			return 1
		fi
	fi

	ensure_state_dir
	rm -f "$tmp_adecs"
	if ! cp "$AMLADECS" "$tmp_adecs"; then
		log "DTS-HD: could not copy wrapper"
		rm -f "$tmp_adecs"
		return 1
	fi
	if ! patch_at "$tmp_adecs" $((AMLADECS_OFF_FMT)) "$AMLADECS_OLD_FMT" "$AMLADECS_NEW_FMT" ||
	   ! patch_at "$tmp_adecs" $((AMLADECS_OFF_CH)) "$AMLADECS_OLD_CH" "$AMLADECS_NEW_CH" ||
	   ! patch_at "$tmp_adecs" $((AMLADECS_OFF_RATE)) "$AMLADECS_OLD_RATE" "$AMLADECS_NEW_RATE"; then
		log "DTS-HD: libamladecs.so is not the expected build, skipping (DTS Core still works)"
		rm -f "$tmp_adecs"
		return 1
	fi
	if ! finalize_staged_file "$tmp_adecs" "$GEN_AMLADECS" 0644 u:object_r:vendor_file:s0 ||
	   ! stage_file "$lib" "$GEN_DTS_LIB" 0644 u:object_r:vendor_file:s0; then
		log "DTS-HD: failed staging or labeling patched libraries"
		return 1
	fi

	if ! bind "$GEN_AMLADECS" "$AMLADECS"; then
		log "DTS-HD: could not mount patched wrapper"
		return 1
	fi
	if ! bind "$GEN_DTS_LIB" "$DTS_LIB"; then
		log "DTS-HD: could not mount decoder lib, undoing wrapper mount"
		unbind "$AMLADECS" || true
		return 1
	fi
	DTSHD_MOUNTED=1
	log "DTS-HD: patched wrapper + HBR decoder mounted"
	return 0
}
