# Pure, side-effect-free constants shared across module scripts, tools, and tests.
# Safe to source from any POSIX shell without modifying PATH, umask, or filesystem state.

# Supported device|kernel pairs (t9015rate.ko is built for this exact kernel ABI;
# vendor-only OTAs on the same kernel are adapted dynamically via bin/elf_patcher).
SUPPORTED_PLATFORMS="
jarvis2|5.15.196-android14-11-g3d26c188ef7e-ab14657224
"

# Canonical on-device paths (overridden only in non-root host test mode by compat.sh).
DEFAULT_T9015_KO=/vendor/lib/modules/amlogic-snd-codec-t9015.ko
DEFAULT_AUDIO_HAL=/vendor/lib/hw/audio.primary.amlogic.so
DEFAULT_AMLADECS=/vendor/lib/libamladecs.so
DEFAULT_DTS_LIB=/odm/lib/libHwAudio_dtshd.so
DEFAULT_POLICY=/odm/etc/audio_policy_configuration.xml
DEFAULT_AML_CONFIG=/vendor/etc/aml_audio_config.json
DEFAULT_TVSETTINGS_APK=/system_ext/priv-app/TvSettingsTwoPanel/TvSettingsTwoPanel.apk

TRUEHD_PROP=ro.vendor.platform.is.aml_truehd_passthrough
FORCEDDP_PROP=ro.vendor.platform.is.forceddp

AML_CONFIG_STOCK_SHA256=f960a9910e66cf3ff63ba8794c3ffa7b7e7c469d0cff356c9a6b83eb03daeafe
TVSETTINGS_SHA256=d633d85309b584a60a8c8335b197a75c2a71447675eff9559b61afaf11d163ce
OVERLAY_PKG=com.onn.truehd.settingsoverlay
SOUND_ACTIVITY=com.droidlogic.tv.settings/.SoundActivity
UPSTREAM_MOD_ID=onn_truehd_passthrough
