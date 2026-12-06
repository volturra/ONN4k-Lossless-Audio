# onn 4K Pro — Full Lossless Audio Passthrough

### ⬇️ [Download onn-lossless-passthrough-v3.0.zip](https://github.com/volturra/ONN4k-Lossless-Audio/releases/latest/download/onn-lossless-passthrough-v3.0.zip)
Flash it in Magisk and reboot. [All releases](https://github.com/volturra/ONN4k-Lossless-Audio/releases)

---

**Unlock the full potential of your onn 4K Pro's audio.** This Magisk module
enables **Dolby TrueHD/Atmos** and **DTS-HD Master Audio/DTS:X** bitstream
passthrough over HDMI — the lossless audio formats that Blu-ray and 4K UHD
movies were meant to be heard in.

Out of the box, the onn 4K Pro silently downgrades every lossless audio track
to lossy Dolby Digital Plus or plain PCM before it even reaches your receiver.
You're losing quality on every movie and you'd never know. The hardware is
perfectly capable of sending lossless audio — Amlogic just left it gated in the
firmware.

**This module removes those gates.** One flash, one reboot, and your $20
streaming box sends the same bit-perfect lossless audio that $200+ players do.

## What you get

- **Dolby TrueHD & Dolby Atmos** passthrough — the full lossless Dolby
  experience, not a decode-and-re-wrap
- **DTS-HD Master Audio & DTS:X** passthrough — real lossless DTS (HDMI
  high-bit-rate), not the DTS core downgrade
- **Zero configuration** — the module handles everything behind the scenes
  after each boot
- **Fully reversible** — nothing is written to system partitions. Everything
  runs in memory. Disable the module and reboot to go back to stock
- **Bonus unlocks** — Dolby DRC, DTS DRC, and other hidden audio settings that
  onn left in the firmware but hid from the UI

## Supported formats

| Format | Stock onn behavior | With this module |
|---|---|---|
| Dolby TrueHD | Re-encoded to DD+ | Lossless passthrough |
| Dolby Atmos (TrueHD) | Re-encoded to DD+ | Lossless passthrough |
| DTS-HD Master Audio | Downgraded to DTS core | **Lossless passthrough** |
| DTS:X | Downgraded to DTS core | **Lossless passthrough** |
| Dolby Digital / DD+ | Passthrough | Passthrough (checked) |
| DTS core only (48 kHz and 44.1 kHz) | Passthrough | Passthrough (checked, v2.2) |

## Tested on

Two units, with **different firmware builds** (and different audio HALs):

| | Canadian unit | US unit |
|---|---|---|
| Device | onn 4K Pro Streaming Device (2026), `jarvis2` | same |
| Product | `jarvis2_row` | `jarvis2` |
| Chip | Amlogic S905X5M | same |
| Android | Android TV 14 (API 34) | same |
| Firmware | `URO3.260203.009.A2.15016191` (built 2026-03-12) | `URO3.260203.035.A1.15640252` (built 2026-06-15) |
| Security patch | 2026-02-01 | 2026-06-01 |
| Kernel | `5.15.196-android14-11-g3d26c188ef7e-ab14657224` | same |
| Magisk | 30.7 | 30.7 |

The kernel is the same on both, but the firmware builds differ, and so do their
audio HALs (`audio.primary.amlogic.so`), so a single patched binary can't serve
both.

### Dynamic HAL & wrapper verification

Instead of shipping pre-patched HAL binaries, v3.0 validates and patches your
device's own `audio.primary.amlogic.so`, `libamladecs.so`, and T9015 `.data`
offset in memory at boot using a static ARMv7 patcher (`module/bin/elf_patcher`).
**If any expected byte pattern or offset fails validation, the module fails
closed and changes nothing** (with automatic rollback on stability failure), so it
won't break an unrecognised firmware or OTA update.

| Unit | Firmware | Audio HAL (stock sha256) | Status |
|---|---|---|---|
| Canadian | `URO3.260203.009.A2.15016191` | `139a5fd5…` | Fully tested: DTS-HD MA, DTS:X, TrueHD, DD+ |
| US | `URO3.260203.035.A1.15640252` | `bc26b0cd…` | Fully tested: DTS-HD MA, DTS:X, TrueHD, DD+ |

If you get it working on another firmware, open an issue.

## Install

1. Root your onn 4K Pro with Magisk. Don't have root yet? Use the unlock and
   root script: [onn-4k-pro-2026-unlock-root](https://github.com/kushmint/onn-4k-pro-2026-unlock-root).
2. Flash `onn-lossless-passthrough-v3.0.zip` in Magisk and reboot.
3. About a minute after boot, the sound cuts out briefly as the module kicks in.
4. Done.

If you have the older "TrueHD/Atmos Passthrough" module installed, disable it
first — the two modules patch the same files and can't both be active.

Play a movie with a TrueHD Atmos or DTS-HD MA soundtrack and check your
receiver — it should show the full lossless format instead of PCM or a lossy
re-encode. Use a player that sends the bitstream out (Nova, Kodi, VLC,
Syncler/ExoPlayer all do).

To build the zip yourself: `python3 build-zip.py`

## How it works

Nothing on the system is permanently modified. Everything happens in memory
after boot and is gone on the next reboot if the module is off.

### Real Passthrough mode

The HAL has an internal digital-audio mode: Auto (4) or Bypass (6). In Auto,
Dolby's MS12 engine **decodes TrueHD to 8-channel PCM and re-wraps it as MAT 2.0
(PCM)** — your receiver shows "Dolby Surround PCM". The TrueHD bypass
(`dolby_truehd_bypass_process` → MAT encoder → HDMI) is keyed to Bypass mode in
a dozen places, so the module sets the HAL to **Passthrough (Bypass)** after
boot. That one change is what makes TrueHD/Atmos a true bitstream.

### TrueHD / Atmos

- The HDMI audio link was capped at 96 kHz. TrueHD needs 192 kHz. A small
  kernel module (`t9015rate.ko`) raises that limit in memory.
- The firmware has a TrueHD passthrough switch
  (`ro.vendor.platform.is.aml_truehd_passthrough`), just turned off. The module
  flips it on and disables the "force DD+" flag.
- `AUDIO_FORMAT_DOLBY_TRUEHD` is added to the audio policy surround format list.

### DTS-HD MA / DTS:X

Four pieces, all applied in memory at boot:

**1. Make Android see DTS-HD (two patches to `audio.primary.amlogic.so`).**
The stock HAL *detects* DTS-HD from the receiver's EDID — then hides it.

- `hdmi_encodings` handler (34 bytes): replaces dead logging code with a
  DTS-HD capability check that appends `"dtshd;"` to the response, so the
  DroidLogic framework knows DTS-HD is available.
- `sup_formats` gate (2-byte NOP): removes the check that stopped DTS-HD being
  reported to AudioPolicyManager, so a full DTS-HD profile appears on HDMI Out.

The module also adds `AUDIO_FORMAT_DTS_HD` / `AUDIO_FORMAT_DTS` profiles to the
audio policy XML (`compress offload`, `ms12 direct`, and the HDMI Out device
port) so apps see them in `AudioDeviceInfo.getEncodings()`.

**2. Send the *whole* DTS-HD stream, not just the core.** The stock DTS
"decoder" (`libHwAudio_dtshd.so`, SoftDCA) only strips the DTS core
(~1.5 Mbps) out of a DTS-HD MA stream and frames it. The module mounts a
replacement (`src/dtshd/dtshd_passthrough.c`) that follows the stock library's
ABI — recovered by disassembly — and instead builds an **IEC 61937-5 type IV
(DTS-HD) HBR burst** around the complete core+extension access unit:
`F872 4E1F | Pc | Pd | 01 00 … FE FE | length | DTS data`. The burst timing is
read from each frame's DTS core header: a 512-sample 48 kHz frame (what nearly
every film uses) is padded to 32768 bytes on a 192 kHz × 8 ch link (`Pc=0x0411`);
1024-sample frames use a 65536-byte burst (`Pc=0x0511`), 256-sample frames use a
16384-byte burst (`Pc=0x0311`), and 44.1 kHz streams run the link at 176.4 kHz.
(v2.1 hardcoded the 48 kHz timing, so 44.1 kHz DTS was silent.)

**3. Tell the HAL it's a DTS-HD HBR stream (three patches to `libamladecs.so`).**
The Amlogic decoder wrapper hard-codes the passthrough stream as plain DTS,
stereo, 48 kHz. Three byte-verified patches, made **at boot to your device's own
copy** (and skipped if the bytes aren't what's expected):

- inner format `DTS` → `DTS_HD`
- channel count `2` → `8` (this is what routes it to the HDMI HBR device)
- remove the 48 kHz sample-rate clamp so 192 kHz reaches the HAL

**4. HDMI side.** The HAL opens the HBR device (192 kHz × 8 ch), the kernel
HDMI transmitter is told `CT_DTS_HD`, and the receiver locks to DTS-HD MA.

### Regenerating the pieces

```
# static ARMv7 ELF patcher (patches audio.primary.amlogic.so & libamladecs.so on-device)
sh src/patcher/build.sh                        # needs clang + lld + llvm-strip

# replacement DTS decoder, step 2 above
sh src/dtshd/build.sh --install                # needs clang + lld + llvm-strip/nm (or: make install-dtshd)

# offline reference patchers (optional)
python3 patch_hal.py <stock-CA-HAL> <out>      # Canadian HAL
python3 patch_hal_us.py <stock-US-HAL> <out>   # US HAL
python3 src/dtshd/patch_amladecs.py <in> <out> # same patches elf_patcher makes at boot
```

Every script verifies the expected bytes at each patch site before writing, so
it won't silently produce a broken binary on the wrong input. The full
reverse-engineering notes are in [`src/dtshd/NOTES.md`](src/dtshd/NOTES.md).

## Other settings it unlocks

The module also enables hidden audio options that onn left in the firmware:

- **Dolby DRC Mode** (Line / RF) — dynamic range compression for late-night
  listening
- **DTS DRC Mode** (on / off) — same for DTS content
- **Dialog Enhancer** and **Downmix Mode** — were already there, just had no
  menu path

## Known limitations

- **DTS core-only tracks** (plain DTS 5.1, no HD extension) are sent as a DTS-HD
  burst by the replacement decoder; receivers show them as plain DTS. Checked at
  48 kHz and 44.1 kHz in Just Player (ExoPlayer) and Kodi. 256-, 512-, and
  1024-sample frames (48 kHz and 44.1 kHz, up to 64 KB bursts) all get per-frame
  timing; only streams requiring bursts over 64 KB (e.g. 2048-sample) or
  non-integer HBR rates (e.g. 32 kHz) fall back to 512-sample timing. If a
  plain-DTS file breaks up for you, please open an issue with the player name
  and the file's MediaInfo.
- **"Dolby Atmos" instead of "Dolby TrueHD" on Samsung soundbars.** Over HDMI,
  TrueHD always travels inside a MAT container. Samsung bars (Q990 series) show any
  TrueHD Atmos stream as "Dolby Atmos", so this alone doesn't mean it was decoded.
  v2.0 really did decode TrueHD to PCM-in-MAT (Auto mode); since v2.1 the HAL runs
  in Passthrough and sends the original TrueHD. An AVR that shows the input format
  will show Dolby TrueHD / Atmos.
- **Multichannel AAC in VLC is silent** (the amp shows multichannel PCM, no sound).
  That also happens with the module disabled — VLC never writes audio to the 5.1/7.1
  output on this box. Just Player, Nova and Kodi play the same files fine.
- **96 kHz TrueHD** (rare — mostly music and test files) plays as stereo PCM.
  That's Dolby's own code on the box. 48 kHz TrueHD, which is what movies use,
  works fine.
- **System sounds are silent during lossless playback.** That's normal for any
  device doing bitstream passthrough — the HDMI link is carrying a raw encoded
  stream, so PCM system sounds can't be mixed in. They come back as soon as
  playback stops.
- By default, the module sets the HAL to Passthrough (`BYPASS`) mode at boot so
  supported formats pass through directly. In v3.0, switching Android's sound
  setting back to Automatic is preserved, and if `vendor.audio-hal` restarts
  mid-uptime while Passthrough is selected, the watcher automatically recovers
  `BYPASS` mode.

## Removing it

Disable or remove it in Magisk and reboot. If you can't get into Magisk:

```
adb shell su -c magisk --remove-modules
```

Then reboot. The stock firmware goes back to sending DD+/DTS core, nothing
breaks.

## Source

- `module/` — the Magisk / KernelSU / APatch module
- `module/bin/elf_patcher` — static ARMv7 ELF patcher for the HAL, `libamladecs.so`, and T9015 offset
- `module/hal/libHwAudio_dtshd.so` — replacement DTS decoder
- `src/patcher/` — source and build script for `elf_patcher`
- `tools/verify_on_device.sh` — preflight, postflash, and live recovery ADB verification script
- `src/dtshd/` — replacement DTS decoder source, wrapper patcher, and reverse-engineering notes
- `src/kernel/` — the 192 kHz kernel helper and how to build it
- `src/overlay/` — the Settings overlay and its build script

## Credits

- [Spark-NV](https://github.com/Spark-NV) for the original TrueHD passthrough
  module, kernel helper, and Settings overlay
- DTS-HD MA / DTS:X lossless passthrough, the TrueHD bypass fix, and US-unit
  support by [kushmint](https://github.com/kushmint)

The kernel helper is GPL-2.0.
