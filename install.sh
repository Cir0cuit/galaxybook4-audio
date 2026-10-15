#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Install galaxybook4-audio: speaker amplifier driver (DKMS), SOF topology
# with native 44.1/48/96/192 kHz headphone playback, and the matching
# PipeWire/WirePlumber settings for the Samsung Galaxy Book4 Ultra.
#
# Running it again upgrades or repairs an existing installation.

set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# shellcheck source=lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=lib/hardware.sh
. "$REPO/lib/hardware.sh"
# shellcheck source=lib/distro.sh
. "$REPO/lib/distro.sh"
# shellcheck source=lib/sof.sh
. "$REPO/lib/sof.sh"
# shellcheck source=lib/secureboot.sh
. "$REPO/lib/secureboot.sh"
# shellcheck source=lib/dkms.sh
. "$REPO/lib/dkms.sh"
# shellcheck source=lib/conflicts.sh
. "$REPO/lib/conflicts.sh"
# shellcheck source=lib/initramfs.sh
. "$REPO/lib/initramfs.sh"
# shellcheck source=lib/reload.sh
. "$REPO/lib/reload.sh"

usage() {
	cat <<EOF
Usage: sudo ./install.sh [options]

Installs the speaker amplifier driver, the SOF topology and the audio
settings for the Samsung Galaxy Book4 Ultra. Safe to run again to upgrade.

Options:
  --reload       switch to the new drivers now instead of after a reboot
                 (restarts the audio session of the user who ran sudo)
  --user NAME    user whose audio session is checked and restarted
                 (default: the user who ran sudo)
  --hires MODE   the hi-res topology: auto (default; used when the kernel
                 and the SOF firmware are known to work with it), on
                 (always) or off (keep the stock 48 kHz topology)
  --move-user-overrides
                 move PipeWire/WirePlumber files of the user that override
                 the sample rates into the backup (uninstall.sh puts them
                 back); without this option they are only listed
  --dry-run      show what would be done without changing anything
  -y, --yes      do not ask before installing packages or removing
                 earlier workarounds
  --no-deps      do not install packages; fail if DKMS or the kernel
                 headers are missing
  --force        install even if this is not a Galaxy Book4 Ultra
  -h, --help     show this help
  --version      show the version

Exit status: 0 success, 1 error, 2 usage, 3 unsupported hardware,
4 missing dependency, 5 Secure Boot key not enrolled.
EOF
}

OPT_RELOAD=0 OPT_FORCE=0 OPT_NODEPS=0 OPT_USER='' OPT_HIRES=auto OPT_MOVE_USER=0
while (($#)); do
	case $1 in
	--reload) OPT_RELOAD=1 ;;
	--force) OPT_FORCE=1 ;;
	--dry-run) DRY_RUN=1 ;;
	-y | --yes) ASSUME_YES=1 ;;
	--no-deps) OPT_NODEPS=1 ;;
	--move-user-overrides) OPT_MOVE_USER=1 ;;
	--user | --hires)
		[[ $# -ge 2 ]] || die "$EXIT_USAGE" "$1 needs a value"
		if [[ $1 == --user ]]; then OPT_USER=$2; else OPT_HIRES=$2; fi
		shift
		;;
	--user=*) OPT_USER=${1#--user=} ;;
	--hires=*) OPT_HIRES=${1#--hires=} ;;
	-h | --help) usage; exit 0 ;;
	--version) read_version "$REPO"; echo; exit 0 ;;
	*) usage >&2; die "$EXIT_USAGE" "Unknown option: $1" ;;
	esac
	shift
done
case $OPT_HIRES in
auto | on | off) ;;
*) usage >&2; die "$EXIT_USAGE" "--hires takes auto, on or off" ;;
esac

VERSION=$(read_version "$REPO")

check_sources() {
	local f
	for f in "$REPO/kernel/dkms.conf" \
		"$REPO/topology/$TPLG_NAME" "$REPO/topology/SHA256SUMS" \
		"$REPO/config/modprobe/$GB4_NAME.conf" \
		"$REPO/config/wireplumber/60-$GB4_NAME.conf" \
		"$REPO/config/wireplumber/51-$GB4_NAME.lua" \
		"$REPO/config/pipewire/60-$GB4_NAME.conf" \
		"$REPO/tools/$GB4_NAME-check"; do
		[[ -f $f ]] || die "$EXIT_ERROR" "Incomplete source tree: ${f#"$REPO"/} is missing"
	done
}

# verify_topology: the topology must match the checksum in SHA256SUMS.
verify_topology() {
	local want have
	want=$(awk -v n="$TPLG_NAME" '{ f = $2; sub(/^\*/, "", f); sub(/.*\//, "", f) } f == n { print $1 }' \
		"$REPO/topology/SHA256SUMS")
	[[ -n $want ]] || die "$EXIT_ERROR" "topology/SHA256SUMS has no entry for $TPLG_NAME"
	have=$(sha256_of "$REPO/topology/$TPLG_NAME")
	[[ $have == "$want" ]] ||
		die "$EXIT_ERROR" "topology/$TPLG_NAME does not match topology/SHA256SUMS (got $have)"
	ok "Topology checksum verified: $have"
}

# stage_modprobe_conf: set MODPROBE_SRC to the modprobe.d file to install:
# the project's file, without the topology selection (its last block) when
# the hi-res topology is not used.
STAGE_DIR='' MODPROBE_SRC=''
stage_modprobe_conf() {
	local src=$REPO/config/modprobe/$GB4_NAME.conf
	MODPROBE_SRC=$src
	((HIRES)) && return 0
	STAGE_DIR=$(mktemp -d)
	MODPROBE_SRC=$STAGE_DIR/$GB4_NAME.conf
	# Everything before the topology block, without trailing blank lines.
	awk '/^# Use the SOF topology/ { exit } { line[++n] = $0 }
		END { while (n > 0 && line[n] == "") n--; for (i = 1; i <= n; i++) print line[i] }' \
		"$src" >"$MODPROBE_SRC"
	if grep -q tplg_filename "$MODPROBE_SRC"; then
		die "$EXIT_ERROR" "config/modprobe/$GB4_NAME.conf: cannot remove the topology selection"
	fi
}

# install_session_config: the PipeWire and WirePlumber settings. The
# PipeWire file lets every output follow the stream rate; only the
# WirePlumber rules hold the speakers at 48 kHz. So the PipeWire file is
# installed only together with rules that this WirePlumber reads.
install_session_config() {
	if ((!HIRES)); then
		info "skipped    session settings (the stock 48 kHz topology stays in use)"
		return 0
	fi
	case $WP_SERIES in
	0.5) install_file "$REPO/config/wireplumber/60-$GB4_NAME.conf" "$WP_DEST" 0644 ;;
	0.4) install_file "$REPO/config/wireplumber/51-$GB4_NAME.lua" "$WP04_DEST" 0644 ;;
	*)
		warn "WirePlumber was not found. The PipeWire and WirePlumber settings are"
		warn "not installed, so the headphone output stays at 48 kHz in PipeWire."
		warn "Install WirePlumber, then run install.sh again."
		return 0
		;;
	esac
	install_file "$REPO/config/pipewire/60-$GB4_NAME.conf" "$PW_DEST" 0644
}

# Files installed by an earlier version or run that this run did not
# install: remove them when they are unchanged.
remove_stale_files() {
	local path cur
	for path in "${!OLD_FILES[@]}"; do
		manifest_has file "$path" && continue
		[[ -f $(rp "$path") ]] || continue
		cur=$(sha256_of "$(rp "$path")")
		if [[ $cur == "${OLD_FILES[$path]}" ]]; then
			remove_path "$path" "(no longer used)"
		else
			warn "$path is no longer used but was changed; left in place."
		fi
	done
}

# carry_over_old_records: after a failed run, keep the records of the
# installed version that this run did not replace, so that uninstall.sh
# and the next run still know these files.
carry_over_old_records() {
	local path rec type key rest
	for path in "${!OLD_FILES[@]}"; do
		manifest_has file "$path" && continue
		[[ -f $(rp "$path") ]] && manifest_add file "$path" "${OLD_FILES[$path]}"
	done
	for rec in "${OLD_OTHER[@]}"; do
		IFS=$'\t' read -r type key rest <<<"$rec"
		manifest_has "$type" "$key" && continue
		[[ $type == srctree && ! -d $(rp "$key") ]] && continue
		NEW_RECORDS+=("$rec")
	done
	for key in "${!OLD_SETTINGS[@]}"; do
		manifest_has setting "$key" || manifest_add setting "$key" "${OLD_SETTINGS[$key]}"
	done
}

# finish_manifest OK: record directories and backups and write the
# manifest. Also runs when the installation stops part way (OK is 0), so
# that uninstall.sh and --restore-previous find everything that was
# changed; the version stays the installed one then.
MANIFEST_DONE=0
finish_manifest() {
	local success=$1 b d v=$VERSION
	((MANIFEST_DONE)) && return 0
	MANIFEST_DONE=1
	if ((!success)); then
		v=${OLD_VERSION:-$VERSION}
		carry_over_old_records
	fi
	NEW_RECORDS=("version"$'\t'"$v" "${NEW_RECORDS[@]}")
	# Keep directories created now or by an earlier run, and backups.
	for d in "${OLD_DIRS[@]}" "${CREATED_DIRS[@]}"; do
		[[ -d $(rp "$d") ]] && ! manifest_has dir "$d" && manifest_add dir "$d"
	done
	for b in "${OLD_BACKUPS[@]}"; do
		[[ -d $(rp "$b") ]] && manifest_add backup "$b"
	done
	if backup_used; then
		manifest_add backup "$BACKUP_DIR"
	fi
	manifest_write
}

PREVIOUS_REMOVED=0
# shellcheck disable=SC2329 # run by the EXIT trap
on_exit() {
	local rc=$?
	if [[ -n $STAGE_DIR ]]; then
		rm -rf "$STAGE_DIR"
	fi
	if ((rc != 0 && MANIFEST_DONE == 0)) && [[ $DRY_RUN != 1 ]] && { ((CHANGED)) || backup_used; }; then
		warn "The installation stopped part way; recording what was changed."
		manifest_has dkms "$GB4_NAME" || manifest_add dkms "$GB4_NAME" "$VERSION"
		finish_manifest 0
		if ((PREVIOUS_REMOVED)); then
			warn "The earlier speaker workarounds were already removed. Fix the problem"
			warn "above and run install.sh again, or go back to the earlier setup with:"
			warn "  sudo $REPO/uninstall.sh --restore-previous"
		fi
	fi
	return "$rc"
}

run_check_tool() {
	[[ $DRY_RUN == 1 ]] && return 0
	GB4_ROOT=$R "$(rp "$CHECK_DEST")" || true
}

# kernel_drives_amps: true when the running kernel has its own driver for
# the amplifiers (snd-hda-scodec-max98390 shipped with the kernel rather
# than built by DKMS).
kernel_drives_amps() {
	local path
	path=$(sys modinfo -k "$KVER" -n snd_hda_scodec_max98390 2>/dev/null) || return 1
	[[ -n $path && $path != */updates/* && $path != */extra/* && $path != */dkms/* ]]
}

# DKMS with modprobe_on_install (the default on Fedora) loads new modules
# for the running kernel right away.
dkms_loads_on_install() {
	local f
	for f in "$(rp /etc/dkms/framework.conf)" "$(rp /etc/dkms/framework.conf.d)"/*.conf; do
		[[ -r $f ]] || continue
		grep -Eq '^[[:space:]]*modprobe_on_install=["'\'']?(true|yes|1)' "$f" && return 0
	done
	return 1
}

main() {
	local sb=0 hires

	echo "$GB4_NAME $VERSION"
	[[ $DRY_RUN == 1 ]] && echo "Dry run: nothing is changed."
	require_root
	take_lock
	start_log install

	check_sources

	step "Checking the hardware"
	check_hardware "$OPT_FORCE"

	step "Checking build dependencies"
	detect_distro
	if secure_boot_enabled; then
		sb=1
		info "Secure Boot: enabled"
	else
		info "Secure Boot: disabled"
	fi
	install_dependencies "$sb" "$OPT_NODEPS"

	step "Checking the kernel, the SOF firmware and WirePlumber"
	verify_topology
	check_sof_runtime "$OPT_HIRES"
	detect_session_manager
	if kernel_drives_amps; then
		info "Kernel $KVER has its own driver for these amplifiers"
		info "(snd-hda-scodec-max98390). The driver of this project is installed"
		info "as well; it finds no amplifier to bind on such a kernel and stays idle."
	fi

	manifest_load
	if [[ -n $OLD_VERSION ]]; then
		info "Installed version: $OLD_VERSION; installing $VERSION"
	fi
	trap on_exit EXIT

	step "Looking for earlier workarounds"
	scan_previous
	report_previous
	if ((${#PREV_UNITS[@]} + ${#PREV_FILES[@]} + ${#PREV_DKMS[@]})); then
		info "They are removed after the new driver has been installed (a backup is"
		info "kept; uninstall.sh --restore-previous puts them back). The running"
		info "audio session is not interrupted."
		confirm "Remove the earlier workarounds?" ||
			die "$EXIT_ERROR" "Stopped; nothing was installed."
	fi

	step "Building the amplifier driver with DKMS"
	[[ $sb == 1 ]] && prepare_signing_key
	build_dkms_module "$REPO" "$VERSION"

	step "Installing the amplifier driver"
	if dkms_loads_on_install && [[ $DKMS_STATE != installed ]]; then
		info "DKMS is set to load new modules at once (modprobe_on_install), so the"
		info "driver may start now and take over amplifiers that no other driver holds."
	fi
	install_dkms_module "$VERSION"
	if [[ $sb == 1 ]]; then
		[[ -n $DKMS_OUTPUT ]] && find_mok_cert "$DKMS_OUTPUT"
		check_enrollment
		manifest_add setting mok_cert "$MOK_CERT"
	fi

	# Only now that the new driver is in place: if anything before this
	# point failed, the earlier setup is still complete.
	if ((${#PREV_UNITS[@]} + ${#PREV_FILES[@]} + ${#PREV_DKMS[@]})); then
		step "Removing earlier workarounds"
		PREVIOUS_REMOVED=1
		remove_previous
	fi

	step "Installing the topology and the configuration"
	stage_modprobe_conf
	if ((HIRES)); then
		install_file "$REPO/topology/$TPLG_NAME" "$TPLG_DEST" 0644
	fi
	install_file "$MODPROBE_SRC" "$MODPROBE_DEST" 0644
	install_session_config
	install_file "$REPO/tools/$GB4_NAME-check" "$CHECK_DEST" 0755
	if ((HIRES)); then hires=on; else hires=off; fi
	manifest_add setting hires "$hires"
	manifest_add setting wireplumber "$WP_SERIES"
	[[ -n $SOF_FW_VERSION ]] && manifest_add setting firmware "$SOF_FW_VERSION"
	remove_stale_files

	step "Checking for settings that override this project"
	scan_suspicious
	report_suspicious
	user_overrides "$OPT_MOVE_USER"
	((${#SUSPICIOUS[@]} + ${#USER_OVERRIDES[@]})) || ok "Nothing found."

	finish_manifest 1

	step "Checking the initramfs"
	update_initramfs || warn "Rebuild it by hand before rebooting."

	if [[ $OPT_RELOAD == 1 ]]; then
		if ((SB_ACTION_NEEDED)); then
			warn "Not reloading: the module cannot load before its signing key is enrolled."
		else
			step "Reloading the audio drivers"
			if reload_audio install; then
				step "Checking the result"
				run_check_tool
			else
				warn "Reboot to switch to the new drivers."
			fi
		fi
	fi

	step "Done"
	[[ -n ${LOG_FILE:-} ]] && info "Log: $LOG_FILE"
	if [[ $OPT_RELOAD != 1 || $SB_ACTION_NEEDED != 0 ]]; then
		info "Reboot to start using the new drivers. Then run"
		info "  $CHECK_DEST"
		info "to verify the installation."
	fi
	case $SB_ACTION_NEEDED in
	1) exit "$EXIT_SECUREBOOT" ;;
	2) warn "Secure Boot: enroll the key in the MOK manager at the next boot (see above)." ;;
	esac
	exit 0
}

main "$@"
