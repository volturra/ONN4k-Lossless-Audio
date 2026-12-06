_ONN_INSTALLER_MODE=1
MODDIR="$MODPATH"
. "$MODPATH/common/compat.sh"

ui_print "- onn 4K Pro Lossless Audio Passthrough"
ui_print "- TrueHD/Atmos + DTS-HD MA/DTS:X"

# Prevent dual service.sh boot races with the upstream TrueHD-only module
# (check both active modules/ and staged modules_update/).
if upstream_conflict_active 1; then
	ui_print "! Conflicting module detected: $UPSTREAM_MOD_ID is installed and enabled."
	ui_print "! Disable or remove it in Magisk first to avoid boot races, then retry."
	abort "! Not installed: conflicting module active. Nothing was changed."
fi

ui_print "- Checking device and firmware"

if [ ! -L "$MODPATH/bin/elf_patcher" ] && [ -f "$MODPATH/bin/elf_patcher" ] && [ ! -x "$MODPATH/bin/elf_patcher" ]; then
	chmod 0755 "$MODPATH/bin/elf_patcher" 2>/dev/null || true
fi

if ! compat_check; then
	ui_print "! $COMPAT_REASON"
	abort "! Not installed: this build is not supported. Nothing was changed."
fi

# Clear any previous failed-boot lockout or stale pending flag when installing/upgrading.
rm -f "$FAILED_FP_FILE" "$PENDING"

ui_print "- Supported: $(getprop ro.product.device 2>/dev/null || true), kernel $(uname -r)"
ui_print "- Nothing is written to system partitions. Changes are made"
ui_print "  in memory after each boot."
ui_print "- After the reboot, lossless passthrough is enabled"
ui_print "  automatically. Use the standard surround sound settings"
ui_print "  (Auto / Manual / None) as normal."
ui_print "- To turn it off: disable or remove it in Magisk and reboot."

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/bin/elf_patcher" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
