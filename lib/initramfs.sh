# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# The initramfs keeps copies of /etc/modprobe.d, of /etc/modules-load.d and
# of modules it needs early. A stale copy can load an old amplifier driver
# before the root file system is mounted, so it is rebuilt when it holds
# anything this project replaced or configures.

initramfs_tool() {
	case $DISTRO_FAMILY in
	debian) have_cmd update-initramfs && { echo initramfs-tools; return; } ;;
	arch) have_cmd mkinitcpio && { echo mkinitcpio; return; } ;;
	esac
	if have_cmd dracut; then
		echo dracut
	elif have_cmd update-initramfs; then
		echo initramfs-tools
	elif have_cmd mkinitcpio; then
		echo mkinitcpio
	else
		echo none
	fi
}

# entry_tokens: the names systemd's kernel-install may use for the boot
# entry directory (the entry token, else the machine ID).
entry_tokens() {
	local f
	for f in /etc/kernel/entry-token /etc/machine-id; do
		[[ -r $(rp "$f") ]] && tr -d ' \n' <"$(rp "$f")" && echo
	done
	return 0
}

# initramfs_image TOOL: the image of the running kernel, if one of the
# usual places has it.
initramfs_image() {
	local f t d candidates=()
	case $1 in
	initramfs-tools) candidates+=("/boot/initrd.img-$KVER") ;;
	mkinitcpio) candidates+=("/boot/initramfs-$(arch_kernel_pkgbase).img") ;;
	*)
		candidates+=("/boot/initramfs-$KVER.img" "/boot/initrd-$KVER"
			"/boot/initrd.img-$KVER" "/boot/initramfs-$(arch_kernel_pkgbase).img")
		;;
	esac
	# The layout of systemd's kernel-install: <boot>/<token>/<kernel>/initrd.
	while IFS= read -r t; do
		[[ -n $t ]] || continue
		for d in /efi /boot /boot/efi; do
			candidates+=("$d/$t/$KVER/initrd")
		done
	done < <(entry_tokens)
	candidates+=("/usr/lib/modules/$KVER/initramfs.img")
	for f in "${candidates[@]}"; do
		if [[ -f $(rp "$f") ]]; then
			printf '%s' "$f"
			return 0
		fi
	done
	return 1
}

# initramfs_command TOOL: the command that rebuilds every image.
initramfs_command() {
	case $1 in
	dracut) echo "dracut --regenerate-all --force" ;;
	initramfs-tools) echo "update-initramfs -u -k all" ;;
	mkinitcpio) echo "mkinitcpio -P" ;;
	esac
}

# initramfs_listing TOOL IMAGE: the file names in the image.
initramfs_listing() {
	case $1 in
	dracut) have_cmd lsinitrd && sys lsinitrd "$(rp "$2")" 2>/dev/null ;;
	initramfs-tools) have_cmd lsinitramfs && sys lsinitramfs "$(rp "$2")" 2>/dev/null ;;
	mkinitcpio) have_cmd lsinitcpio && sys lsinitcpio "$(rp "$2")" 2>/dev/null ;;
	*) return 1 ;;
	esac
}

# initramfs_reason TOOL IMAGE: why IMAGE must be rebuilt; empty when it
# need not be.
initramfs_reason() {
	local tool=$1 image=$2 listing mtime
	listing=$(initramfs_listing "$tool" "$image") || { echo "cannot list $image"; return; }
	# Files of the earlier workaround; a snd-hda-scodec-max98390 module
	# below kernel/ is the kernel's own driver and does not count.
	if grep -Eq 'max98390-hda\.conf|(updates|extra)/[^[:space:]]*snd-hda-scodec-max98390|modprobe\.d/galaxybook-audio\.conf' <<<"$listing"; then
		echo "$image contains files of the earlier workaround"
		return
	fi
	if grep -Eq 'snd-sof|max98390-galaxybook|max98390_galaxybook|galaxybook4-audio\.conf' <<<"$listing"; then
		mtime=$(stat -c %Y "$(rp "$image")")
		if ((CHANGED && mtime < RUN_START)); then
			echo "$image contains audio drivers or settings changed by this run"
			return
		fi
	fi
}

initramfs_regenerate() {
	case $1 in
	dracut) run dracut --regenerate-all --force ;;
	initramfs-tools) run update-initramfs -u -k all ;;
	mkinitcpio) run mkinitcpio -P ;;
	esac
}

update_initramfs() {
	local tool reason image
	tool=$(initramfs_tool)
	if [[ $tool == none ]]; then
		info "No initramfs generator found; nothing to do."
		return 0
	fi
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] check whether the $tool initramfs needs a rebuild"
		return 0
	fi
	if ! image=$(initramfs_image "$tool"); then
		# A unified kernel image, or a layout this script does not know:
		# do not rebuild every image on a guess.
		warn "The initramfs of $KVER was not found, so it was not checked. If it"
		warn "holds audio drivers or /etc/modprobe.d, rebuild it with your"
		warn "distribution's tool, for example: sudo $(initramfs_command "$tool")"
		return 0
	fi
	reason=$(initramfs_reason "$tool" "$image")
	if [[ -z $reason ]]; then
		ok "The initramfs is up to date."
		return 0
	fi
	info "Rebuilding the initramfs ($tool): $reason"
	initramfs_regenerate "$tool" || {
		error "Rebuilding the initramfs failed."
		return 1
	}
}
