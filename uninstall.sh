#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Remove galaxybook4-audio: everything listed in the installation manifest,
# the DKMS module, and (with --restore-previous) put back the earlier
# workarounds the installer removed.

set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# shellcheck source=lib/common.sh
. "$REPO/lib/common.sh"
# shellcheck source=lib/hardware.sh
. "$REPO/lib/hardware.sh"
# shellcheck source=lib/distro.sh
. "$REPO/lib/distro.sh"
# shellcheck source=lib/secureboot.sh
. "$REPO/lib/secureboot.sh"
# shellcheck source=lib/dkms.sh
. "$REPO/lib/dkms.sh"
# shellcheck source=lib/initramfs.sh
. "$REPO/lib/initramfs.sh"
# shellcheck source=lib/reload.sh
. "$REPO/lib/reload.sh"

usage() {
	cat <<EOF
Usage: sudo ./uninstall.sh [options]

Removes the amplifier driver, the topology and the audio settings that
install.sh put on this system.

Options:
  --restore-previous  put back the earlier workarounds that install.sh
                      removed (from the backup it kept)
  --reload            switch back to the stock drivers now instead of
                      after a reboot
  --user NAME         user whose audio session is restarted with --reload
                      (default: the user who ran sudo)
  --dry-run           show what would be done without changing anything
  -y, --yes           do not ask for confirmation
  -h, --help          show this help
EOF
}

OPT_RESTORE=0 OPT_RELOAD=0 OPT_USER=
while (($#)); do
	case $1 in
	--restore-previous) OPT_RESTORE=1 ;;
	--reload) OPT_RELOAD=1 ;;
	--dry-run) DRY_RUN=1 ;;
	-y | --yes) ASSUME_YES=1 ;;
	--user)
		[[ $# -ge 2 ]] || die "$EXIT_USAGE" "--user needs a user name"
		OPT_USER=$2
		shift
		;;
	--user=*) OPT_USER=${1#--user=} ;;
	-h | --help) usage; exit 0 ;;
	*) usage >&2; die "$EXIT_USAGE" "Unknown option: $1" ;;
	esac
	shift
done

# Fixed paths, used when there is no manifest.
KNOWN_FILES=("$TPLG_DEST" "$MODPROBE_DEST" "$WP_DEST" "$WP04_DEST" "$PW_DEST" "$CHECK_DEST")

declare -a RESTORED_UNITS=() KEPT_BACKUPS=()
RESTORED_MODULES=

# own_source DEST: the file of this source tree that is installed at DEST.
own_source() {
	case $1 in
	"$TPLG_DEST") echo "$REPO/topology/$TPLG_NAME" ;;
	"$MODPROBE_DEST") echo "$REPO/config/modprobe/$GB4_NAME.conf" ;;
	"$WP_DEST") echo "$REPO/config/wireplumber/60-$GB4_NAME.conf" ;;
	"$WP04_DEST") echo "$REPO/config/wireplumber/51-$GB4_NAME.lua" ;;
	"$PW_DEST") echo "$REPO/config/pipewire/60-$GB4_NAME.conf" ;;
	"$CHECK_DEST") echo "$REPO/tools/$GB4_NAME-check" ;;
	esac
}

remove_installed_files() {
	local path cur src
	# The fixed paths too, in case the manifest misses one of them.
	for path in "${KNOWN_FILES[@]}"; do
		[[ -f $(rp "$path") && -z ${OLD_FILES[$path]:-} ]] && OLD_FILES[$path]=unknown
	done
	for path in "${!OLD_FILES[@]}"; do
		[[ -f $(rp "$path") ]] || continue
		cur=$(sha256_of "$(rp "$path")")
		if [[ ${OLD_FILES[$path]} == unknown ]]; then
			src=$(own_source "$path")
			if [[ -z $src || ! -f $src || $(sha256_of "$src") != "$cur" ]]; then
				warn "$path is not in the manifest; a copy is kept in $(backup_dir)."
				backup_file modified "$path"
			fi
		elif [[ $cur != "${OLD_FILES[$path]}" ]]; then
			# Leaving it would keep settings that refer to removed files
			# (such as the topology), so keep a copy and remove it.
			warn "$path was changed after installation; a copy is kept in $(backup_dir)."
			backup_file modified "$path"
		fi
		remove_path "$path"
	done
}

remove_dkms_module() {
	local v d
	for v in $(dkms_versions "$GB4_NAME"); do
		info "Removing DKMS module $GB4_NAME/$v"
		dkms_do remove "$GB4_NAME/$v" --all || warn "dkms remove $GB4_NAME/$v failed"
	done
	for d in "$(rp "$SRC_PREFIX")"-*; do
		[[ -d $d ]] || continue
		[[ -f $d/dkms.conf ]] && owner_of "${d#"$R"}/dkms.conf" >/dev/null && continue
		remove_tree "${d#"$R"}"
	done
}

# restore_backup DIR: put back what the backup in DIR holds. Files of the
# user that the installer moved aside always come back; earlier
# workarounds only with --restore-previous; copies of this project's own
# files never. What is not put back stays in the backup.
restore_backup() {
	local dir=$1 index type class a b c path kept=0
	index=$(rp "$dir/index")
	[[ -f $index ]] || return 0
	while IFS=$'\t' read -r type class a b c; do
		case $class in
		user) ;;
		previous) [[ $OPT_RESTORE == 1 ]] || { kept=1; continue; } ;;
		*) kept=1; continue ;;
		esac
		case $type in
		file)
			path=$a
			if [[ -e $(rp "$path") || -L $(rp "$path") ]]; then
				warn "$path exists; not overwriting it with the backup."
				kept=1
				continue
			fi
			# Never bring back a file that selects the topology this
			# uninstall removes: the sound card would not start.
			if grep -qF "$TPLG_NAME" "$(rp "$dir/$c")" 2>/dev/null; then
				warn "Not restoring $path: it selects $TPLG_NAME, which is removed."
				kept=1
				continue
			fi
			if [[ $DRY_RUN == 1 ]]; then
				info "[dry-run] restore $path"
				continue
			fi
			make_parents "$path" "$(rp "$dir/$c")"
			cp -a "$(rp "$dir/$c")" "$(rp "$path")"
			chmod "$b" "$(rp "$path")"
			selinux_relabel "$path"
			info "restored   $path"
			if [[ $path == /etc/modules-load.d/* ]]; then
				RESTORED_MODULES+=" $(config_modules "$(rp "$path")")"
			fi
			;;
		unit)
			[[ $b == enabled ]] && RESTORED_UNITS+=("$a")
			;;
		dkms)
			restore_dkms "$dir" "$a" "$b" "$c"
			;;
		esac
	done <"$index"
	((kept)) && KEPT_BACKUPS+=("$dir")
	return 0
}

# make_parents PATH STORED: create the missing directories above PATH,
# owned like the stored copy (a file in a home directory belongs to its
# user, not to root).
make_parents() {
	local d=${1%/*} owner missing=()
	while [[ -n $d && ! -d $(rp "$d") ]]; do
		missing=("$d" "${missing[@]}")
		d=${d%/*}
	done
	((${#missing[@]})) || return 0
	owner=$(stat -c %u:%g "$2")
	for d in "${missing[@]}"; do
		mkdir "$(rp "$d")"
		chown "$owner" "$(rp "$d")" 2>/dev/null || true
	done
}

config_modules() {
	sed -e 's/#.*//' -e '/^[[:space:]]*$/d' "$1" | tr '\n' ' '
}

restore_dkms() {
	local dir=$1 name=$2 ver=$3 stored=$4 src=/usr/src/$2-$3
	info "Restoring DKMS module $name/$ver"
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] dkms add/install $name/$ver"
		return 0
	fi
	if [[ ! -d $(rp "$src") ]]; then
		mkdir -p "$(rp "$src")"
		cp -a "$(rp "$dir/$stored")/." "$(rp "$src")/"
	fi
	if [[ $(dkms_state "$name" "$ver" "$KVER") == none ]]; then
		dkms_do add -m "$name" -v "$ver" || { warn "dkms add $name/$ver failed"; return 0; }
	fi
	dkms_do install -m "$name" -v "$ver" -k "$KVER" ||
		warn "dkms install $name/$ver failed; the earlier speaker driver is not active."
}

enable_restored_units() {
	local u
	((${#RESTORED_UNITS[@]})) || return 0
	have_cmd systemctl || return 0
	run systemctl daemon-reload || true
	for u in "${RESTORED_UNITS[@]}"; do
		run systemctl enable "$u" || warn "systemctl enable $u failed"
	done
}

remove_created_dirs() {
	local d
	# Deepest first.
	while IFS= read -r d; do
		[[ -n $d && -d $(rp "$d") ]] || continue
		if [[ $DRY_RUN == 1 ]]; then
			info "[dry-run] rmdir $d (if empty)"
		else
			rmdir "$(rp "$d")" 2>/dev/null && info "removed    $d/"
		fi
	done < <(printf '%s\n' "${OLD_DIRS[@]}" | awk '{ print length($0) "\t" $0 }' | sort -rn | cut -f2-)
	return 0
}

# remove_state: delete the state directory, or, when backups were kept,
# leave a manifest that lists only them, so that a later
# "uninstall.sh --restore-previous" still finds them.
remove_state() {
	local b
	backup_used && KEPT_BACKUPS+=("$BACKUP_DIR")
	if ((${#KEPT_BACKUPS[@]} == 0)); then
		remove_tree "$STATE_DIR"
		return 0
	fi
	for b in "${OLD_BACKUPS[@]}"; do
		[[ " ${KEPT_BACKUPS[*]} " == *" $b "* ]] || remove_tree "$b"
	done
	NEW_RECORDS=()
	manifest_add version "${OLD_VERSION:-unknown}"
	for b in "${KEPT_BACKUPS[@]}"; do
		manifest_add backup "$b"
	done
	manifest_write
	info "Backups that were not restored are kept in:"
	for b in "${KEPT_BACKUPS[@]}"; do
		info "  $b"
	done
	info "\"uninstall.sh --restore-previous\" restores the earlier workarounds from"
	info "them. Delete $STATE_DIR when they are no longer needed."
}

main() {
	local b
	echo "$GB4_NAME uninstall"
	[[ $DRY_RUN == 1 ]] && echo "Dry run: nothing is changed."
	require_root
	take_lock
	start_log uninstall
	detect_distro

	manifest_load
	if [[ -n $OLD_VERSION ]]; then
		info "Installed version: $OLD_VERSION"
	elif [[ ! -f $(rp "$MANIFEST") ]]; then
		warn "No installation manifest found; removing the known files of $GB4_NAME."
	fi
	confirm "Remove $GB4_NAME?" || die "$EXIT_ERROR" "Stopped; nothing was changed."

	step "Removing the amplifier driver"
	remove_dkms_module

	step "Removing installed files"
	remove_installed_files

	step "Restoring backups"
	if ((${#OLD_BACKUPS[@]} == 0)); then
		info "No backups."
	fi
	for b in "${OLD_BACKUPS[@]}"; do
		restore_backup "$b"
	done
	enable_restored_units
	remove_created_dirs
	remove_state
	CHANGED=1

	step "Checking the initramfs"
	update_initramfs || warn "Rebuild it by hand before rebooting."

	if [[ $OPT_RELOAD == 1 ]]; then
		step "Reloading the audio drivers"
		RELOAD_EXTRA_MODULES=${RESTORED_MODULES# }
		if reload_audio uninstall; then
			local u
			for u in "${RESTORED_UNITS[@]}"; do
				# Start what would run at boot; not the units for resume.
				grep -Eq '^WantedBy=.*(multi-user|sound)\.target' \
					"$(rp "/etc/systemd/system/$u")" 2>/dev/null || continue
				run systemctl start "$u" || warn "systemctl start $u failed"
			done
		else
			warn "Reboot to switch back to the stock drivers."
		fi
	else
		info "Reboot to switch back to the stock drivers."
	fi

	if secure_boot_enabled; then
		find_mok_cert ""
		info "The DKMS signing key stays enrolled; other DKMS modules may use it."
		info "To remove it: sudo mokutil --delete $MOK_CERT"
	fi
	step "Done"
	if [[ -n ${LOG_FILE:-} ]]; then
		info "Log: $LOG_FILE"
		info "The logs of $GB4_NAME are kept in $LOG_DIR; delete that"
		info "directory when they are no longer needed."
	fi
	exit 0
}

main "$@"
