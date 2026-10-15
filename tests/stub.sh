#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Stand-in for the system commands the installer runs, for tests in a
# sandbox root ($GB4_ROOT). The test harness links every command name to
# this script; it logs each call to $GB4_STUB_LOG and keeps its state in
# files under $GB4_ROOT/.stub, so nothing outside the sandbox is touched.

set -euo pipefail

cmd=${0##*/}
R=${GB4_ROOT:?GB4_ROOT is not set}
S=$R/.stub
mkdir -p "$S"
printf '%s %s\n' "$cmd" "$*" >>"${GB4_STUB_LOG:-$S/log}"

kver=${GB4_KVER:-6.0.0-test}

owned() { # path -> package
	[[ -f $S/owned ]] && awk -v p="$1" '$1 == p { print $2; found = 1 } END { exit !found }' "$S/owned"
}
pkg_installed() {
	[[ -f $S/packages ]] && grep -qx "$1" "$S/packages"
}

dkms_main() {
	local action=$1 name='' ver='' k='' all=0
	shift
	while (($#)); do
		case $1 in
		-m) name=$2; shift ;;
		-v) ver=$2; shift ;;
		-k) k=$2; shift ;;
		--all) all=1 ;;
		*/*) name=${1%/*}; ver=${1#*/} ;;
		esac
		shift
	done
	local db=$R/var/lib/dkms
	case $action in
	status)
		local n v d
		for d in "$db"/*/*/; do
			[[ -d $d ]] || continue
			d=${d%/}
			v=${d##*/}
			n=${d%/*}
			n=${n##*/}
			[[ -z $name || $n == "$name" ]] || continue
			[[ -z $ver || $v == "$ver" ]] || continue
			local any=0 f kv
			for f in "$d"/*.installed "$d"/*.built; do
				[[ -e $f ]] || continue
				kv=${f##*/}
				kv=${kv%.*}
				[[ -z $k || $kv == "$k" ]] || continue
				[[ $f == *.built && -e $d/$kv.installed ]] && continue
				any=1
				if [[ $f == *.installed ]]; then
					echo "$n/$v, $kv, x86_64: installed"
				else
					echo "$n/$v, $kv, x86_64: built"
				fi
			done
			((any)) || echo "$n/$v: added"
		done
		;;
	add)
		[[ -f $R/usr/src/$name-$ver/dkms.conf ]] || { echo "Error! Could not find module source directory" >&2; exit 2; }
		[[ -d $db/$name/$ver ]] && { echo "Error! DKMS tree already contains: $name-$ver" >&2; exit 3; }
		mkdir -p "$db/$name/$ver"
		echo "Creating symlink /var/lib/dkms/$name/$ver/source -> /usr/src/$name-$ver"
		;;
	build)
		[[ -d $db/$name/$ver ]] || { echo "Error! not added" >&2; exit 3; }
		if [[ -n ${GB4_STUB_DKMS_BUILD_RC:-} ]]; then
			echo "Building module(s)... failed"
			exit "$GB4_STUB_DKMS_BUILD_RC"
		fi
		touch "$db/$name/$ver/$k.built"
		echo "Building module(s)... done."
		if [[ ${GB4_STUB_SB:-0} == 1 ]]; then
			echo "Signing key: /var/lib/dkms/mok.key"
			echo "Public certificate (MOK): /var/lib/dkms/mok.pub"
		fi
		;;
	install)
		[[ -e $db/$name/$ver/$k.built ]] || touch "$db/$name/$ver/$k.built"
		touch "$db/$name/$ver/$k.installed"
		echo "Installing /lib/modules/$k/updates/dkms/$name.ko.xz"
		;;
	remove)
		if ((all)); then
			rm -rf "${db:?}/$name/$ver"
		else
			rm -f "$db/$name/$ver/$k.installed" "$db/$name/$ver/$k.built"
		fi
		rmdir "$db/$name" 2>/dev/null || true
		echo "Module $name/$ver removed."
		;;
	generate_mok)
		mkdir -p "$R/var/lib/dkms"
		[[ -f $R/var/lib/dkms/mok.pub ]] || echo cert >"$R/var/lib/dkms/mok.pub"
		echo "Signing key: /var/lib/dkms/mok.key"
		echo "Public certificate (MOK): /var/lib/dkms/mok.pub"
		;;
	esac
}

case $cmd in
dkms) dkms_main "$@" ;;
modinfo)
	mod=${*: -1}
	if [[ " $* " == *" -n "* && $mod == snd_hda_scodec_max98390 ]]; then
		# GB4_STUB_KERNEL_AMP=1: the kernel ships its own amplifier driver.
		if [[ ${GB4_STUB_KERNEL_AMP:-0} == 1 ]]; then
			echo "/lib/modules/$kver/kernel/sound/hda/codecs/side-codecs/snd-hda-scodec-max98390.ko.xz"
		else
			echo "modinfo: ERROR: Module $mod not found." >&2
			exit 1
		fi
	elif [[ " $* " == *" -n "* ]]; then
		if compgen -G "$R/var/lib/dkms/galaxybook4-audio/*/$kver.installed" >/dev/null; then
			echo "/lib/modules/$kver/updates/dkms/max98390-galaxybook.ko.xz"
		else
			echo "modinfo: ERROR: Module max98390_galaxybook not found." >&2
			exit 1
		fi
	elif [[ " $* " == *" signer "* ]]; then
		echo "${GB4_STUB_SIGNER-}"
	fi
	;;
systemctl)
	# Drop the options that select the user manager.
	args=()
	while (($#)); do
		case $1 in
		--user | --quiet | -q) ;;
		-M) shift ;;
		*) args+=("$1") ;;
		esac
		shift
	done
	set -- "${args[@]}"
	case ${1:-} in
	is-enabled)
		if compgen -G "$R/etc/systemd/system/*.wants/$2" >/dev/null; then echo enabled; else
			echo disabled
			exit 1
		fi
		;;
	disable) rm -f "$R"/etc/systemd/system/*.wants/"$2" ;;
	enable)
		sed -n 's/^WantedBy=//p' "$R/etc/systemd/system/$2" | tr ' ' '\n' | while read -r t; do
			[[ -n $t ]] || continue
			mkdir -p "$R/etc/systemd/system/$t.wants"
			ln -sf "/etc/systemd/system/$2" "$R/etc/systemd/system/$t.wants/$2"
		done
		;;
	is-active) [[ " ${GB4_STUB_ACTIVE:-} " == *" $2 "* ]] || exit 3 ;;
	esac
	;;
modprobe)
	remove=0 conf=0 mods=()
	while (($#)); do
		case $1 in
		-r) remove=1 ;;
		-C) conf=1; shift ;;
		-a | -q | -b) ;;
		*) mods+=("$1") ;;
		esac
		shift
	done
	for m in "${mods[@]}"; do
		if ((remove)); then
			rm -rf "${R:?}/sys/module/$m"
		else
			if [[ " ${GB4_STUB_MODPROBE_FAIL:-} " == *" $m "* ]] && ((!conf)); then
				echo "modprobe: ERROR: could not insert '$m'" >&2
				exit 1
			fi
			mkdir -p "$R/sys/module/$m"
		fi
	done
	;;
rmmod)
	rm -rf "${R:?}/sys/module/$1"
	;;
rpm)
	case ${1:-} in
	-qf)
		p=${*: -1}
		if pkg=$(owned "$p"); then echo "$pkg"; else
			echo "file $p is not owned by any package"
			exit 1
		fi
		;;
	-q)
		p=${*: -1}
		pkg_installed "$p" || { echo "package $p is not installed"; exit 1; }
		;;
	esac
	;;
dpkg)
	[[ ${1:-} == -S ]] || exit 0
	pkg=$(owned "$2") || { echo "dpkg-query: no path found matching pattern $2" >&2; exit 1; }
	echo "$pkg: $2"
	;;
dpkg-query)
	p=${*: -1}
	if [[ $p == 'linux-image-*' ]]; then
		grep '^linux-image-' "$S/packages" 2>/dev/null | sed 's/$/ ii /' || true
	elif pkg_installed "$p"; then
		printf 'ii '
	else
		exit 1
	fi
	;;
pacman)
	case ${1:-} in
	-Qqo) owned "$2" || exit 1 ;;
	-Q)
		pkg_installed "$2" || exit 1
		echo "$2 ${GB4_STUB_PKGVER:-6.99.1-1}"
		;;
	-Si)
		[[ ${GB4_STUB_SYNCVER-6.99.1-1} == none ]] && { echo "error: package '$2' was not found" >&2; exit 1; }
		printf 'Repository      : core\nName            : %s\nVersion         : %s\n' "$2" "${GB4_STUB_SYNCVER:-6.99.1-1}"
		;;
	-S)
		for p in "$@"; do [[ $p == -* ]] || echo "$p" >>"$S/packages"; done
		;;
	esac
	;;
dnf | yum | apt-get | zypper)
	# GB4_STUB_PKG_FAIL=1: the package manager cannot install anything.
	[[ ${GB4_STUB_PKG_FAIL:-0} == 1 && " $* " == *" install "* ]] && { echo "E: Unable to locate package" >&2; exit 100; }
	for p in "$@"; do
		case $p in -* | install | update) ;; *) echo "$p" >>"$S/packages" ;; esac
	done
	;;
mokutil)
	case ${1:-} in
	--sb-state)
		if [[ ${GB4_STUB_SB:-0} == 1 ]]; then echo "SecureBoot enabled"; else echo "SecureBoot disabled"; fi
		;;
	--test-key)
		case ${GB4_STUB_MOK:-not} in
		enrolled) echo "$2 is already enrolled" ;;
		pending) echo "$2 is already in the enrollment request" ;;
		*) echo "$2 is not enrolled" ;;
		esac
		;;
	esac
	;;
lsinitrd | lsinitramfs | lsinitcpio)
	cat "$S/initramfs-listing" 2>/dev/null || true
	;;
pw-dump)
	cat "$S/pw-dump.json" 2>/dev/null || echo '[]'
	;;
journalctl)
	cat "$S/journal" 2>/dev/null || true
	;;
wireplumber)
	v=${GB4_STUB_WP:-0.5.18}
	printf 'wireplumber\nCompiled with libwireplumber %s\nLinked with libwireplumber %s\n' "$v" "$v"
	;;
selinuxenabled) exit 1 ;;
*) ;;
esac
exit 0
