# Pure, side-effect-free constants shared across module scripts, tools, and tests.
# Safe to source from any POSIX shell without modifying PATH, umask, or filesystem state.

SUPPORTED_BUILDS="
jarvis2|5.15.196-android14-11-g3d26c188ef7e-ab14657224|a8d99a85c38e78a7850ae25aa0f29b5f8545d1cf7011f5d73e496b9e1e0e324a
jarvis2|5.15.196-android14-11-g3d26c188ef7e-ab14657224|98a914e0fa1b3755d4caf1db1912f5e7f4eb1e9923f5891786b503c6e3941c43
"

# Audio HAL builds we have patched. The CA and US boxes ship different HAL builds, so the patched
# HAL must match the stock one exactly (otherwise we would mount the wrong build).
HAL_STOCK_CA=139a5fd567cddfb726669d0d4296817ebed4b17495c5af18e04064d184cb58e0
HAL_STOCK_US=bc26b0cda948f2021b35c7c2f95ced32809babc9bedc30a8e817deee2e91b228
HAL_PATCHED_CA=2aaf74134edcf544c396540c1ae6a2b554a97a1c3c09f633ea5b02745ce82638
HAL_PATCHED_US=5a9b8238a36f332eaa11a43130a210b7b26f68b388c5fc590f29c90bf8032b79
# earlier v2.0/v2.1-dev patched builds (patch 3 variants), still recognised if one is mounted
HAL_OLD_CA=f56c5262a1efb5c2d1c70e9380958a24058e3580cdbd2e27284895969dc84a14
HAL_OLD_US=1e11233be59f7cc91693dddb0c7a9898c9a017c71316cf61679a2454e09cc409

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

# libamladecs.so Thumb-2 patch sites (file offset = VA - 0x10000).
AMLADECS_OFF_FMT=0x6490
AMLADECS_OLD_FMT=4ff03060
AMLADECS_NEW_FMT=4ff04060
AMLADECS_OFF_CH=0x64b6
AMLADECS_OLD_CH=0221
AMLADECS_NEW_CH=0821
AMLADECS_OFF_RATE=0x64be
AMLADECS_OLD_RATE=18bf4bf68033
AMLADECS_NEW_RATE=00bf00bf00bf
