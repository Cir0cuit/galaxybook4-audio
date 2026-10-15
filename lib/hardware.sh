# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Hardware identification. The installer only runs on the models listed
# here unless --force is given.

HW_SYS_VENDOR="SAMSUNG ELECTRONICS CO., LTD."
HW_PRODUCT_NAMES=("960XGL")
HW_BOARD_PREFIX="NP960XGL"
HW_FAMILY="Galaxy Book4 Ultra"
HW_PCI_VENDOR=0x8086
HW_PCI_DEVICE=0x7e28
HW_CODEC_VENDOR=0x10ec0298
HW_CODEC_SUBSYS=0x144dc1d8
HW_ACPI_AMP=MAX98390:00

dmi_field() {
	local f
	f=$(rp "/sys/class/dmi/id/$1")
	[[ -r $f ]] && tr -d '\n' <"$f"
	return 0
}

# hda_pci_device: print the sysfs name of the Meteor Lake audio controller.
hda_pci_device() {
	local d
	for d in "$(rp /sys/bus/pci/devices)"/*; do
		[[ -r $d/vendor && -r $d/device ]] || continue
		if [[ $(<"$d/vendor") == "$HW_PCI_VENDOR" && $(<"$d/device") == "$HW_PCI_DEVICE" ]]; then
			printf '%s' "${d##*/}"
			return 0
		fi
	done
	return 1
}

# card_of_controller N PCI: true when sound card N belongs to the PCI
# device PCI, or when sysfs does not tell (no card device link).
card_of_controller() {
	local link
	link=$(rp "/sys/class/sound/card$1/device")
	[[ -e $link ]] || return 0
	[[ $(readlink -f "$link") == */"$2"/* || $(readlink -f "$link") == */"$2" ]]
}

# codec_state PCI: "match", "mismatch" or "absent" for the ALC298 codec as
# listed in /proc/asound. Only the cards of the audio controller PCI count:
# an HDMI audio function of another GPU has codecs of its own.
codec_state() {
	local pci=$1 f found=0 vendor subsys n
	for f in "$(rp /proc/asound)"/card*/codec#*; do
		[[ -r $f ]] || continue
		n=${f%/codec#*}
		n=${n##*/card}
		[[ -z $pci ]] || card_of_controller "$n" "$pci" || continue
		found=1
		vendor=$(sed -n 's/^Vendor Id: *//p' "$f" | head -n1)
		subsys=$(sed -n 's/^Subsystem Id: *//p' "$f" | head -n1)
		if [[ ${vendor,,} == "$HW_CODEC_VENDOR" && ${subsys,,} == "$HW_CODEC_SUBSYS" ]]; then
			echo match
			return 0
		fi
	done
	if ((found)); then echo mismatch; else echo absent; fi
}

# check_hardware FORCE: verify that this is a supported machine.
check_hardware() {
	local force=$1 vendor product board family problems=() p pci='' sub codec
	vendor=$(dmi_field sys_vendor)
	product=$(dmi_field product_name)
	board=$(dmi_field board_name)
	family=$(dmi_field product_family)

	info "System:  $vendor / $product / $board / $family"

	[[ $vendor == "$HW_SYS_VENDOR" ]] ||
		problems+=("system vendor is '$vendor', expected '$HW_SYS_VENDOR'")
	local known=0
	for p in "${HW_PRODUCT_NAMES[@]}"; do
		[[ $product == "$p" ]] && known=1
	done
	((known)) || problems+=("product name is '$product', expected one of: ${HW_PRODUCT_NAMES[*]}")
	[[ $board == "$HW_BOARD_PREFIX"* ]] ||
		problems+=("board name is '$board', expected '$HW_BOARD_PREFIX-...'")
	[[ $family == "$HW_FAMILY" ]] ||
		problems+=("product family is '$family', expected '$HW_FAMILY'")

	sub=unknown
	if pci=$(hda_pci_device); then
		local pdir
		pdir=$(rp "/sys/bus/pci/devices/$pci")
		if [[ -r $pdir/subsystem_vendor && -r $pdir/subsystem_device ]]; then
			sub="$(<"$pdir/subsystem_vendor"):$(<"$pdir/subsystem_device")"
		fi
		info "Audio:   PCI $pci ($HW_PCI_VENDOR:$HW_PCI_DEVICE, subsystem $sub)"
	else
		problems+=("no Intel Meteor Lake audio controller (PCI $HW_PCI_VENDOR:$HW_PCI_DEVICE)")
	fi

	codec=$(codec_state "${pci:-}")
	case $codec in
	match) info "Codec:   Realtek ALC298, subsystem $HW_CODEC_SUBSYS" ;;
	mismatch) problems+=("no Realtek ALC298 codec with subsystem $HW_CODEC_SUBSYS in /proc/asound") ;;
	absent)
		info "Codec:   no sound card is active, checking the PCI subsystem instead"
		[[ $sub == "0x144d:0xc1d8" ]] ||
			problems+=("PCI subsystem is $sub, expected 0x144d:0xc1d8")
		;;
	esac

	if [[ -e $(rp "/sys/bus/acpi/devices/$HW_ACPI_AMP") ]]; then
		info "Amps:    ACPI device $HW_ACPI_AMP present"
	else
		problems+=("no ACPI device $HW_ACPI_AMP (speaker amplifiers)")
	fi

	if ((${#problems[@]} == 0)); then
		ok "Supported hardware: Samsung Galaxy Book4 Ultra."
		return 0
	fi

	for p in "${problems[@]}"; do
		error "$p"
	done
	if [[ $force == 1 ]]; then
		warn "--force given: installing on hardware this project does not support."
		warn "The amplifier settings are made for the Galaxy Book4 Ultra speakers."
		return 0
	fi
	die "$EXIT_HARDWARE" "This is not a Samsung Galaxy Book4 Ultra; nothing was changed."
}
