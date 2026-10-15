#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Build the SOF IPC4 topology for the Samsung Galaxy Book4 Ultra:
#
#   sof-hda-generic-2ch-galaxybook4.tplg
#
# What the topology is
# --------------------
# A topology tells the kernel's SOF driver which PCM devices exist and which
# DSP pipelines sit behind them. Distributions ship sof-hda-generic-2ch.tplg
# for Meteor Lake laptops with an HDA codec and two digital microphones. It is
# built from SOF tools/topology/topology2 with HDA_CONFIG=mix: playback goes
# host DMA -> gain -> mixin/mixout -> gain/EQ/DRC -> HDA link, and every one of
# those widgets, as well as the PCM capabilities, is fixed at 48 kHz. There is
# no sample rate converter in that path, so the PCM accepts 48 kHz only.
#
# This topology is the same SOF v2.14.1 source with HDA_CONFIG=passthrough and
# CODEC_HDA_CHAIN_DMA=true for the analog codec link. The analog PCM becomes a
# ChainDMA pipeline: the DSP copies bytes from the host DMA buffer to the HDA
# link DMA without processing them, so the codec runs at the rate and sample
# format the application opened (bit-exact; S32_LE carries 24 valid bits to the
# DAC). This is the mechanism the stock topology already uses for HDMI.
# patches/0001-*.patch adds the PCM rates and one missing class include; see
# its description.
#
# Resulting PCM devices (ALSA card "sof-hda-dsp"):
#   0  HDA Analog  playback 44100/48000/96000/192000 Hz, S16_LE/S32_LE, 2ch
#                  capture  44100/48000 Hz, S16_LE/S32_LE, 2ch (headset mic)
#   3  HDMI1, 4 HDMI2, 5 HDMI3   unchanged from the stock topology
#   6  DMIC Raw    unchanged from the stock topology (2 DMICs, TDFB beamformer
#                  line2_generic_pm10deg + DRC dmic_default, 48 kHz)
# Compared with the stock topology the analog path loses the DSP controls
# "Pre/Post Mixer Analog Playback Volume", the post-mixer EQ/DRC (configured as
# pass-through in the stock file), the analog capture high-pass filter, and the
# "Deepbuffer HDA Analog" PCM 31. Volume stays on the codec mixer controls
# (Master, Headphone, Speaker), which is what UCM uses. check.sh verifies all of
# the above on a built file.
#
# Effects on the alsa-ucm-conf sof-hda-dsp profile: with the stock topology,
# enabling the Speaker device loads a 100 Hz high-pass EQ and the
# speaker_default DRC into the post-mixer DSP stages. Those stages do not exist
# here, so UCM skips both (every such write is guarded by ControlExists). UCM
# also detects the IPC version by looking for "Post Mixer Analog Playback IIR Eq
# bytes"; without it UCM sets SOFIPCVer to "ipc3" and BlobPath to
# blobs/sof/ipc3, although the firmware runs IPC4. On this laptop that is
# harmless: the only other use of SOFIPCVer is for machines with one DMIC.
#
# Firmware and kernel
# -------------------
# Tested with the Intel-signed SOF IPC4 Meteor Lake firmware 2.14.1.1 (from
# sof-bin v2025.12.2, packaged as alsa-sof-firmware / sof-firmware /
# firmware-sof-signed) and topology ABI 3:29:1. COMPATIBILITY.md lists which
# other firmware releases and kernels are expected to work. An installer must
# check that
#   intel/sof-ipc4/mtl/sof-mtl.ri, sof-mtl.ri.xz or sof-mtl.ri.zst
# exists under /lib/firmware (or /usr/lib/firmware). The topology is loaded
# from /lib/firmware/updates/intel/sof-ipc4-tplg/ through
#   options snd_sof tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg
#   options snd_sof_pci tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg
# (kernels older than 6.13 read only the snd_sof_pci one).
#
# Licensing
# ---------
# This script and check.sh are GPL-2.0. The topology is generated from SOF
# sources and patches/ modifies them; those are BSD-3-Clause, see LICENSE-SOF.
#
# How the build works
# -------------------
# 1. Fetch the SOF v2.14.1 source archive (commit
#    06e0752c5820f2527123c57874bf9887fda9fac5) and verify its sha256. If GitHub
#    ever serves a differently compressed archive, the extracted inputs are
#    verified against a pinned sha256 manifest instead. Only
#    tools/topology/topology2 and src/include/kernel/abi.h are extracted, and
#    nothing from the archive is executed.
# 2. Apply patches/*.patch (skipped with --verify-stock).
# 3. Generate abi.conf the way SOF's tools/topology/topology2/get_abi.sh does
#    for IPC4 (ABI major, minor and patch as 16-bit little-endian values).
# 4. Run "alsatplg -p" exactly as SOF's add_alsatplg2_command CMake macro does:
#    cat abi.conf sof-hda-generic.conf > <name>.conf, then
#    ALSA_CONFIG_DIR=<topology2> alsatplg -I <topology2>/ -D <defines> -p \
#        -c <name>.conf -o <name>.tplg
#
# The output is byte-for-byte reproducible. With --verify-stock the same steps,
# without the patch and with the upstream defines for sof-hda-generic-2ch,
# reproduce the distribution's sof-hda-generic-2ch.tplg from sof-bin
# v2025.12.2. Both results were obtained with alsa-lib (libatopology) 1.2.16
# and 1.2.14; alsa-lib 1.2.11 cannot pre-process the SOF v2.14.1 sources
# (nested $[...] expressions). Other alsa-lib releases may encode the same
# topology differently. The prebuilt file in this directory makes building
# optional, and a build replaces it only when the result is identical to the
# reference checksum in SHA256SUMS; a build that differs is kept in the work
# directory (or written to --output) and the script exits with status 1.
#
# Usage: build.sh [--verify-stock] [--update-sums] [--source PATH]
#                 [--output FILE] [--keep-workdir]
#   --verify-stock  build the unmodified upstream sof-hda-generic-2ch target
#                   and compare it with its known sha256 (and with the
#                   installed distribution file, if present); writes it only
#                   when --output is given (a reference for check.sh --stock)
#   --update-sums   replace the prebuilt topology and SHA256SUMS with the
#                   new build, whatever its checksum (after changing a patch)
#   --source PATH   use a local sof-2.14.1.tar.gz or an extracted SOF v2.14.1
#                   source tree instead of downloading
#   --output FILE   write the topology here instead of next to this script,
#                   also when it differs from SHA256SUMS
#   --keep-workdir  keep the temporary build directory and print its path
# Environment: ALSATPLG (alsatplg binary, default: alsatplg from PATH).
# Requires: bash, tar, gzip, sha256sum, awk, curl or wget, patch or git,
# alsatplg (alsa-topology-utils on Fedora, alsa-utils on Debian / Ubuntu and
# Arch Linux), xz or zstd to compare with a compressed distribution file.

set -euo pipefail
export LC_ALL=C

readonly SOF_VERSION=2.14.1
readonly SOF_COMMIT=06e0752c5820f2527123c57874bf9887fda9fac5
readonly SOF_URL="https://github.com/thesofproject/sof/archive/refs/tags/v${SOF_VERSION}.tar.gz"
readonly SOF_ARCHIVE_SHA256=97a809aa3869fe7d3ca0f529dd9c8362ebf0857fd19f81af354d4f7aae4e83d7
# sha256 of "sha256sum" output for every file below SOF_PATHS, sorted by path
readonly SOF_INPUTS_SHA256=1cea9601bb6a1c11013c1c493db20a91a9394d589f950639d0ccf8bc7c07f36f
readonly SOF_PATHS=(tools/topology/topology2 src/include/kernel/abi.h)
readonly SOF_ABI=3.29.1

readonly TPLG_NAME=sof-hda-generic-2ch-galaxybook4
readonly DMIC_DEFINES='NUM_DMICS=2,DMIC0_ENHANCED_CAPTURE=true,EFX_DMIC0_TDFB_PARAMS=line2_generic_pm10deg,EFX_DMIC0_DRC_PARAMS=dmic_default'
readonly TPLG_DEFINES="HDA_CONFIG=passthrough,CODEC_HDA_CHAIN_DMA=true,${DMIC_DEFINES}"

# Upstream production target, tools/topology/topology2/production/
# tplg-targets-hda-generic.cmake: "sof-hda-generic;sof-hda-generic-2ch;..."
readonly STOCK_NAME=sof-hda-generic-2ch
readonly STOCK_DEFINES="HDA_CONFIG=mix,${DMIC_DEFINES}"
# sha256 of the uncompressed sof-hda-generic-2ch.tplg in sof-bin v2025.12.2
readonly STOCK_SHA256=0d0dbc484d788adfbe383edef946bdcabfadb7dbdcd7a86914b73c87dfb0d10d

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
ALSATPLG=${ALSATPLG:-alsatplg}

die() {
	printf 'build.sh: error: %s\n' "$*" >&2
	exit 1
}

note() {
	printf 'build.sh: %s\n' "$*" >&2
}

usage() {
	sed -n '/^# Usage:/,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"
}

sha256_of() {
	sha256sum "$1" | awk '{ print $1 }'
}

# Prints the sha256 of the input manifest of an extracted SOF tree.
inputs_sha256() {
	(cd "$1" && find "${SOF_PATHS[@]}" -type f -print0 | sort -z |
		xargs -0 sha256sum | sha256sum | awk '{ print $1 }')
}

fetch() {
	local url=$1 out=$2

	if command -v curl >/dev/null 2>&1; then
		curl --proto '=https' --tlsv1.2 -fsSL --retry 3 -o "$out" "$url"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O "$out" "$url"
	else
		die "neither curl nor wget is installed"
	fi
}

# Extracts the needed SOF paths into directory $2 from archive $1.
extract() {
	local members=() p

	for p in "${SOF_PATHS[@]}"; do
		members+=("sof-${SOF_VERSION}/$p")
	done
	tar -xzf "$1" -C "$2" --no-same-owner --no-same-permissions \
		"${members[@]}" || die "cannot extract $1"
}

# Prepares a verified, pristine copy of the SOF inputs in directory $1.
prepare_sources() {
	local dest=$1 archive dl p

	mkdir -p "$dest"
	if [[ -n $SOURCE && -d $SOURCE ]]; then
		note "using SOF source tree $SOURCE"
		for p in "${SOF_PATHS[@]}"; do
			[[ -e $SOURCE/$p ]] || die "$SOURCE/$p not found"
			mkdir -p "$dest/sof-${SOF_VERSION}/$(dirname "$p")"
			cp -R "$SOURCE/$p" "$dest/sof-${SOF_VERSION}/$p"
		done
	else
		if [[ -n $SOURCE ]]; then
			[[ -f $SOURCE ]] || die "$SOURCE not found"
			archive=$SOURCE
		else
			dl=$WORKDIR/download
			mkdir -p "$dl"
			archive=$dl/sof-${SOF_VERSION}.tar.gz
			note "downloading $SOF_URL"
			fetch "$SOF_URL" "$archive"
		fi
		if [[ $(sha256_of "$archive") == "$SOF_ARCHIVE_SHA256" ]]; then
			note "archive sha256 verified"
		else
			note "archive sha256 differs from the pinned value; verifying the extracted files instead"
		fi
		extract "$archive" "$dest"
	fi

	if [[ $(inputs_sha256 "$dest/sof-${SOF_VERSION}") != "$SOF_INPUTS_SHA256" ]]; then
		die "SOF sources do not match v${SOF_VERSION} (commit $SOF_COMMIT)"
	fi
	note "SOF v${SOF_VERSION} topology sources verified"
}

apply_patches() {
	local root=$1 p found=0

	for p in "$SCRIPT_DIR"/patches/*.patch; do
		[[ -e $p ]] || continue
		found=1
		note "applying $(basename "$p")"
		if command -v patch >/dev/null 2>&1; then
			patch -s -p1 -d "$root" --no-backup-if-mismatch -i "$p" ||
				die "patch $p does not apply"
		elif command -v git >/dev/null 2>&1; then
			# Keep git from treating an enclosing repository as
			# the patch root, which would skip every path.
			(cd "$root" && GIT_CEILING_DIRECTORIES=$(dirname "$PWD") \
				git apply -p1 "$p") ||
				die "patch $p does not apply"
		else
			die "neither patch nor git is installed"
		fi
	done
	((found)) || die "no patches found in $SCRIPT_DIR/patches"
}

# Writes abi.conf for IPC4 to $2 from SOF's abi.h ($1), as get_abi.sh does.
gen_abi_conf() {
	local abi_h=$1 out=$2 major minor patch

	major=$(awk '/^ *# *define *SOF_ABI_MAJOR / { print $3 }' "$abi_h")
	minor=$(awk '/^ *# *define *SOF_ABI_MINOR / { print $3 }' "$abi_h")
	patch=$(awk '/^ *# *define *SOF_ABI_PATCH / { print $3 }' "$abi_h")
	[[ $major =~ ^[0-9]+$ && $minor =~ ^[0-9]+$ && $patch =~ ^[0-9]+$ ]] ||
		die "cannot read the ABI version from $abi_h"
	[[ "$major.$minor.$patch" == "$SOF_ABI" ]] ||
		die "unexpected SOF ABI $major.$minor.$patch (expected $SOF_ABI)"

	{
		printf 'Object.Base.manifest.1 {\n'
		printf '\tname "sof_manifest"\n'
		printf '\tObject.Base.data.1 {\n'
		printf '\t\tname "SOF ABI"\n'
		printf '\t\tbytes\t"0x%02x,0x%02x,0x%02x,0x%02x,0x%02x,0x%02x"\n' \
			$((major & 0xff)) $(((major >> 8) & 0xff)) \
			$((minor & 0xff)) $(((minor >> 8) & 0xff)) \
			$((patch & 0xff)) $(((patch >> 8) & 0xff))
		printf '\t}\n'
		printf '}\n'
	} >"$out"
}

# The upstream defines must still be what this script assumes.
check_stock_defines() {
	local cmake=$1 joined

	joined=$(awk '{ if (sub(/\\$/, "")) printf "%s", $0; else print }' "$cmake")
	grep -qxF "\"sof-hda-generic\\;${STOCK_NAME}\\;${STOCK_DEFINES}\"" <<<"$joined" ||
		die "upstream defines for $STOCK_NAME differ from the ones in this script"
}

# alsatplg_build <topology2 dir> <output name> <defines> <output file>
alsatplg_build() {
	local tp=$1 name=$2 defines=$3 out=$4 bdir

	bdir=$WORKDIR/build-$name
	mkdir -p "$bdir"
	gen_abi_conf "$tp/../../../src/include/kernel/abi.h" "$bdir/abi.conf"
	cat "$bdir/abi.conf" "$tp/sof-hda-generic.conf" >"$bdir/$name.conf"
	note "alsatplg -D '$defines'"
	(cd "$bdir" && ALSA_CONFIG_DIR=$tp "$ALSATPLG" -I "$tp/" -D "$defines" \
		-p -c "$name.conf" -o "$name.tplg") >"$bdir/alsatplg.log" 2>&1 || {
		cat "$bdir/alsatplg.log" >&2
		die "alsatplg failed for $name"
	}
	[[ -s $bdir/$name.tplg ]] || die "alsatplg produced no output for $name"
	cp "$bdir/$name.tplg" "$out"
}

# Succeeds if version $1 is lower than version $2.
version_lt() {
	[[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | sed -n 1p) == "$1" ]]
}

# The topology2 pre-processor is part of alsa-lib (libatopology); alsatplg
# is only the front end.
check_alsatplg() {
	local lib

	command -v "$ALSATPLG" >/dev/null 2>&1 ||
		die "alsatplg not found (package alsa-topology-utils on Fedora, alsa-utils on Debian / Ubuntu and Arch Linux)"
	lib=$("$ALSATPLG" --version 2>/dev/null | awk '/^libatopology version/ { v = $3 } END { print v }')
	[[ -n $lib ]] || die "cannot determine the libatopology version"
	if version_lt "$lib" 1.2.14; then
		note "libatopology $lib: versions before 1.2.14 may fail to pre-process these sources (1.2.11 does)"
	elif [[ ! $lib =~ ^1\.2\.(14|16)(\.[0-9]+)?$ ]]; then
		note "libatopology $lib: the reference output was checked with 1.2.14 and 1.2.16 only"
	fi
}

# Prints the installed distribution copy of the stock topology, uncompressed,
# to stdout. Returns 1 if there is none.
installed_stock() {
	local d f

	for d in /lib/firmware /usr/lib/firmware; do
		f=$d/intel/sof-ipc4-tplg/$STOCK_NAME.tplg
		if [[ -f $f ]]; then
			cat "$f"
			return 0
		elif [[ -f $f.xz ]] && command -v xz >/dev/null 2>&1; then
			xz -dc "$f.xz"
			return 0
		elif [[ -f $f.zst ]] && command -v zstd >/dev/null 2>&1; then
			zstd -qdc "$f.zst"
			return 0
		fi
	done
	return 1
}

verify_stock() {
	local tp=$1 out=$WORKDIR/$STOCK_NAME.tplg sum dsum

	check_stock_defines "$tp/production/tplg-targets-hda-generic.cmake"
	alsatplg_build "$tp" "$STOCK_NAME" "$STOCK_DEFINES" "$out"
	sum=$(sha256_of "$out")
	printf '%s  %s (rebuilt)\n' "$sum" "$STOCK_NAME.tplg"
	if ((OUTPUT_SET)); then
		install -m 0644 "$out" "$OUTPUT"
		note "wrote $OUTPUT"
	fi

	if dsum=$(installed_stock | sha256sum | awk '{ print $1 }'); then
		printf '%s  %s (installed)\n' "$dsum" "$STOCK_NAME.tplg"
		if [[ $dsum == "$sum" ]]; then
			note "the rebuild is identical to the installed distribution file"
		else
			note "the installed distribution file differs (it is not from sof-bin v2025.12.2)"
		fi
	fi

	if [[ $sum != "$STOCK_SHA256" ]]; then
		die "rebuilt $STOCK_NAME.tplg does not match sof-bin v2025.12.2 ($STOCK_SHA256)"
	fi
	note "OK: rebuilt $STOCK_NAME.tplg is identical to sof-bin v2025.12.2"
}

# Builds the topology and compares it with the reference checksum in
# SHA256SUMS before anything is written. The file next to this script is the
# tested build, so it is replaced only by an identical build or with
# --update-sums. A build that differs stays in the kept work directory, or is
# written to --output, so that it can be inspected.
build_galaxybook4() {
	local tp=$1 tmp sum expected sums=$SCRIPT_DIR/SHA256SUMS

	apply_patches "$tp/../../.."
	tmp=$WORKDIR/$TPLG_NAME.tplg
	alsatplg_build "$tp" "$TPLG_NAME" "$TPLG_DEFINES" "$tmp"
	sum=$(sha256_of "$tmp")
	printf '%s  %s (built)\n' "$sum" "$TPLG_NAME.tplg"

	if ((UPDATE_SUMS)); then
		install -m 0644 "$tmp" "$OUTPUT"
		printf '%s  %s\n' "$sum" "$TPLG_NAME.tplg" >"$sums"
		note "wrote $OUTPUT and updated $sums"
		return 0
	fi

	expected=$(awk -v f="$TPLG_NAME.tplg" '$2 == f { print $1 }' "$sums" 2>/dev/null || true)
	if ((OUTPUT_SET)); then
		install -m 0644 "$tmp" "$OUTPUT"
		note "wrote $OUTPUT"
	fi
	if [[ $expected == "$sum" ]]; then
		if ((!OUTPUT_SET)); then
			install -m 0644 "$tmp" "$OUTPUT"
			note "wrote $OUTPUT"
		fi
		note "OK: identical to the reference build in SHA256SUMS"
		return 0
	fi

	((OUTPUT_SET)) || KEEP=1
	if [[ -z $expected ]]; then
		note "no reference checksum for $TPLG_NAME.tplg in $sums"
	else
		note "the reference build in SHA256SUMS is $expected"
	fi
	if ((OUTPUT_SET)); then
		note "the build is in $OUTPUT"
	else
		note "$OUTPUT was left unchanged; the build is in $tmp"
	fi
	die "output differs from the reference build in SHA256SUMS"
}

VERIFY_STOCK=0
UPDATE_SUMS=0
KEEP=0
SOURCE=
OUTPUT=$SCRIPT_DIR/$TPLG_NAME.tplg
OUTPUT_SET=0

while (($#)); do
	case $1 in
	--verify-stock) VERIFY_STOCK=1 ;;
	--update-sums) UPDATE_SUMS=1 ;;
	--keep-workdir) KEEP=1 ;;
	--source)
		(($# >= 2)) || die "--source needs a path"
		SOURCE=$2
		shift
		;;
	--output)
		(($# >= 2)) || die "--output needs a file name"
		OUTPUT=$2
		OUTPUT_SET=1
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	*) die "unknown argument: $1 (see --help)" ;;
	esac
	shift
done

((VERIFY_STOCK && UPDATE_SUMS)) && die "--verify-stock and --update-sums exclude each other"
((UPDATE_SUMS && OUTPUT_SET)) && die "--update-sums applies to the default output only"
for tool in tar gzip sha256sum awk find sort xargs; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
done
check_alsatplg

WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/galaxybook4-tplg.XXXXXXXX")
WORKDIR=$(cd "$WORKDIR" && pwd)
cleanup() {
	if ((KEEP)); then
		note "work directory kept: $WORKDIR"
	else
		rm -rf "$WORKDIR"
	fi
}
trap cleanup EXIT

prepare_sources "$WORKDIR/src"
TP=$WORKDIR/src/sof-${SOF_VERSION}/tools/topology/topology2

if ((VERIFY_STOCK)); then
	verify_stock "$TP"
else
	build_galaxybook4 "$TP"
fi
