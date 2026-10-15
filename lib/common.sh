# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Shared helpers for install.sh and uninstall.sh.
#
# Every file system path the scripts touch is written as an absolute path
# and passed through rp(), which prefixes it with $GB4_ROOT. With GB4_ROOT
# unset (the normal case) the scripts work on the running system. With
# GB4_ROOT set they work on a directory tree instead; external commands are
# then only run from $GB4_STUB_DIR, so a test can never reach the real
# system by accident.

GB4_NAME=galaxybook4-audio

R=${GB4_ROOT:-}
R=${R%/}
DRY_RUN=${GB4_DRY_RUN:-0}
ASSUME_YES=${GB4_ASSUME_YES:-0}

STATE_DIR=/var/lib/$GB4_NAME
MANIFEST=$STATE_DIR/manifest
BACKUP_ROOT=$STATE_DIR/backup
LOG_DIR=/var/log/$GB4_NAME
LOCK_FILE=/run/$GB4_NAME.lock

TPLG_NAME=sof-hda-generic-2ch-galaxybook4.tplg
TPLG_DEST=/lib/firmware/updates/intel/sof-ipc4-tplg/$TPLG_NAME
MODPROBE_DEST=/etc/modprobe.d/$GB4_NAME.conf
WP_DEST=/etc/wireplumber/wireplumber.conf.d/60-$GB4_NAME.conf
WP04_DEST=/etc/wireplumber/main.lua.d/51-$GB4_NAME.lua
PW_DEST=/etc/pipewire/pipewire.conf.d/60-$GB4_NAME.conf
CHECK_DEST=/usr/local/sbin/$GB4_NAME-check
SRC_PREFIX=/usr/src/$GB4_NAME
MODULE_NAME=max98390_galaxybook

# Exit codes shared by the scripts.
EXIT_OK=0
EXIT_ERROR=1
EXIT_USAGE=2
EXIT_HARDWARE=3
EXIT_DEPENDENCY=4
EXIT_SECUREBOOT=5

KVER=${GB4_KVER:-$(uname -r)}
RUN_TS=$(date +%Y%m%d-%H%M%S)
RUN_START=$(date +%s)

# Set by file helpers when something on disk changed in this run.
CHANGED=0

if [[ -t 1 ]]; then
	_c_bold=$'\e[1m' _c_red=$'\e[31m' _c_yellow=$'\e[33m'
	_c_green=$'\e[32m' _c_reset=$'\e[0m'
else
	_c_bold='' _c_red='' _c_yellow='' _c_green='' _c_reset=''
fi

step()  { printf '\n%s==> %s%s\n' "$_c_bold" "$*" "$_c_reset"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    %s%s%s\n' "$_c_green" "$*" "$_c_reset"; }
warn()  { printf '%sWARNING:%s %s\n' "$_c_yellow" "$_c_reset" "$*" >&2; }
error() { printf '%sERROR:%s %s\n' "$_c_red" "$_c_reset" "$*" >&2; }

# die CODE MESSAGE...
die() {
	local code=$1
	shift
	error "$*"
	exit "$code"
}

# rp PATH: the real location of an absolute PATH (honours GB4_ROOT).
rp() {
	printf '%s%s' "$R" "$1"
}

# sys COMMAND [ARGS...]: run an external system command.
sys() {
	local cmd=$1
	shift
	if [[ -n $R ]]; then
		[[ -n ${GB4_STUB_DIR:-} && -x $GB4_STUB_DIR/$cmd ]] ||
			die "$EXIT_ERROR" "sandbox mode: no stub for '$cmd' in GB4_STUB_DIR"
		"$GB4_STUB_DIR/$cmd" "$@"
	else
		command "$cmd" "$@"
	fi
}

# have_cmd COMMAND: true when sys() can run COMMAND.
have_cmd() {
	if [[ -n $R ]]; then
		[[ -n ${GB4_STUB_DIR:-} && -x $GB4_STUB_DIR/$1 ]]
	else
		command -v "$1" >/dev/null 2>&1
	fi
}

# run COMMAND [ARGS...]: run a command that changes the system, or only
# print it in dry-run mode.
run() {
	if [[ $DRY_RUN == 1 ]]; then
		printf '    [dry-run] %s\n' "$*"
		return 0
	fi
	sys "$@"
}

# confirm QUESTION: ask on the terminal; true on yes. --yes answers yes.
confirm() {
	local answer
	[[ $ASSUME_YES == 1 ]] && return 0
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] $1 yes"
		return 0
	fi
	if ! { : </dev/tty; } 2>/dev/null; then
		error "No terminal to ask: $1"
		info "Run again with --yes to proceed without asking."
		return 1
	fi
	printf '%s [Y/n] ' "$1" >/dev/tty
	read -r answer </dev/tty || return 1
	[[ -z $answer || $answer == [Yy]* ]]
}

require_root() {
	[[ -n $R || $DRY_RUN == 1 ]] && return 0
	[[ $EUID -eq 0 ]] || die "$EXIT_USAGE" "This must run as root, for example: sudo $0"
}

# Run lock: one installer or uninstaller at a time.
take_lock() {
	local lock
	[[ $DRY_RUN == 1 ]] && return 0
	lock=$(rp "$LOCK_FILE")
	mkdir -p "${lock%/*}"
	exec 9>"$lock"
	if command -v flock >/dev/null 2>&1; then
		flock -n 9 || die "$EXIT_ERROR" "Another $GB4_NAME install or uninstall is running."
	fi
}

# Copy all output of this run into a log file under the state directory.
start_log() {
	local name=$1 dir
	[[ $DRY_RUN == 1 ]] && return 0
	dir=$(rp "$LOG_DIR")
	mkdir -p "$dir"
	LOG_FILE=$LOG_DIR/$name-$RUN_TS.log
	exec > >(tee -a "$(rp "$LOG_FILE")") 2>&1
}

sha256_of() {
	sha256sum "$1" | cut -d' ' -f1
}

# The version of this project, from the VERSION file of the source tree.
read_version() {
	local v
	v=$(tr -d ' \t\r\n' <"$1/VERSION") || die "$EXIT_ERROR" "Cannot read $1/VERSION"
	[[ $v =~ ^[0-9]+(\.[0-9]+)*([.~+-][A-Za-z0-9.]+)?$ ]] ||
		die "$EXIT_ERROR" "VERSION '$v' is not a version number"
	printf '%s' "$v"
}

# --- package ownership --------------------------------------------------

# owner_of PATH: print the package that owns PATH; false when none does.
owner_of() {
	local path=$1 out
	if have_cmd rpm && out=$(sys rpm -qf --qf '%{NAME}\n' "$path" 2>/dev/null) &&
		[[ -n $out && $out != *"not owned"* ]]; then
		printf '%s' "${out%%$'\n'*}"
		return 0
	fi
	if have_cmd dpkg && out=$(sys dpkg -S "$path" 2>/dev/null) && [[ -n $out ]]; then
		printf '%s' "${out%%:*}"
		return 0
	fi
	if have_cmd pacman && out=$(sys pacman -Qqo "$path" 2>/dev/null) && [[ -n $out ]]; then
		printf '%s' "${out%%$'\n'*}"
		return 0
	fi
	return 1
}

# --- manifest -----------------------------------------------------------
#
# The manifest lists what the installer put on the system, one record per
# line, fields separated by tabs:
#
#   version <version>
#   file    <path> <sha256>
#   dir     <path>              directory the installer created
#   dkms    <name> <version>
#   srctree <path>
#   backup  <backup directory>
#   setting <name> <value>      a choice the installer made (hires,
#                               wireplumber, firmware, mok_cert)
#
# A backup directory holds an "index" file with tab separated records:
#
#   file <class> <original path> <mode> <stored name>
#   unit <class> <unit name> <enabled|disabled>
#   dkms <class> <module name> <version> <stored source directory>
#
# <class> says what uninstall.sh does with the backup:
#
#   previous  an earlier workaround the installer removed; put back only
#             with --restore-previous
#   user      a PipeWire or WirePlumber file of the user that the installer
#             moved aside on request; always put back
#   modified  a copy of one of this project's own files that was changed by
#             hand or was already in the way; never put back automatically,
#             because it may select the topology that uninstall removes

declare -A OLD_FILES=()
declare -a OLD_DIRS=() OLD_BACKUPS=() OLD_OTHER=() NEW_RECORDS=()
declare -A OLD_SETTINGS=()
OLD_VERSION=

manifest_load() {
	local m type a b line
	m=$(rp "$MANIFEST")
	OLD_FILES=() OLD_DIRS=() OLD_BACKUPS=() OLD_OTHER=() OLD_SETTINGS=() OLD_VERSION=
	[[ -f $m ]] || return 0
	while IFS= read -r line; do
		IFS=$'\t' read -r type a b _ <<<"$line"
		case $type in
		version) OLD_VERSION=$a ;;
		file) OLD_FILES[$a]=$b ;;
		dir) OLD_DIRS+=("$a") ;;
		backup) OLD_BACKUPS+=("$a") ;;
		setting) OLD_SETTINGS[$a]=$b ;;
		dkms | srctree) OLD_OTHER+=("$line") ;;
		esac
	done <"$m"
}

# manifest_has TYPE KEY: true when this run recorded TYPE KEY already.
manifest_has() {
	local rec
	for rec in "${NEW_RECORDS[@]}"; do
		[[ $rec == "$1"$'\t'"$2" || $rec == "$1"$'\t'"$2"$'\t'* ]] && return 0
	done
	return 1
}

manifest_add() {
	local IFS=$'\t'
	NEW_RECORDS+=("$*")
}

manifest_write() {
	local m tmp
	[[ $DRY_RUN == 1 ]] && return 0
	m=$(rp "$MANIFEST")
	mkdir -p "${m%/*}"
	tmp=$m.tmp.$$
	{
		printf '# %s manifest, written %s\n' "$GB4_NAME" "$RUN_TS"
		printf '%s\n' "${NEW_RECORDS[@]}"
	} >"$tmp"
	chmod 0644 "$tmp"
	mv -f "$tmp" "$m"
}

# --- backups ------------------------------------------------------------

# The backup directory of this run, unique even for runs in the same
# second; created when first used.
BACKUP_DIR=$BACKUP_ROOT/$RUN_TS
_n=1
while [[ -e $R$BACKUP_DIR ]]; do
	BACKUP_DIR=$BACKUP_ROOT/$RUN_TS-$_n
	_n=$((_n + 1))
done
unset _n

backup_dir() {
	if [[ $DRY_RUN != 1 && ! -d $(rp "$BACKUP_DIR") ]]; then
		mkdir -p "$(rp "$BACKUP_DIR")/files"
		: >>"$(rp "$BACKUP_DIR")/index"
	fi
	printf '%s' "$BACKUP_DIR"
}

backup_used() {
	[[ -d $(rp "$BACKUP_DIR") ]]
}

backup_index_add() {
	local IFS=$'\t'
	[[ $DRY_RUN == 1 ]] && return 0
	printf '%s\n' "$*" >>"$(rp "$(backup_dir)")/index"
}

# backup_file CLASS PATH: keep a copy of PATH in this run's backup.
backup_file() {
	local class=$1 path=$2 dir stored mode
	dir=$(backup_dir)
	stored=files${path}
	mode=$(stat -c %a "$(rp "$path")")
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] back up $path"
		return 0
	fi
	mkdir -p "$(rp "$dir/${stored%/*}")"
	cp -a "$(rp "$path")" "$(rp "$dir/$stored")"
	backup_index_add file "$class" "$path" "$mode" "$stored"
}

# --- files --------------------------------------------------------------

# make_dirs PATH: create the directory PATH and any missing parents,
# recording each created directory in the manifest.
make_dirs() {
	local path=$1 parent
	[[ -d $(rp "$path") ]] && return 0
	parent=${path%/*}
	[[ -n $parent ]] && make_dirs "$parent"
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] mkdir $path"
	else
		mkdir "$(rp "$path")"
	fi
	CREATED_DIRS+=("$path")
}
declare -a CREATED_DIRS=()

selinux_relabel() {
	[[ $DRY_RUN == 1 ]] && return 0
	have_cmd selinuxenabled || return 0
	sys selinuxenabled 2>/dev/null || return 0
	have_cmd restorecon || return 0
	sys restorecon -RF "$(rp "$1")" >/dev/null 2>&1 || warn "restorecon failed on $1"
}

# install_file SOURCE DEST MODE: install SOURCE at DEST and record it.
# Replaces a file the installer wrote before; keeps a copy of anything else
# that is in the way.
install_file() {
	local src=$1 dest=$2 mode=$3 real sum cur tmp
	real=$(rp "$dest")
	sum=$(sha256_of "$src")
	if [[ -f $real ]]; then
		cur=$(sha256_of "$real")
		if [[ $cur == "$sum" ]]; then
			[[ $DRY_RUN == 1 ]] || chmod "$mode" "$real"
			info "unchanged  $dest"
			manifest_add file "$dest" "$sum"
			return 0
		fi
		# Every destination is named after this project, so what is there
		# is a copy of one of its files. The backup is never put back by
		# uninstall.sh: an old modprobe.d file would select the topology
		# that uninstall removes, and the sound card would not start.
		if [[ -z ${OLD_FILES[$dest]:-} ]]; then
			warn "$dest exists but is not in the manifest of $GB4_NAME;"
			warn "replacing it. A copy is kept in $(backup_dir)."
			backup_file modified "$dest"
		elif [[ ${OLD_FILES[$dest]} != "$cur" ]]; then
			warn "$dest was changed after installation; replacing it."
			warn "A copy is kept in $(backup_dir)."
			backup_file modified "$dest"
		fi
	elif [[ -e $real || -L $real ]]; then
		die "$EXIT_ERROR" "$dest exists and is not a regular file"
	fi
	make_dirs "${dest%/*}"
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] install $dest"
	else
		tmp=$real.$GB4_NAME.tmp
		cp "$src" "$tmp"
		chmod "$mode" "$tmp"
		mv -f "$tmp" "$real"
		selinux_relabel "$dest"
		info "installed  $dest"
	fi
	CHANGED=1
	manifest_add file "$dest" "$sum"
}

# remove_path PATH [NOTE]: delete a file or symbolic link (honours dry-run).
remove_path() {
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] remove $1${2:+ $2}"
		return 0
	fi
	rm -f "$(rp "$1")"
	info "removed    $1${2:+ $2}"
	CHANGED=1
}

# remove_tree PATH: delete a directory tree (honours dry-run).
remove_tree() {
	[[ -n $1 && $1 != / ]] || die "$EXIT_ERROR" "refusing to remove '$1'"
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] remove $1/"
		return 0
	fi
	rm -rf "$(rp "$1")"
	info "removed    $1/"
	CHANGED=1
}

# --- user session -------------------------------------------------------

# The user whose audio session the scripts look at: --user, else the user
# who ran sudo.
target_user() {
	local u=${OPT_USER:-${SUDO_USER:-}}
	[[ -n $u && $u != root ]] && printf '%s' "$u"
}

user_home() {
	local entry
	if [[ -n ${GB4_USER_HOME:-} ]]; then
		printf '%s' "$GB4_USER_HOME"
		return 0
	fi
	entry=$(getent passwd "$1") || return 1
	entry=${entry#*:*:*:*:*:}
	printf '%s' "${entry%%:*}"
}

user_uid() {
	if [[ -n ${GB4_USER_UID:-} ]]; then
		printf '%s' "$GB4_USER_UID"
		return 0
	fi
	id -u "$1"
}
