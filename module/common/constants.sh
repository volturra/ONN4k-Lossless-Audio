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
MOD_ID=onn_lossless_passthrough
UPSTREAM_MOD_ID=onn_truehd_passthrough
STATE_SUBDIR=onn_lossless
DEFAULT_STATE_DIR="/data/adb/$STATE_SUBDIR"
MANAGER_BIN_DIRS="/data/adb/magisk /data/adb/ksu/bin /data/adb/ap/bin"
DROIDAUDIO=vendor.amlogic.hardware.droidaudio.IDroidAudio/default
DROIDAUDIO_CALL_SET=21
DROIDAUDIO_CALL_GET=22
DROIDAUDIO_PARCEL_SED='s/.*Parcel([[:space:]]*\(0x00000000:[[:space:]]*\)\{0,1\}00000000[[:space:]][[:space:]]*\([0-9a-fA-F]\{8\}\)[^0-9a-fA-F].*/\2/p'
HAL_MODE_SED='s/.*digital_audio_mode *: *\([A-Z_][A-Z_]*\).*/\1/p'

# Structural audio_policy_configuration.xml validator shared by apply.sh and tools/verify_on_device.sh.
POLICY_VALIDATE_AWK='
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
'
