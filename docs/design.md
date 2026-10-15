# Design

Target: Samsung Galaxy Book4 Ultra (DMI product `960XGL`, board `NP960XGL-*`,
Intel Meteor Lake audio `8086:7e28`, Realtek ALC298 codec with subsystem ID
`0x144dc1d8`, four Maxim MAX98390 speaker amplifiers).

Goal: every audio function works natively on the stock distribution kernel and
SOF firmware, and headphone playback runs at the source sample rate.

## Hardware facts this design rests on

- The SOF audio DSP is required: the two built-in microphones are digital
  microphones (DMIC) wired to the DSP. The legacy `snd_hda_intel` driver cannot
  capture from them on Meteor Lake.
- The stock SOF topology `sof-hda-generic-2ch.tplg` pins every analog PCM to
  48 kHz. The firmware and the kernel do not: an HDA link pipeline that uses
  ChainDMA (a byte copy from host DMA to link DMA) runs at the front-end rate,
  as the stock HDMI pipelines already do.
- The ALC298 DACs support 44.1, 48, 96 and 192 kHz at 16, 20 and 24 bits. They
  do not support 88.2 or 176.4 kHz. The ADCs support 44.1 and 48 kHz.
- The ALC298 headphone DAC (node 0x02) and speaker DAC (node 0x03) are fed by
  the same HDA stream.
- The MAX98390 amplifiers accept at most 48 kHz. They sit on the CPU I2C bus
  (`\_SB.PC00.I2C2.MX98`, HID `MAX98390`, four I2cSerialBus resources: 0x38,
  0x39, 0x3c, 0x3d). The ALC298 vendor I2C bridge used by the in-kernel
  `alc298-samsung-amp-v2-*` fixups does not reach them on this model.
- The ALC298 codec device (`ehdaudio0D0`) is runtime-suspended when idle and
  runtime-resumed while a stream is open.

## Components

1. **Topology** (`topology/`). A rebuilt SOF IPC4 topology from SOF v2.14.1
   sources: `HDA_CONFIG=passthrough` with `CODEC_HDA_CHAIN_DMA=true`, playback
   rates 44100/48000/96000/192000, capture rates 44100/48000, and the stock DMIC
   and HDMI definitions unchanged. Selected with
   `tplg_filename` on `snd_sof` (Linux 6.13 and later) and on `snd_sof_pci`
   (earlier kernels); installed under `/lib/firmware/updates` so distribution
   firmware updates never overwrite it. The installer selects it only when the
   kernel is 6.12 or later and the SOF firmware is 2.12 to 2.15 (see
   `topology/COMPATIBILITY.md`); otherwise the stock 48 kHz topology stays.
2. **Amplifier driver** (`kernel/`). An I2C driver for the MAX98390 amplifiers,
   built with DKMS:
   - binds the ACPI device and instantiates the remaining amplifiers from the
     same ACPI node (no userspace I2C setup);
   - programs each amplifier from a per-model table, checking every bus
     transfer;
   - keeps amplifiers off unless the ALC298 codec is active, by linking each
     amplifier as a runtime-PM supplier of the codec device;
   - programs the amplifiers again on resume from system sleep, and switches them
     off at shutdown.
3. **Session policy** (`config/`). PipeWire and WirePlumber drop-ins: the
   headphone sink accepts 44.1/48/96/192 kHz so the graph follows the stream
   rate; the speaker sink stays at 48 kHz.
4. **Installer** (`install.sh`, `uninstall.sh`). Detects the hardware, installs
   dependencies per distribution, builds and installs the module through DKMS,
   installs the topology and configuration, removes known conflicting earlier
   workarounds with a backup, and regenerates the initramfs where needed.
