#!/system/bin/sh
case "$0" in */*) _d=${0%/*} ;; *) _d=. ;; esac
MODDIR=$(CDPATH='' cd -- "${_d:-/}" && pwd)
_ONN_INSTALLER_MODE=0
. "$MODDIR/common/compat.sh"

yes_no() { if "$@"; then echo yes; else echo no; fi; }

# If the user previously hit a failed-fingerprint lockout, tapping Action clears it for retry.
if [ -f "$FAILED_FP_FILE" ]; then
	rm -f "$FAILED_FP_FILE"
	echo "Cleared previous failed-boot lockout (reboot to retry)."
	echo
fi

# Auto-recover BYPASS only when apply is not in progress, module is active, DroidAudio is still
# set to Passthrough (3), and HAL silently dropped back to AUTO (respects user PCM/Auto changes).
if [ ! -f "$PENDING" ] && module_active &&
   [ "$(digital_mode_get 2>/dev/null || true)" = "3" ] &&
   [ "$(hal_mode)" != "BYPASS" ]; then
	if ensure_bypass_mode; then
		echo "Recovered HAL Passthrough mode (HAL: BYPASS)."
	else
		echo "WARN: HAL did not enter BYPASS after recovery toggle (HAL: $(hal_mode))."
	fi
	echo
fi

"$SYS_BIN/am" start -n "$SOUND_ACTIVITY" >/dev/null 2>&1 &&
	echo "Opened onn's sound menu on the TV." && echo

policy_dump=$("$SYS_BIN/dumpsys" media.audio_policy 2>/dev/null || true)
# Use heredocs rather than printf argv to avoid Linux MAX_ARG_STRLEN (128 KiB) E2BIG under mksh.
policy_has_dtshd() {
	grep -q AUDIO_FORMAT_DTS_HD <<EOF
$policy_dump
EOF
}
hdmi_formats=$(parse_hdmi_out_encodings <<EOF
$policy_dump
EOF
)

echo "onn 4K Pro Lossless Audio Passthrough"
echo
if compat_check; then echo "Firmware:          supported"; else echo "Firmware:          $COMPAT_REASON"; fi
echo "192 kHz helper:    $(yes_no t9015_helper_loaded)"
echo "HAL mounted:       $(yes_no mounted "$AUDIO_HAL")"
echo "libamladecs mount: $(yes_no mounted "$AMLADECS")"
echo "DTS-HD lib mount:  $(yes_no mounted "$DTS_LIB")"
echo "TrueHD switch:     $(getprop "$TRUEHD_PROP" 2>/dev/null || true)"
echo "Force DD+:         $(getprop "$FORCEDDP_PROP" 2>/dev/null || true)"
echo "TrueHD in formats: $(yes_no surround_has_truehd "$POLICY")"
echo "DTS-HD in formats: $(yes_no surround_has_dtshd "$POLICY")"
echo "Hidden options:    $(yes_no aml_config_has_passthrough "$AML_CONFIG")"
echo "HAL passthrough:   $(mode_name "$(digital_mode_get 2>/dev/null || true)") (HAL: $(hal_mode))"
echo "DTS-HD profile:    $(yes_no policy_has_dtshd)"
echo "HDMI Out formats:  $hdmi_formats"
echo
echo "Last log lines:"
tail -n 8 "$LOG" 2>/dev/null || true
