# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Run-time requirements of the hi-res SOF topology and of the session
# settings that go with it: the kernel version, the Meteor Lake SOF
# firmware release and the WirePlumber version. topology/COMPATIBILITY.md
# explains the limits.
#
# When a requirement is not met, the hi-res topology is not selected: the
# stock 48 kHz topology stays in use and only the amplifier driver is
# installed. "--hires on" selects it anyway; "--hires off" never does.

SOF_FW_DIR=intel/sof-ipc4/mtl
SOF_FW_NAME=sof-mtl.ri
SOF_KERNEL_MIN=6.12

# Results of check_sof_runtime and detect_session_manager.
HIRES=0
SOF_FW_FILE='' SOF_FW_VERSION=''
WP_SERIES=''

# version_lt A B: true when version A is lower than version B.
version_lt() {
	[[ $1 != "$2" && $(printf '%s\n' "$1" "$2" | sort -V | head -n1) == "$1" ]]
}

# sof_fw_file: print the firmware file the kernel loads, searching in the
# kernel's order: the plain file first, then .zst, then .xz, each in
# /lib/firmware/updates/<kernel>, /lib/firmware/updates,
# /lib/firmware/<kernel> and /lib/firmware.
sof_fw_file() {
	local ext d f
	for ext in "" .zst .xz; do
		for d in "/lib/firmware/updates/$KVER" /lib/firmware/updates \
			"/lib/firmware/$KVER" /lib/firmware /usr/lib/firmware; do
			f=$d/$SOF_FW_DIR/$SOF_FW_NAME$ext
			if [[ -f $(rp "$f") ]]; then
				printf '%s' "$f"
				return 0
			fi
		done
	done
	return 1
}

# sof_fw_version FILE: print the version of an SOF firmware image as
# MAJOR.MINOR.HOTFIX.BUILD. In the uncompressed image, four little-endian
# 16-bit words 28 bytes after the "$AM1" manifest marker hold it.
sof_fw_version() {
	local f tmp off v rc=1
	f=$(rp "$1")
	tmp=$(mktemp) || return 1
	case $f in
	*.zst) command -v zstd >/dev/null 2>&1 && zstd -qdc -- "$f" >"$tmp" 2>/dev/null ;;
	*.xz) command -v xz >/dev/null 2>&1 && xz -dc -- "$f" >"$tmp" 2>/dev/null ;;
	*) cat -- "$f" >"$tmp" ;;
	esac || {
		rm -f "$tmp"
		return 1
	}
	# shellcheck disable=SC2016 # a literal marker, not an expansion
	off=$(LC_ALL=C grep -obaF '$AM1' "$tmp" 2>/dev/null | head -n1 | cut -d: -f1)
	if [[ $off =~ ^[0-9]+$ ]]; then
		v=$(od -An -tu2 -j $((off + 28)) -N 8 "$tmp" | xargs)
		if [[ $v =~ ^([0-9]+)\ ([0-9]+)\ ([0-9]+)\ ([0-9]+)$ ]]; then
			printf '%s.%s.%s.%s' "${BASH_REMATCH[@]:1:4}"
			rc=0
		fi
	fi
	rm -f "$tmp"
	return "$rc"
}

sof_firmware_package() {
	case $DISTRO_FAMILY in
	fedora) echo alsa-sof-firmware ;;
	debian) echo firmware-sof-signed ;;
	arch | suse) echo sof-firmware ;;
	*) echo "the SOF firmware package" ;;
	esac
}

# check_sof_runtime MODE: decide whether the hi-res topology is selected.
# MODE is auto, on or off (--hires). Sets HIRES to 1 or 0.
check_sof_runtime() {
	local mode=$1 kv problems=() p

	[[ $KVER =~ ^([0-9]+\.[0-9]+) ]] && kv=${BASH_REMATCH[1]} || kv=0
	if version_lt "$kv" "$SOF_KERNEL_MIN"; then
		problems+=("kernel $KVER is older than $SOF_KERNEL_MIN; the analog pipeline of the topology needs fixes from $SOF_KERNEL_MIN")
	fi

	if ! SOF_FW_FILE=$(sof_fw_file); then
		SOF_FW_FILE=
		problems+=("the SOF firmware $SOF_FW_DIR/$SOF_FW_NAME is not installed (package: $(sof_firmware_package)); without it there is no sound card at all")
	elif ! SOF_FW_VERSION=$(sof_fw_version "$SOF_FW_FILE"); then
		SOF_FW_VERSION=
		problems+=("cannot read the version of $SOF_FW_FILE")
	else
		case $SOF_FW_VERSION in
		2.14.*) info "Firmware: $SOF_FW_FILE, version $SOF_FW_VERSION (tested)" ;;
		2.12.* | 2.13.* | 2.15.*)
			info "Firmware: $SOF_FW_FILE, version $SOF_FW_VERSION (expected to work; tested with 2.14)"
			;;
		*)
			problems+=("SOF firmware $SOF_FW_VERSION: the topology was tested with 2.14 and is expected to work with 2.12 to 2.15 only")
			;;
		esac
	fi

	case $mode in
	off)
		HIRES=0
		info "--hires off: the stock 48 kHz topology stays in use."
		return 0
		;;
	on)
		HIRES=1
		for p in "${problems[@]}"; do
			warn "$p"
		done
		((${#problems[@]})) && warn "--hires on: selecting the hi-res topology anyway."
		return 0
		;;
	esac
	if ((${#problems[@]} == 0)); then
		HIRES=1
		ok "The hi-res topology can be used."
		return 0
	fi
	HIRES=0
	for p in "${problems[@]}"; do
		warn "$p"
	done
	warn "The hi-res topology is not selected: the stock topology (48 kHz) stays"
	warn "in use. The speaker driver is installed as usual. After fixing the above,"
	warn "run install.sh again; \"--hires on\" selects the topology regardless."
}

# detect_session_manager: set WP_SERIES to 0.5 (SPA-JSON drop-ins, 0.5 and
# later), 0.4 (Lua configuration) or none.
detect_session_manager() {
	local out v
	WP_SERIES=none
	if have_cmd wireplumber && out=$(sys wireplumber --version 2>/dev/null); then
		v=$(sed -n 's/^Linked with libwireplumber \([0-9][0-9.]*\).*/\1/p' <<<"$out" | head -n1)
		if [[ -n $v ]]; then
			if version_lt "$v" 0.5; then WP_SERIES=0.4; else WP_SERIES=0.5; fi
			info "WirePlumber: $v"
			return 0
		fi
	fi
	# No usable "wireplumber --version": go by the shipped configuration.
	if [[ -d $(rp /usr/share/wireplumber/main.lua.d) ]]; then
		WP_SERIES=0.4
	elif [[ -d $(rp /usr/share/wireplumber/scripts) ]]; then
		WP_SERIES=0.5
	fi
	if [[ $WP_SERIES == none ]]; then
		info "WirePlumber: not found"
	else
		info "WirePlumber: $WP_SERIES (from its configuration files)"
	fi
}
