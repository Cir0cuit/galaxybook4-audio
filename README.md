# galaxybook4-audio

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.webp">
    <img src="docs/hero-light.webp" alt="galaxybook4-audio: all four speakers of the Galaxy Book4 Ultra on Linux, and headphones at the sample rate of the music" width="100%">
  </picture>
</p>

[![Samsung Galaxy Book4 Ultra, model 960XGL](https://img.shields.io/badge/Galaxy%20Book4%20Ultra-960XGL-1428a0?logo=samsung&logoColor=white)](#requirements)
[![Linux kernel 6.8 or later](https://img.shields.io/badge/Linux%20kernel-6.8%2B-f5a800?logo=linux&logoColor=white)](#requirements)
[![Fedora, Debian, Ubuntu, Arch and openSUSE](https://img.shields.io/badge/distributions-Fedora%20%7C%20Debian%20%7C%20Ubuntu%20%7C%20Arch%20%7C%20openSUSE-lightgrey)](#install)
[![License: GPL-2.0](https://img.shields.io/badge/license-GPL--2.0-blue)](LICENSE)

Sound support for the Samsung Galaxy Book4 Ultra on Linux: all four
speakers, and headphones at the sample rate of the music (44.1, 48, 96 or
192 kHz, bit-perfect). The built-in microphones and HDMI/DisplayPort audio
keep working as before.

It installs with one script and works on the distribution's own kernel and
firmware. Nothing in the kernel or the firmware packages is replaced.

Project page: https://cir0cuit.dev/galaxybook4-linux

## Requirements

- Samsung Galaxy Book4 Ultra (model 960XGL). The installer checks the model
  and stops on any other computer.
- PipeWire with WirePlumber (the default on current distributions).
- Kernel 6.8 or later for the speakers. Hi-res headphone playback needs kernel
  6.12 or later and SOF firmware 2.12 to 2.15. With older versions the
  installer sets up the speakers and keeps 48 kHz for the headphones.

## Install

Fedora:

```
sudo dnf install -y git && git clone https://github.com/Cir0cuit/galaxybook4-audio.git && cd galaxybook4-audio && sudo ./install.sh
```

Debian / Ubuntu:

```
sudo apt-get install -y git && git clone https://github.com/Cir0cuit/galaxybook4-audio.git && cd galaxybook4-audio && sudo ./install.sh
```

Arch Linux:

```
sudo pacman -S --needed git && git clone https://github.com/Cir0cuit/galaxybook4-audio.git && cd galaxybook4-audio && sudo ./install.sh
```

openSUSE:

```
sudo zypper install -y git && git clone https://github.com/Cir0cuit/galaxybook4-audio.git && cd galaxybook4-audio && sudo ./install.sh
```

The installer installs DKMS and the kernel headers if they are missing, and
shows what it installs before it does. Reboot when it finishes, or run it
with `--reload` to switch to the new drivers straight away.

With Secure Boot enabled, DKMS signs the driver with its own key. If that key
is not enrolled yet, the installer starts the enrollment: choose a one-time
password, reboot, and confirm the key in the blue MOK Manager screen with the
same password.

To update, run `git pull` in the same directory and run `sudo ./install.sh`
again.

## What it does

- **Speakers.** The Galaxy Book4 Ultra drives its two woofers and two
  tweeters with four Maxim MAX98390 amplifiers. Current kernels have no driver
  for them on this model, so the speakers are silent. This project adds one,
  built for your kernel with DKMS. It programs the amplifiers with the
  filter, level and coil temperature protection settings of Samsung's Windows
  driver for this model and reads them back. The speakers switch on only while
  sound plays, and only if all four amplifiers passed this check.
- **Headphones in hi-res.** The audio DSP of this laptop normally converts
  everything to 48 kHz. This project installs a DSP configuration (an SOF
  topology) that sends the headphone output to the codec unchanged, so a
  96 kHz/24-bit track plays as 96 kHz/24-bit. The built-in microphones and
  HDMI/DisplayPort keep the standard configuration.
- **Speakers stay at 48 kHz.** The speaker amplifiers support at most 48 kHz.
  PipeWire is set up so that the headphone output follows the music and the
  speaker output stays at 48 kHz.
- **Volume without touching the samples.** The volume slider sets only the
  codec's output amplifier. The system does not recalculate the samples to
  change the volume, so no quality is lost at low volume and headphone
  playback stays bit-perfect at any setting. The amplifier moves in even
  0.5 dB steps, and the slider follows it in a straight line, without a volume
  curve: 100% is 0 dB, 70% is -19 dB and 50% is about -32 dB. This feels
  different from Windows: the lower half of the slider is quiet, and normal
  listening levels are in the upper half. It takes some getting used to, but
  the full volume range is there.

To keep playback bit-perfect, play through PipeWire. Players that offer an
"exclusive" or "bit-perfect" mode that opens the sound card directly bypass
these settings: other applications lose sound while they play, and the
speakers are no longer held at 48 kHz.

## Check

```
sudo /usr/local/sbin/galaxybook4-audio-check
```

It reports whether the amplifier driver is loaded and bound to all four
amplifiers, which topology and firmware the sound card uses, the sample rates
PipeWire allows, and any leftovers of earlier workarounds.

## Earlier workarounds

Several guides for this laptop install an amplifier module called
`max98390-hda` and scripts that send codec commands at startup. The installer
detects these, saves them under `/var/lib/galaxybook4-audio/backup/` and
removes them, because they drive the same amplifiers.

PipeWire or WirePlumber files in your home directory that fix the sample rate
take priority over the system-wide settings. The installer lists them; with
`--move-user-overrides` it moves them into the same backup.

## Uninstall

```
sudo ./uninstall.sh
```

`--restore-previous` puts back the earlier workarounds the installer removed.

## How it works

- `kernel/` is the amplifier driver. It binds the `MAX98390` ACPI device,
  creates the I2C devices for all four amplifiers, and links each amplifier
  to the Realtek ALC298 codec so that the amplifiers follow the codec's power
  state.
- `topology/` builds the SOF topology from the SOF v2.14.1 sources. The
  analog output uses ChainDMA, which copies samples from memory to the codec
  without processing, and accepts 44.1, 48, 96 and 192 kHz in 16 or 32-bit
  containers. The codec converts up to 24 bits.
- `config/` holds the PipeWire and WirePlumber settings and the module
  option that selects the topology.

## License

The amplifier driver and the scripts are licensed under the GNU General
Public License version 2 (`LICENSE`). The topology is built from SOF sources
under the BSD 3-clause license (`topology/LICENSE-SOF`). Credits and data
sources are listed in `NOTICE`.
