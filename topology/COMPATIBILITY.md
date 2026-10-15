# Topology compatibility

`sof-hda-generic-2ch-galaxybook4.tplg` is built from SOF v2.14.1 sources
(topology ABI 3:29:1). This page lists which SOF firmware releases and kernels
it is expected to work with, and why.

## What the topology needs at run time

- The Intel-signed SOF IPC4 firmware for Meteor Lake,
  `intel/sof-ipc4/mtl/sof-mtl.ri` (or `.ri.xz`, `.ri.zst`) below
  `/lib/firmware` or `/usr/lib/firmware`. Distributions package it as
  `alsa-sof-firmware` (Fedora), `firmware-sof-signed` (Debian, Ubuntu) and
  `sof-firmware` (Arch Linux, openSUSE).
- Five modules built into that firmware: COPIER, GAIN, EQIIR, TDFB and DRC. The topology loads no external module libraries.
- ChainDMA in the firmware and in the kernel. The analog PCM ("HDA Analog") and
  the three HDMI PCMs use it; the microphone PCM ("DMIC Raw") does not.

The kernel logs the topology ABI ("Topology: ABI 3:29:1 Kernel ABI ...") but
does not check it for IPC4 topologies (`sound/soc/sof/ipc4-topology.c`:
"TODO: Add ABI compatibility check"). What matters is that every module UUID
in the topology is in the firmware's module manifest: while loading the
topology the kernel looks each one up there, tries to load a missing one as an
external library, and fails the topology load if that does not work.

## Effects on the UCM profile

alsa-ucm-conf configures this card with `ucm2/Intel/sof-hda-dsp`. Two things
differ from the stock topology, and neither is a fault:

- With the stock topology, enabling the Speaker device loads a 100 Hz
  high-pass EQ and the `speaker_default` DRC into the post-mixer DSP stages.
  This topology has no such stages, so UCM skips both; every write is guarded
  by a `ControlExists` condition.
- UCM decides between IPC3 and IPC4 by looking for the control
  "Post Mixer Analog Playback IIR Eq bytes". It does not exist here, so UCM
  sets `SOFIPCVer` to `ipc3` and `BlobPath` to `blobs/sof/ipc3` although the
  firmware runs IPC4. The only other use of `SOFIPCVer` selects a mono
  microphone PCM on machines with one DMIC; this laptop has two.

## Tested

Firmware 2.14.1.1 from sof-bin v2025.12.2, Linux 7.2: the topology loads, and
"HDA Analog" plays at 44.1, 48, 96 and 192 kHz in S16_LE and S32_LE with the
stream rate reaching the codec.

## Firmware releases

Each sof-bin release below was checked in two ways: the module manifest of its
Intel-signed `sof-mtl.ri` was searched for the five modules and for the
ChainDMA code, and its own `sof-hda-generic-2ch.tplg` was compared with this
topology's microphone and HDMI objects using `check.sh --stock`. Every release
listed contains all five modules and ChainDMA, and every one uses ChainDMA for
its HDMI PCMs.

- **sof-bin v2023.12.1** (firmware 2.8.1.1). The stock microphone pipeline of
  this release is a different design (no TDFB or DRC), and its HDMI PCMs are
  48 kHz only. Not tested and not recommended.
- **sof-bin v2024.09.2** (firmware 2.11.1.1). The microphone pipeline runs the
  same modules with gain and EQ in the opposite order. Probably works; not
  tested.
- **sof-bin v2025.01** (firmware 2.12.0.1). Microphone and HDMI objects are
  identical to this topology. Expected to work; not tested. Shipped by
  Debian 13 (`firmware-sof-signed` 2025.01-1; its `sof-mtl.ri` is byte-identical
  to the sof-bin one).
- **sof-bin v2025.05.1** (firmware 2.13.0.1). Its `sof-hda-generic-2ch.tplg` is
  byte-identical to the one in v2025.12.2. Expected to work; not tested.
- **sof-bin v2025.12.2** (firmware 2.14.1.1). Tested. Shipped by Fedora 43 and
  44 (`alsa-sof-firmware` 2025.12.2), Ubuntu 26.04 (`firmware-sof-signed`
  2025.12.2) and Ubuntu 24.04: its `firmware-sof-signed` 2023.12.1-1ubuntu1.11
  update carries the same `sof-mtl.ri` and the same `sof-hda-generic-2ch.tplg`
  as sof-bin v2025.12.2, byte for byte.
- **sof-bin v2026.09, v2026.09.1, v2026.09.2** (firmware 2.15.0.1). The stock
  topology equals this one plus four tokens on the microphone and HDMI objects:
  pipeline direction (211, 212) and DP-domain stack and heap sizes (420, 421).
  The kernel uses the direction only to keep playback and echo-reference routes
  apart, and sends the sizes only for modules the topology places in the DP
  domain. Neither this topology nor the stock one names a domain, so the kernel
  takes it from the firmware manifest, which marks all five modules as LL in
  both 2.14.1 and 2.15.0. The three releases carry the same `sof-mtl.ri`.
  Expected to work; not tested. Shipped by Arch Linux (`sof-firmware`
  2026.09.2), openSUSE Tumbleweed and Debian testing and unstable (2026.09.1),
  Ubuntu 26.10 (2026.09), and Fedora 45 and later; Fedora 44 has 2026.09.2 in
  testing.

The firmware version can be read without loading it: in the decompressed
`sof-mtl.ri`, the four little-endian 16-bit words 28 bytes after the `$AM1`
marker are major, minor, hotfix and build (2, 14, 1, 1 for v2025.12.2). After
boot the kernel logs it as "Booted firmware version: 2.14.1.1".

## Kernel

- ChainDMA on HDA links exists since Linux 6.4. Later fixes that matter for
  the analog PCM:
  - 6.9: a PCM that is opened and closed without starting (sound servers probe
    devices this way) no longer makes the firmware report "Unsupported
    operation requested" on close.
  - 6.11: the link DMA ID is kept across xrun recovery.
  - 6.18: the reported delay accounts for the ChainDMA start-up buffer. Debian
    13's 6.12.111 kernel carries this fix.
- Debian 13 ships Linux 6.12; Ubuntu 24.04 ships 6.8 (general availability
  kernel) and 7.0 (hardware enablement kernel). A minimum of 6.12 is
  recommended; on older kernels the fixes above depend on distribution
  backports, which were not checked.
- The `tplg_filename` parameter moved from `snd_sof_pci` to `snd_sof` in Linux
  6.13. On 6.12 and older only `options snd_sof_pci tplg_filename=...` exists;
  `snd_sof` ignores the option with an "unknown parameter" warning. Linux 7.2
  still accepts the `snd_sof_pci` form as deprecated, but only the `snd_sof`
  form also turns off function topologies (only SoundWire machines use
  them). `modinfo -p snd_sof` shows which one the running kernel has.

## What an installer should check

1. `intel/sof-ipc4/mtl/sof-mtl.ri`, `.ri.zst` or `.ri.xz` exists in one of
   the directories the kernel searches: `/lib/firmware/updates/<kernel>`,
   `/lib/firmware/updates`, `/lib/firmware/<kernel>` and `/lib/firmware`.
   The kernel takes the first plain file it finds, then the first `.zst`,
   then the first `.xz`; the version check below has to read that file.
2. The firmware version is 2.14.x (tested) or 2.12, 2.13 or 2.15 (expected to
   work); warn on anything else.
3. The kernel is 6.12 or later.
4. The topology is selected for both modules, so that it works with every
   installed kernel:

   ```
   options snd_sof tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg
   options snd_sof_pci tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg
   ```

   Linux 6.13 and later apply the `snd_sof` value last. Linux 6.12 uses the
   `snd_sof_pci` value and logs that `snd_sof` ignores the unknown parameter.
   A tool that reads the running value checks
   `/sys/module/snd_sof/parameters/tplg_filename` first and
   `/sys/module/snd_sof_pci/parameters/tplg_filename` when the former is
   missing or reads `(null)`.

Removing the `tplg_filename` option and rebooting returns to the stock
topology, whatever the firmware version.

## Building

`build.sh` needs `alsatplg` with alsa-lib (libatopology) 1.2.14 or later.
1.2.14 (Debian 13) and 1.2.16 (Fedora 44, Arch Linux) produce byte-identical
output; 1.2.11 (Ubuntu 24.04) cannot pre-process the SOF v2.14.1 sources.
`check.sh` decodes with `alsatplg -d`, which needs libatopology 1.2.16: the
1.2.11 and 1.2.14 decoders abort on this topology, and 1.2.14 also on the
stock `sof-hda-generic-2ch.tplg`. The prebuilt topology makes both scripts
optional.
