#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Tests for install.sh, uninstall.sh and galaxybook4-audio-check.
#
# Every test runs the scripts against a fake system tree (GB4_ROOT) with
# stand-ins for the system commands (tests/stub.sh), so the tests need no
# root rights and never touch the machine they run on.
#
# Usage: tests/run-tests.sh [TEST-NAME...]

set -uo pipefail

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=$(cd "$TESTS_DIR/.." && pwd)
WORK=$(mktemp -d)
# GB4_TEST_KEEP=1 keeps the sandbox trees for inspection.
if [[ ${GB4_TEST_KEEP:-0} == 1 ]]; then
	echo "Sandbox: $WORK"
else
	trap 'rm -rf "$WORK"' EXIT
fi

STUB_CMDS=(dkms modinfo systemctl rpm dpkg dpkg-query pacman dnf yum apt-get
	zypper mokutil lsinitrd lsinitramfs lsinitcpio dracut update-initramfs
	mkinitcpio selinuxenabled restorecon udevadm modprobe rmmod runuser
	update-secureboot-policy pw-dump journalctl wireplumber)

KV=6.99.1-200.test.x86_64

# Without a controlling terminal the scripts cannot prompt, as in a
# non-interactive run.
SETSID=
command -v setsid >/dev/null && SETSID=setsid
PASS=0 FAIL=0
declare -a FAILED=()

# --- fixtures -----------------------------------------------------------

# A copy of the project with a placeholder module source and topology, so
# that the installer logic is tested independently of those components.
make_repo() {
	local repo=$WORK/repo
	[[ -d $repo ]] && { echo "$repo"; return; }
	mkdir -p "$repo"
	cp -a "$SRC/install.sh" "$SRC/uninstall.sh" "$SRC/lib" "$SRC/config" "$SRC/tools" "$repo/"
	echo 0.1.0 >"$repo/VERSION"
	mkdir -p "$repo/kernel" "$repo/topology"
	cat >"$repo/kernel/dkms.conf" <<'EOF'
PACKAGE_NAME="galaxybook4-audio"
PACKAGE_VERSION="@VERSION@"
BUILT_MODULE_NAME[0]="max98390-galaxybook"
DEST_MODULE_LOCATION[0]="/updates/dkms"
AUTOINSTALL="yes"
EOF
	echo 'obj-m += max98390-galaxybook.o' >"$repo/kernel/Kbuild"
	echo '/* placeholder */' >"$repo/kernel/max98390-galaxybook.c"
	printf 'TPLG test data\n' >"$repo/topology/sof-hda-generic-2ch-galaxybook4.tplg"
	(cd "$repo/topology" && sha256sum sof-hda-generic-2ch-galaxybook4.tplg >SHA256SUMS)
	echo "$repo"
}

# make_fw ROOT FILE MAJOR MINOR HOTFIX BUILD: a stand-in SOF firmware image
# with the version words 28 bytes after the "$AM1" marker.
make_fw() {
	local f=$1$2 w
	shift 2
	mkdir -p "${f%/*}"
	{
		printf 'header'
		# shellcheck disable=SC2016 # a literal marker
		printf '%s' '$AM1'
		head -c 24 /dev/zero
		for w in "$@"; do
			printf '%b' "\\x$(printf %02x $((w & 255)))\\x$(printf %02x $((w >> 8)))"
		done
		head -c 64 /dev/zero
	} >"$f"
}

# make_root NAME [os-release-ID]: a fake Galaxy Book4 Ultra.
make_root() {
	local root=$WORK/$1 id=${2:-fedora} d stubs
	rm -rf "$root"
	mkdir -p "$root"
	d=$root/sys/class/dmi/id
	mkdir -p "$d"
	echo "SAMSUNG ELECTRONICS CO., LTD." >"$d/sys_vendor"
	echo 960XGL >"$d/product_name"
	echo NP960XGL-TEST1 >"$d/board_name"
	echo "Galaxy Book4 Ultra" >"$d/product_family"
	d=$root/sys/bus/pci/devices/0000:00:1f.3
	mkdir -p "$d"
	echo 0x8086 >"$d/vendor"
	echo 0x7e28 >"$d/device"
	echo 0x144d >"$d/subsystem_vendor"
	echo 0xc1d8 >"$d/subsystem_device"
	mkdir -p "$root/sys/bus/acpi/devices/MAX98390:00"
	mkdir -p "$root/proc/asound/card0"
	printf 'Codec: Realtek ALC298\nAddress: 0\nVendor Id: 0x10ec0298\nSubsystem Id: 0x144dc1d8\n' \
		>"$root/proc/asound/card0/codec#0"
	printf ' 0 [sofhdadsp      ]: sof-hda-dsp - sof-hda-dsp\n' >"$root/proc/asound/cards"
	mkdir -p "$root/lib/modules/$KV/build" "$root/etc/modprobe.d" "$root/etc/systemd/system"
	touch "$root/lib/modules/$KV/build/Makefile"
	make_fw "$root" /lib/firmware/intel/sof-ipc4/mtl/sof-mtl.ri 2 14 1 1
	case $id in
	fedora) printf 'NAME="Fedora Linux"\nID=fedora\nVERSION_ID=44\nPRETTY_NAME="Fedora Linux 44"\n' ;;
	debian) printf 'ID=debian\nVERSION_ID="13"\nPRETTY_NAME="Debian GNU/Linux 13 (trixie)"\n' ;;
	ubuntu) printf 'ID=ubuntu\nID_LIKE=debian\nVERSION_ID="24.04"\nPRETTY_NAME="Ubuntu 24.04 LTS"\n' ;;
	mint) printf 'ID=linuxmint\nID_LIKE="ubuntu debian"\nPRETTY_NAME="Linux Mint 22"\n' ;;
	arch) printf 'ID=arch\nPRETTY_NAME="Arch Linux"\n' ;;
	endeavouros) printf 'ID=endeavouros\nID_LIKE=arch\nPRETTY_NAME="EndeavourOS"\n' ;;
	opensuse) printf 'ID="opensuse-tumbleweed"\nID_LIKE="opensuse suse"\nPRETTY_NAME="openSUSE Tumbleweed"\n' ;;
	nobara) printf 'ID=nobara\nID_LIKE="rhel centos fedora"\nPRETTY_NAME="Nobara Linux 42"\n' ;;
	gentoo) printf 'ID=gentoo\nPRETTY_NAME="Gentoo Linux"\n' ;;
	esac >"$root/etc/os-release"
	mkdir -p "$root/.stub"
	# The build dependencies are installed unless a test says otherwise.
	printf '%s\n' dkms "kernel-devel-$KV" make gcc "linux-headers-$KV" linux-headers \
		"kernel-default-devel" mokutil openssl >"$root/.stub/packages"
	stubs=$root/.stub/bin
	mkdir -p "$stubs"
	for d in "${STUB_CMDS[@]}"; do
		ln -s "$TESTS_DIR/stub.sh" "$stubs/$d"
	done
	echo "$root"
}

# gb4 ROOT SCRIPT ARGS...: run a project script in the sandbox ROOT.
gb4() {
	local root=$1 script=$2
	shift 2
	$SETSID env GB4_ROOT="$root" GB4_STUB_DIR="$root/.stub/bin" GB4_STUB_LOG="$root/.stub/log" \
		GB4_KVER="${KV_T:-$KV}" GB4_ASSUME_YES=1 GB4_USER_HOME="${GB4_USER_HOME:-/home/tester}" \
		SUDO_USER="${SUDO_USER_T:-tester}" \
		bash "$(make_repo)/$script" "$@" </dev/null
}

# Snapshot of ROOT except the stub state: type, mode, name, link target
# and content hash of every entry.
snapshot() {
	(
		cd "$1" || exit 1
		find . \( -path ./.stub -o -path './out*' -o -path ./diff \) -prune -o -printf '%y %m %p -> %l\n' | LC_ALL=C sort
		find . \( -path ./.stub -o -path './out*' -o -path ./diff \) -prune -o -type f -print0 |
			LC_ALL=C sort -z | xargs -0 -r sha256sum --
	)
}

# Earlier community workaround files, as found on such machines.
add_previous_workarounds() {
	local root=$1
	mkdir -p "$root/etc/modules-load.d" "$root/usr/local/sbin" "$root/usr/src/max98390-hda-1.0/src" \
		"$root/etc/systemd/system/multi-user.target.wants" "$root/etc/systemd/system/sound.target.wants" \
		"$root/etc/systemd/system/suspend.target.wants" "$root/var/lib/dkms/max98390-hda/1.0"
	printf '# MAX98390 HDA speaker amplifier driver (Galaxy Book4)\nsnd-hda-scodec-max98390\nsnd-hda-scodec-max98390-i2c\n' \
		>"$root/etc/modules-load.d/max98390-hda.conf"
	echo 'options snd-hda-intel model=alc298-samsung-amp-v2-2-amps' >"$root/etc/modprobe.d/galaxybook-audio.conf"
	echo 'blacklist snd-hda-intel' >"$root/etc/modprobe.d/blacklist.conf"
	echo 'options snd slots=snd_soc_skl_hda_dsp' >"$root/etc/modprobe.d/sof.conf"
	# shellcheck disable=SC2016 # script text, not expanded here
	printf '#!/bin/bash\necho "max98390-hda $addr" > "$SYSFS/new_device"\n' >"$root/usr/local/sbin/max98390-hda-i2c-setup.sh"
	printf '#!/bin/bash\n# max98390-hda upstream check\n' >"$root/usr/local/sbin/max98390-hda-check-upstream.sh"
	printf '#!/bin/bash\n/usr/bin/hda-verb /dev/snd/hwC0D0 0x1a SET_PIN_WIDGET_CONTROL 0x5\n' \
		>"$root/usr/local/sbin/realtek-alc298-audio-init.sh"
	cp "$root/usr/local/sbin/realtek-alc298-audio-init.sh" "$root/usr/local/sbin/realtek-alc298-audio-init.sh.orig-sudo"
	chmod 0755 "$root"/usr/local/sbin/*
	printf '[Service]\nExecStart=/usr/local/sbin/max98390-hda-i2c-setup.sh start\n[Install]\nWantedBy=sound.target\n' \
		>"$root/etc/systemd/system/max98390-hda-i2c-setup.service"
	printf '[Service]\nExecStart=/usr/local/sbin/max98390-hda-check-upstream.sh\n[Install]\nWantedBy=multi-user.target\n' \
		>"$root/etc/systemd/system/max98390-hda-check-upstream.service"
	printf '[Service]\nExecStart=/usr/local/sbin/realtek-alc298-audio-init.sh\n[Install]\nWantedBy=multi-user.target\n' \
		>"$root/etc/systemd/system/galaxybook-audio.service"
	printf '[Service]\nExecStart=/usr/local/sbin/realtek-alc298-audio-init.sh\n[Install]\nWantedBy=suspend.target\n' \
		>"$root/etc/systemd/system/galaxybook-audio-resume.service"
	ln -s /etc/systemd/system/max98390-hda-i2c-setup.service "$root/etc/systemd/system/sound.target.wants/"
	ln -s /etc/systemd/system/max98390-hda-check-upstream.service "$root/etc/systemd/system/multi-user.target.wants/"
	ln -s /etc/systemd/system/galaxybook-audio.service "$root/etc/systemd/system/multi-user.target.wants/"
	ln -s /etc/systemd/system/galaxybook-audio-resume.service "$root/etc/systemd/system/suspend.target.wants/"
	printf 'PACKAGE_NAME="max98390-hda"\nPACKAGE_VERSION="1.0"\n' >"$root/usr/src/max98390-hda-1.0/dkms.conf"
	echo '/* old driver */' >"$root/usr/src/max98390-hda-1.0/src/max98390_hda.c"
	touch "$root/var/lib/dkms/max98390-hda/1.0/$KV.installed"
}

# --- assertions ---------------------------------------------------------

CUR=
fail() {
	echo "    FAIL [$CUR]: $*"
	return 1
}
assert_file() { [[ -f $1 ]] || fail "expected file ${1#"$WORK"/}"; }
assert_no_file() { [[ ! -e $1 && ! -L $1 ]] || fail "expected no ${1#"$WORK"/}"; }
assert_grep() { grep -Eq -- "$1" "$2" || fail "expected /$1/ in ${2#"$WORK"/}"; }
assert_no_grep() { ! grep -Eq -- "$1" "$2" || fail "unexpected /$1/ in ${2#"$WORK"/}"; }
assert_eq() { [[ $1 == "$2" ]] || fail "expected '$2', got '$1'${3:+ ($3)}"; }

# --- tests --------------------------------------------------------------

t_shellcheck() {
	command -v shellcheck >/dev/null || { echo "    (shellcheck not installed, skipped)"; return 0; }
	(cd "$SRC" && shellcheck -x -s bash install.sh uninstall.sh lib/*.sh \
		tools/galaxybook4-audio-check tests/run-tests.sh tests/stub.sh tests/run-in-containers.sh)
}

t_hardware_gate() {
	local root rc
	root=$(make_root hw)
	echo 950XGL >"$root/sys/class/dmi/id/product_name"
	gb4 "$root" install.sh >"$root/out" 2>&1
	rc=$?
	assert_eq "$rc" 3 "exit code on wrong product" || return 1
	assert_grep 'product name is .950XGL' "$root/out" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_file "$root/var/lib/galaxybook4-audio/manifest" || return 1

	gb4 "$root" install.sh --force >"$root/out" 2>&1
	rc=$?
	assert_eq "$rc" 0 "exit code with --force" || return 1
	assert_grep 'force given' "$root/out" || return 1

	root=$(make_root hw2)
	rm -rf "$root/sys/bus/pci/devices/0000:00:1f.3"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 3 "exit code without the audio controller" || return 1

	root=$(make_root hw3)
	sed -i 's/0x144dc1d8/0x144dc1ca/' "$root/proc/asound/card0/codec#0"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 3 "exit code with another codec subsystem" || return 1

	# No sound card up: fall back to the PCI subsystem.
	root=$(make_root hw4)
	rm -rf "$root/proc/asound/card0"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 0 "exit code with no card but matching PCI subsystem" || return 1
	echo 0xc1ca >"$root/sys/bus/pci/devices/0000:00:1f.3/subsystem_device"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 3 "exit code with no card and another PCI subsystem" || return 1

	# The SOF card is down, but another GPU's HDMI audio card is up: its
	# codec does not count, the PCI subsystem decides.
	root=$(make_root hw6)
	rm -rf "$root/proc/asound/card0"
	mkdir -p "$root/proc/asound/card1" "$root/sys/devices/pci0000:00/0000:01:00.1/sound/card1" \
		"$root/sys/class/sound/card1"
	printf 'Codec: Nvidia GPU 97 HDMI/DP\nVendor Id: 0x10de0097\nSubsystem Id: 0x144dc1d8\n' \
		>"$root/proc/asound/card1/codec#0"
	ln -s "$root/sys/devices/pci0000:00/0000:01:00.1" "$root/sys/class/sound/card1/device"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 0 "exit code with only another GPU's sound card up" || { cat "$root/out"; return 1; }
	assert_grep 'checking the PCI subsystem instead' "$root/out" || return 1

	root=$(make_root hw5)
	rmdir "$root/sys/bus/acpi/devices/MAX98390:00"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 3 "exit code without the ACPI amplifier device" || return 1
}

t_install_and_idempotency() {
	local root s1 s2 log
	root=$(make_root idem)
	mkdir -p "$root/lib/modules/6.98.0-100.test.x86_64/build" "$root/lib/modules/6.97.0-nohdr/kernel"
	touch "$root/lib/modules/6.98.0-100.test.x86_64/build/Makefile"
	gb4 "$root" install.sh >"$root/out1" 2>&1 || { cat "$root/out1"; fail "first install failed"; return 1; }
	for f in lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg \
		etc/modprobe.d/galaxybook4-audio.conf \
		etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf \
		etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf \
		usr/local/sbin/galaxybook4-audio-check usr/src/galaxybook4-audio-0.1.0/dkms.conf \
		var/lib/galaxybook4-audio/manifest; do
		assert_file "$root/$f" || return 1
	done
	assert_grep '^PACKAGE_VERSION="0.1.0"$' "$root/usr/src/galaxybook4-audio-0.1.0/dkms.conf" || return 1
	[[ -x $root/usr/local/sbin/galaxybook4-audio-check ]] || fail "check tool not executable" || return 1
	log=$root/.stub/log
	assert_grep "^dkms add -m galaxybook4-audio -v 0.1.0" "$log" || return 1
	assert_grep "^dkms build -m galaxybook4-audio -v 0.1.0 -k $KV" "$log" || return 1
	assert_grep "^dkms install -m galaxybook4-audio -v 0.1.0 -k $KV" "$log" || return 1
	assert_grep $'^file\t/etc/modprobe.d/galaxybook4-audio.conf\t[0-9a-f]{64}$' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	assert_grep $'^dir\t/etc/pipewire$' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	assert_grep $'^dkms\tgalaxybook4-audio\t0.1.0$' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	assert_grep 'Reboot to start using' "$root/out1" || return 1
	assert_grep 'All build dependencies are installed' "$root/out1" || return 1
	# Another installed kernel with headers gets the module too.
	assert_grep "^dkms install -m galaxybook4-audio -v 0.1.0 -k 6.98.0-100.test.x86_64" "$log" || return 1
	assert_no_grep "^dkms .* -k 6.97.0-nohdr" "$log" || return 1
	assert_no_grep '^(dnf|yum|apt-get|pacman|zypper) ' "$log" || return 1

	s1=$(snapshot "$root")
	cp "$root/var/lib/galaxybook4-audio/manifest" "$WORK/idem-manifest"
	: >"$log"
	gb4 "$root" install.sh >"$root/out2" 2>&1 || { cat "$root/out2"; fail "second install failed"; return 1; }
	s2=$(snapshot "$root")
	# Only the new log file may differ.
	diff <(grep -v '/log/galaxybook4-audio/\|var/log/galaxybook4-audio$\|galaxybook4-audio/manifest' <<<"$s1") \
		<(grep -v '/log/galaxybook4-audio/\|var/log/galaxybook4-audio$\|galaxybook4-audio/manifest' <<<"$s2") >"$root/diff" ||
		{ cat "$root/diff"; fail "second run changed files"; return 1; }
	assert_no_grep '^dkms (add|build|install|remove)' "$log" || return 1
	assert_grep 'already installed for' "$root/out2" || return 1
	assert_no_file "$root/var/lib/galaxybook4-audio/backup" || return 1
	diff <(grep -v '^#' "$WORK/idem-manifest" | sort) \
		<(grep -v '^#' "$root/var/lib/galaxybook4-audio/manifest" | sort) >/dev/null || fail "manifest changed" || return 1
}

t_upgrade() {
	local root repo log
	root=$(make_root upg)
	repo=$(make_repo)
	# An older version installed by an earlier run.
	mkdir -p "$root/usr/src/galaxybook4-audio-0.0.9" "$root/var/lib/dkms/galaxybook4-audio/0.0.9"
	printf 'PACKAGE_NAME="galaxybook4-audio"\nPACKAGE_VERSION="0.0.9"\n' >"$root/usr/src/galaxybook4-audio-0.0.9/dkms.conf"
	touch "$root/var/lib/dkms/galaxybook4-audio/0.0.9/$KV.installed"
	mkdir -p "$root/var/lib/galaxybook4-audio" "$root/etc/obsolete"
	echo old >"$root/etc/obsolete/old.conf"
	printf 'version\t0.0.9\nfile\t/etc/obsolete/old.conf\t%s\n' "$(sha256sum "$root/etc/obsolete/old.conf" | cut -d' ' -f1)" \
		>"$root/var/lib/galaxybook4-audio/manifest"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "upgrade failed"; return 1; }
	log=$root/.stub/log
	assert_grep '^dkms remove galaxybook4-audio/0.0.9 --all' "$log" || return 1
	assert_no_file "$root/usr/src/galaxybook4-audio-0.0.9" || return 1
	assert_no_file "$root/etc/obsolete/old.conf" || return 1
	assert_grep 'Installed version: 0.0.9' "$root/out" || return 1

	# Same version, changed module source: rebuilt.
	echo '/* changed */' >>"$repo/kernel/max98390-galaxybook.c"
	: >"$log"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "rebuild failed"; return 1; }
	restore_placeholder "$repo"
	assert_grep '^dkms remove galaxybook4-audio/0.1.0 --all' "$log" || return 1
	assert_grep '^dkms build -m galaxybook4-audio -v 0.1.0' "$log" || return 1
}

restore_placeholder() {
	echo '/* placeholder */' >"$1/kernel/max98390-galaxybook.c"
}

t_conflicts() {
	local root bdir log
	root=$(make_root conf)
	add_previous_workarounds "$root"
	# A file with a known name but other content, and one owned by a package.
	echo 'options snd-hda-intel model=auto power_save=0' >"$root/etc/modprobe.d/galaxybook-audio.conf"
	mkdir -p "$root/usr/local/bin"
	echo "/usr/local/sbin/realtek-alc298-audio-init.sh.orig-sudo some-package" >"$root/.stub/owned"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	log=$root/.stub/log
	for f in etc/modules-load.d/max98390-hda.conf usr/local/sbin/max98390-hda-i2c-setup.sh \
		usr/local/sbin/max98390-hda-check-upstream.sh usr/local/sbin/realtek-alc298-audio-init.sh \
		etc/systemd/system/max98390-hda-i2c-setup.service etc/systemd/system/galaxybook-audio.service \
		etc/systemd/system/galaxybook-audio-resume.service etc/systemd/system/max98390-hda-check-upstream.service \
		etc/systemd/system/sound.target.wants/max98390-hda-i2c-setup.service \
		etc/systemd/system/suspend.target.wants/galaxybook-audio-resume.service \
		usr/src/max98390-hda-1.0; do
		assert_no_file "$root/$f" || return 1
	done
	# Unrecognised content and package-owned files stay.
	assert_file "$root/etc/modprobe.d/galaxybook-audio.conf" || return 1
	assert_file "$root/usr/local/sbin/realtek-alc298-audio-init.sh.orig-sudo" || return 1
	assert_file "$root/etc/modprobe.d/blacklist.conf" || return 1
	assert_file "$root/etc/modprobe.d/sof.conf" || return 1
	assert_grep 'galaxybook-audio.conf: content not recognised' "$root/out" || return 1
	assert_grep 'belongs to the package some-package' "$root/out" || return 1
	assert_grep 'blacklist.conf:1: blacklist snd-hda-intel' "$root/out" || return 1
	assert_grep 'sof.conf:1: options snd slots=' "$root/out" || return 1
	assert_grep 'galaxybook-audio.conf:1: options snd-hda-intel model=auto' "$root/out" || return 1
	assert_grep '^systemctl disable galaxybook-audio.service' "$log" || return 1
	assert_grep '^dkms remove max98390-hda/1.0 --all' "$log" || return 1
	# Units are disabled before their files are removed.
	bdir=$(ls -d "$root"/var/lib/galaxybook4-audio/backup/*)
	assert_file "$bdir/index" || return 1
	assert_grep $'^unit\tprevious\tgalaxybook-audio.service\tenabled' "$bdir/index" || return 1
	assert_grep $'^unit\tprevious\tgalaxybook-audio-resume.service\tenabled' "$bdir/index" || return 1
	assert_grep $'^dkms\tprevious\tmax98390-hda\t1.0' "$bdir/index" || return 1
	assert_file "$bdir/files/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_file "$bdir/dkms/max98390-hda-1.0/dkms.conf" || return 1
	assert_grep $'^backup\t/var/lib/galaxybook4-audio/backup/' "$root/var/lib/galaxybook4-audio/manifest" || return 1
}

t_user_overrides() {
	local root
	root=$(make_root user)
	mkdir -p "$root/home/tester/.config/pipewire/pipewire.conf.d" "$root/home/tester/.config/wireplumber/wireplumber.conf.d"
	printf 'context.properties = {\n  default.clock.rate = 44100\n  # default.clock.quantum = 1024\n}\n' \
		>"$root/home/tester/.config/pipewire/pipewire.conf.d/10-rates.conf"
	printf 'monitor.alsa.rules = [ { matches = [ { node.name = "~alsa_output.*" } ]\n actions = { update-props = { session.suspend-timeout-seconds = 0 } } } ]\n' \
		>"$root/home/tester/.config/wireplumber/wireplumber.conf.d/51-disable-suspend.conf"
	local before
	before=$(snapshot "$root/home")
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'home directory of tester' "$root/out" || return 1
	assert_grep '10-rates.conf:2: default.clock.rate = 44100' "$root/out" || return 1
	assert_grep '51-disable-suspend.conf:2: .*session.suspend-timeout-seconds' "$root/out" || return 1
	assert_no_grep 'default.clock.quantum' "$root/out" || return 1
	assert_eq "$(snapshot "$root/home")" "$before" "home directory untouched" || return 1
	assert_grep 'install.sh --move-user-overrides' "$root/out" || return 1

	# WirePlumber 0.4 Lua files count too; --move-user-overrides moves the
	# files into the backup, and uninstall.sh puts them back.
	mkdir -p "$root/home/tester/.config/wireplumber/main.lua.d"
	printf -- '-- ["audio.rate"] = 96000,\nrule = { apply_properties = { ["audio.rate"] = 44100 } }\n' \
		>"$root/home/tester/.config/wireplumber/main.lua.d/51-rate.lua"
	echo '# no rates here' >"$root/home/tester/.config/pipewire/pipewire.conf.d/20-other.conf"
	before=$(snapshot "$root/home")
	gb4 "$root" install.sh --move-user-overrides >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep '51-rate.lua:2: rule' "$root/out" || return 1
	assert_no_grep '51-rate.lua:1:' "$root/out" || return 1
	assert_no_file "$root/home/tester/.config/pipewire/pipewire.conf.d/10-rates.conf" || return 1
	assert_no_file "$root/home/tester/.config/wireplumber/wireplumber.conf.d/51-disable-suspend.conf" || return 1
	assert_no_file "$root/home/tester/.config/wireplumber/main.lua.d/51-rate.lua" || return 1
	assert_file "$root/home/tester/.config/pipewire/pipewire.conf.d/20-other.conf" || return 1
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_eq "$(snapshot "$root/home")" "$before" "home directory after uninstall" || return 1
}

t_dry_run() {
	local root before
	root=$(make_root dry)
	add_previous_workarounds "$root"
	before=$(snapshot "$root")
	gb4 "$root" install.sh --dry-run >"$root/out" 2>&1 || { cat "$root/out"; fail "dry run failed"; return 1; }
	assert_eq "$(snapshot "$root")" "$before" "dry run changed files" || return 1
	assert_grep '\[dry-run\] dkms remove max98390-hda/1.0 --all' "$root/out" || return 1
	assert_grep '\[dry-run\] install /etc/modprobe.d/galaxybook4-audio.conf' "$root/out" || return 1
	assert_no_grep '^dkms (add|build|install|remove)|^systemctl (disable|enable)' "$root/.stub/log" || return 1
}

t_uninstall_restore() {
	local root before_prev log
	root=$(make_root uninst)
	add_previous_workarounds "$root"
	before_prev=$(snapshot "$root/etc")
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }

	# Uninstall without --restore-previous keeps the backup.
	cp -a "$root" "$WORK/uninst-copy"
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	log=$root/.stub/log
	assert_grep '^dkms remove galaxybook4-audio/0.1.0 --all' "$log" || return 1
	for f in etc/modprobe.d/galaxybook4-audio.conf etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf \
		lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg \
		usr/local/sbin/galaxybook4-audio-check usr/src/galaxybook4-audio-0.1.0 \
		etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf etc/wireplumber lib/firmware/updates; do
		assert_no_file "$root/$f" || return 1
	done
	assert_no_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_grep 'not restored are kept in' "$root/out" || return 1
	assert_no_grep $'^(file|dkms|dir)\t' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	ls -d "$root"/var/lib/galaxybook4-audio/backup/* >/dev/null 2>&1 || fail "backup removed" || return 1
	# A second run with --restore-previous still finds the backup.
	gb4 "$root" uninstall.sh --restore-previous >"$root/out" 2>&1 || { cat "$root/out"; fail "second uninstall failed"; return 1; }
	assert_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_no_file "$root/var/lib/galaxybook4-audio" || return 1

	# With --restore-previous everything comes back.
	root=$WORK/uninst-copy
	: >"$root/.stub/log"
	gb4 "$root" uninstall.sh --restore-previous >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall --restore-previous failed"; return 1; }
	log=$root/.stub/log
	assert_eq "$(snapshot "$root/etc")" "$before_prev" "/etc after restore" || {
		diff <(echo "$before_prev") <(snapshot "$root/etc")
		return 1
	}
	assert_file "$root/usr/local/sbin/realtek-alc298-audio-init.sh" || return 1
	[[ -x $root/usr/local/sbin/max98390-hda-i2c-setup.sh ]] || fail "restored script lost its mode" || return 1
	assert_file "$root/usr/src/max98390-hda-1.0/dkms.conf" || return 1
	assert_grep '^dkms add -m max98390-hda -v 1.0' "$log" || return 1
	assert_grep '^dkms install -m max98390-hda -v 1.0' "$log" || return 1
	assert_grep '^systemctl enable galaxybook-audio.service' "$log" || return 1
	assert_no_file "$root/var/lib/galaxybook4-audio" || return 1
}

t_uninstall_without_manifest() {
	local root
	root=$(make_root nomani)
	gb4 "$root" install.sh >/dev/null 2>&1 || { fail "install failed"; return 1; }
	rm -f "$root/var/lib/galaxybook4-audio/manifest"
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_grep 'No installation manifest' "$root/out" || return 1
	assert_grep 'logs of galaxybook4-audio are kept in /var/log/galaxybook4-audio' "$root/out" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_file "$root/usr/src/galaxybook4-audio-0.1.0" || return 1
}

t_modified_file_kept() {
	local root
	root=$(make_root modif)
	gb4 "$root" install.sh >/dev/null 2>&1 || { fail "install failed"; return 1; }
	echo '# my change' >>"$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf"
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_grep 'was changed after installation; a copy is kept' "$root/out" || return 1
	assert_no_file "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_grep '# my change' "$(ls -d "$root"/var/lib/galaxybook4-audio/backup/*)/files/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf" || return 1
}

t_secure_boot() {
	local root rc
	root=$(make_root sb)
	GB4_STUB_SB=1 GB4_STUB_SIGNER="DKMS module signing key" GB4_STUB_MOK=not \
		gb4 "$root" install.sh >"$root/out" 2>&1
	rc=$?
	assert_eq "$rc" 5 "exit code when the key cannot be enrolled without a terminal" || { cat "$root/out"; return 1; }
	assert_grep 'Secure Boot: enabled' "$root/out" || return 1
	assert_grep 'DKMS signing certificate: /var/lib/dkms/mok.pub' "$root/out" || return 1
	assert_grep 'mokutil --import /var/lib/dkms/mok.pub' "$root/out" || return 1
	assert_grep '^dkms generate_mok' "$root/.stub/log" || return 1

	GB4_STUB_SB=1 GB4_STUB_SIGNER="DKMS module signing key" GB4_STUB_MOK=enrolled \
		gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 0 "exit code with the key enrolled" || return 1
	assert_grep 'signing key is enrolled' "$root/out" || return 1

	GB4_STUB_SB=1 GB4_STUB_SIGNER="" GB4_STUB_MOK=enrolled \
		gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 5 "exit code with an unsigned module" || return 1
	assert_grep 'is not signed' "$root/out" || return 1

	# A framework.conf with another certificate wins over the default.
	mkdir -p "$root/etc/dkms"
	echo 'mok_certificate="/root/mok/custom.der"' >"$root/etc/dkms/framework.conf"
	(
		# shellcheck source=lib/common.sh
		. "$SRC/lib/common.sh"
		# shellcheck source=lib/secureboot.sh
		. "$SRC/lib/secureboot.sh"
		# shellcheck disable=SC2034 # used by the sourced functions
		R=$root OS_ID=fedora
		find_mok_cert ""
		[[ $MOK_CERT == /root/mok/custom.der ]] || { echo "    FAIL: got $MOK_CERT"; exit 1; }
		find_mok_cert "Public certificate (MOK): /var/lib/shim-signed/mok/MOK.der"
		[[ $MOK_CERT == /var/lib/shim-signed/mok/MOK.der ]] || { echo "    FAIL: got $MOK_CERT"; exit 1; }
	) || return 1
}

t_initramfs() {
	local root
	root=$(make_root initrd)
	add_previous_workarounds "$root"
	mkdir -p "$root/boot"
	touch -d '2001-01-01' "$root/boot/initramfs-$KV.img"
	printf 'etc/modules-load.d/max98390-hda.conf\nusr/lib/modules/%s/extra/snd-hda-scodec-max98390.ko.xz\n' "$KV" \
		>"$root/.stub/initramfs-listing"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep '^dracut --regenerate-all --force' "$root/.stub/log" || return 1

	root=$(make_root initrd2)
	mkdir -p "$root/boot"
	touch -d '2001-01-01' "$root/boot/initramfs-$KV.img"
	printf 'usr/lib/modules/%s/kernel/fs/btrfs/btrfs.ko.xz\n' "$KV" >"$root/.stub/initramfs-listing"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { fail "install failed"; return 1; }
	assert_no_grep '^dracut' "$root/.stub/log" || return 1
	assert_grep 'initramfs is up to date' "$root/out" || return 1

	root=$(make_root initrd3 debian)
	rm "$root/.stub/bin/dracut"
	mkdir -p "$root/boot"
	touch -d '2001-01-01' "$root/boot/initrd.img-$KV"
	printf 'etc/modprobe.d/galaxybook4-audio.conf\nusr/lib/modules/x/kernel/sound/soc/sof/snd-sof.ko\n' >"$root/.stub/initramfs-listing"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep '^update-initramfs -u -k all' "$root/.stub/log" || return 1

	root=$(make_root initrd4 arch)
	mkdir -p "$root/boot" "$root/usr/lib/modules/$KV"
	echo linux-zen >"$root/usr/lib/modules/$KV/pkgbase"
	touch -d '2001-01-01' "$root/boot/initramfs-linux-zen.img"
	printf 'etc/modules-load.d/max98390-hda.conf\n' >"$root/.stub/initramfs-listing"
	echo linux-zen-headers >>"$root/.stub/packages"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep '^mkinitcpio -P' "$root/.stub/log" || return 1

	# No image where it is looked for (for example a unified kernel image):
	# say so, do not rebuild every image on a guess.
	root=$(make_root initrd5)
	add_previous_workarounds "$root"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_no_grep '^dracut' "$root/.stub/log" || return 1
	assert_grep 'initramfs of .* was not found' "$root/out" || return 1
	assert_grep 'dracut --regenerate-all --force' "$root/out" || return 1

	# The layout of systemd's kernel-install; the kernel's own
	# snd-hda-scodec-max98390 is not taken for the earlier workaround.
	root=$(make_root initrd6)
	echo 0123456789abcdef0123456789abcdef >"$root/etc/machine-id"
	mkdir -p "$root/efi/0123456789abcdef0123456789abcdef/$KV"
	touch -d '2001-01-01' "$root/efi/0123456789abcdef0123456789abcdef/$KV/initrd"
	printf 'usr/lib/modules/%s/kernel/sound/hda/codecs/side-codecs/snd-hda-scodec-max98390.ko.xz\n' "$KV" \
		>"$root/.stub/initramfs-listing"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep "^lsinitrd $root/efi/0123456789abcdef0123456789abcdef/$KV/initrd" "$root/.stub/log" || return 1
	assert_no_grep '^dracut' "$root/.stub/log" || return 1
}

# The packages the installer asks for on each distribution family.
t_distro_packages() {
	local root id expect out
	while IFS='|' read -r id expect; do
		KV_T=
		[[ $id == opensuse ]] && KV_T=6.17.1-1-default
		root=$(make_root "pkg-$id" "$id")
		: >"$root/.stub/packages"
		if [[ $id == arch || $id == endeavouros ]]; then
			mkdir -p "$root/usr/lib/modules/$KV/kernel"
			echo linux-lts >"$root/usr/lib/modules/$KV/pkgbase"
			echo linux-lts >"$root/.stub/packages"
		fi
		[[ $id == ubuntu || $id == mint ]] && echo 'linux-image-generic-hwe-24.04' >"$root/.stub/packages"
		[[ $id == debian ]] && echo 'linux-image-amd64' >"$root/.stub/packages"
		out=$(gb4 "$root" install.sh --dry-run 2>&1)
		grep -Fq -- "$expect" <<<"$out" || {
			echo "$out" | grep -E 'Command:|family' | sed 's/^/      /'
			fail "$id: expected '$expect'"
			return 1
		}
	done <<EOF
fedora|Command: dnf install -y dkms kernel-devel-$KV make gcc
nobara|Command: dnf install -y dkms kernel-devel-$KV make gcc
debian|Command: apt-get install -y dkms linux-headers-$KV linux-headers-amd64
ubuntu|Command: apt-get install -y dkms linux-headers-$KV linux-headers-generic-hwe-24.04
mint|Command: apt-get install -y dkms linux-headers-$KV linux-headers-generic-hwe-24.04
arch|Command: pacman -S --needed --noconfirm dkms linux-lts-headers
endeavouros|Command: pacman -S --needed --noconfirm dkms linux-lts-headers
opensuse|Command: zypper --non-interactive install dkms kernel-default-devel
EOF
	KV_T=

	# Fedora debug kernels have their own headers package.
	KV_T=6.17.1-300.fc44.x86_64+debug
	root=$(make_root pkg-debug fedora)
	: >"$root/.stub/packages"
	out=$(gb4 "$root" install.sh --dry-run 2>&1)
	KV_T=
	grep -Fq 'Command: dnf install -y dkms kernel-debug-devel-6.17.1-300.fc44.x86_64 make gcc' <<<"$out" ||
		{ echo "$out" | grep -E 'Command:'; fail "debug kernel headers"; return 1; }

	# Arch: the database offers headers of another kernel version.
	root=$(make_root pkg-arch2 arch)
	mkdir -p "$root/usr/lib/modules/$KV/kernel"
	echo linux >"$root/.stub/packages"
	out=$(GB4_STUB_SYNCVER=7.0.1.arch1-1 gb4 "$root" install.sh 2>&1)
	assert_eq "$?" 4 "exit code with mismatching Arch headers" || return 1
	grep -q 'sudo pacman -Syu' <<<"$out" || { echo "$out"; fail "no pacman -Syu advice"; return 1; }
	grep -q '^pacman -S ' "$root/.stub/log" && { fail "pacman -S ran anyway"; return 1; }
	# Arch: the running kernel was updated and its modules are gone.
	rm -rf "$root/usr/lib/modules/$KV/kernel"
	out=$(gb4 "$root" install.sh 2>&1)
	grep -q 'is no longer installed' <<<"$out" || { echo "$out"; fail "no reboot advice"; return 1; }

	# The package manager cannot install the headers: say what to do.
	root=$(make_root pkg-fail debian)
	: >"$root/.stub/packages"
	out=$(GB4_STUB_PKG_FAIL=1 gb4 "$root" install.sh 2>&1)
	assert_eq "$?" 4 "exit code when the headers cannot be installed" || return 1
	grep -q 'sudo apt update && sudo apt full-upgrade' <<<"$out" || { echo "$out"; fail "no apt advice"; return 1; }

	# Unknown distribution without DKMS: explain and stop.
	root=$(make_root pkg-gentoo gentoo)
	rm "$root/.stub/bin/dkms"
	out=$(gb4 "$root" install.sh 2>&1)
	assert_eq "$?" 4 "exit code on an unknown distribution without dkms" || return 1
	grep -q 'Unknown distribution' <<<"$out" || fail "no explanation for unknown distribution" || return 1
	# Unknown distribution with DKMS and headers: proceed.
	root=$(make_root pkg-gentoo2 gentoo)
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "unknown distro with dkms failed"; return 1; }
}

t_image_based() {
	local root
	root=$(make_root ostree)
	mkdir -p "$root/run"
	touch "$root/run/ostree-booted"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 4 "exit code on an image-based system" || return 1
}

t_topology_checksum() {
	local root repo
	root=$(make_root tsum)
	repo=$(make_repo)
	cp "$repo/topology/SHA256SUMS" "$WORK/sums.bak"
	echo "0000000000000000000000000000000000000000000000000000000000000000  sof-hda-generic-2ch-galaxybook4.tplg" \
		>"$repo/topology/SHA256SUMS"
	gb4 "$root" install.sh >"$root/out" 2>&1
	local rc=$?
	cp "$WORK/sums.bak" "$repo/topology/SHA256SUMS"
	assert_eq "$rc" 1 "exit code with a wrong topology checksum" || return 1
	assert_grep 'does not match topology/SHA256SUMS' "$root/out" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
}

# An installation that stops before the new driver is in place leaves the
# earlier workarounds alone; one that stops after removing them still
# leaves a manifest, so that the backup can be restored, and says how.
t_partial_install() {
	local root
	root=$(make_root partial)
	add_previous_workarounds "$root"
	# modinfo finds no module after "dkms install": the run stops there.
	rm "$root/.stub/bin/modinfo"
	printf '#!/bin/sh\nexit 1\n' >"$root/.stub/bin/modinfo"
	chmod +x "$root/.stub/bin/modinfo"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 1 "exit code when the module is not found" || return 1
	assert_grep 'stopped part way' "$root/out" || return 1
	assert_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_file "$root/etc/systemd/system/galaxybook-audio.service" || return 1
	assert_file "$root/usr/src/max98390-hda-1.0/dkms.conf" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_grep 'go back to the earlier setup' "$root/out" || return 1
	assert_grep $'^dkms\tgalaxybook4-audio\t0.1.0$' "$root/var/lib/galaxybook4-audio/manifest" || return 1

	# A failure after the earlier workarounds were removed.
	root=$(make_root partial2)
	add_previous_workarounds "$root"
	mkdir -p "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf"
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 1 "exit code when a file cannot be installed" || return 1
	assert_grep 'stopped part way' "$root/out" || return 1
	assert_grep 'go back to the earlier setup' "$root/out" || return 1
	assert_grep '  sudo .*/uninstall.sh --restore-previous' "$root/out" || return 1
	assert_no_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_grep $'^backup\t/var/lib/galaxybook4-audio/backup/' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	assert_grep $'^file\t/etc/modprobe.d/galaxybook4-audio.conf' "$root/var/lib/galaxybook4-audio/manifest" || return 1
	rmdir "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf"
	gb4 "$root" uninstall.sh --restore-previous >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_file "$root/lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg" || return 1
}

t_build_failure() {
	local root rc
	root=$(make_root bfail)
	GB4_STUB_DKMS_BUILD_RC=77 gb4 "$root" install.sh >"$root/out" 2>&1
	rc=$?
	assert_eq "$rc" 4 "exit code for an excluded kernel" || return 1
	assert_grep 'does not support kernel' "$root/out" || return 1
	# A failed build leaves the earlier workaround and the configuration alone.
	root=$(make_root bfail2)
	add_previous_workarounds "$root"
	GB4_STUB_DKMS_BUILD_RC=10 gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 1 "exit code for a build failure" || return 1
	assert_grep 'make.log' "$root/out" || return 1
	assert_file "$root/etc/modules-load.d/max98390-hda.conf" || return 1
	assert_file "$root/etc/systemd/system/galaxybook-audio.service" || return 1
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_grep '^(dkms remove max98390|systemctl disable)' "$root/.stub/log" || return 1
}

# A loaded SOF stack and the earlier amplifier workaround, for --reload.
make_loaded_stack() {
	local root=$1 pci=$1/sys/bus/pci/devices/0000:00:1f.3 m i2c=/sys/devices/i2c-2
	for m in snd_sof_pci_intel_mtl snd_sof_intel_hda_generic snd_sof_intel_hda_common snd_sof_intel_hda \
		snd_sof_pci snd_sof snd_sof_probes snd_sof_utils snd_soc_skl_hda_dsp snd_hda_codec_alc269 \
		snd_hda_scodec_max98390 snd_hda_scodec_max98390_i2c; do
		mkdir -p "$root/sys/module/$m"
	done
	cat >"$root/proc/modules" <<-'MODULES'
		snd_soc_skl_hda_dsp 16384 5 - Live 0x0
		snd_sof_probes 28672 0 - Live 0x0
		snd_sof_pci_intel_mtl 12288 0 - Live 0x0
		snd_sof_intel_hda_generic 69632 1 snd_sof_pci_intel_mtl, Live 0x0
		snd_sof_intel_hda_common 241664 2 snd_sof_pci_intel_mtl,snd_sof_intel_hda_generic, Live 0x0
		snd_sof_intel_hda 24576 2 snd_sof_intel_hda_generic,snd_sof_intel_hda_common, Live 0x0
		snd_sof_pci 24576 2 snd_sof_pci_intel_mtl,snd_sof_intel_hda_generic, Live 0x0
		snd_sof 466944 7 snd_sof_probes,snd_sof_pci_intel_mtl,snd_sof_intel_hda_generic,snd_sof_intel_hda_common,snd_sof_intel_hda,snd_sof_pci, Live 0x0
		snd_sof_utils 16384 1 snd_sof, Live 0x0
		snd_hda_codec_alc269 196608 1 - Live 0x0
		snd_hda_scodec_max98390_i2c 12288 0 - Live 0x0
		snd_hda_scodec_max98390 20480 1 snd_hda_scodec_max98390_i2c, Live 0x0
	MODULES
	mkdir -p "$pci/driver" "$pci/skl_hda_dsp_generic/driver" "$pci/ehdaudio0D0/driver" \
		"$root/sys/bus/hdaudio/devices/ehdaudio0D0"
	ln -s "$root/sys/module/snd_sof_pci_intel_mtl" "$pci/driver/module"
	ln -s "$root/sys/module/snd_soc_skl_hda_dsp" "$pci/skl_hda_dsp_generic/driver/module"
	ln -s "$root/sys/module/snd_hda_codec_alc269" "$pci/ehdaudio0D0/driver/module"
	mkdir -p "$root$i2c/i2c-MAX98390:00" "$root/sys/bus/i2c/devices"
	ln -s "$root$i2c/i2c-MAX98390:00" "$root/sys/bus/acpi/devices/MAX98390:00/physical_node"
	ln -s "$root$i2c" "$root/sys/bus/i2c/devices/i2c-2"
	for m in 2-0039 2-003c 2-003d; do
		mkdir -p "$root$i2c/$m"
		ln -s "$root$i2c/$m" "$root/sys/bus/i2c/devices/$m"
	done
}

t_reload() {
	local root log
	root=$(make_root rel)
	add_previous_workarounds "$root"
	make_loaded_stack "$root"
	GB4_CARD_TIMEOUT=1 GB4_STUB_ACTIVE="pipewire.socket pipewire.service wireplumber.service alsa-state.service" \
		gb4 "$root" install.sh --reload >"$root/out" 2>&1 || { cat "$root/out"; fail "install --reload failed"; return 1; }
	log=$root/.stub/log
	# Session stopped, SOF stack unloaded dependents first, old amplifier
	# clients deleted, new driver and SOF loaded, session started again.
	grep -E '^(systemctl|modprobe|rmmod)' "$log" | grep -v ' is-enabled ' >"$root/out.calls"
	diff - "$root/out.calls" <<-'CALLS' || { fail "unexpected reload sequence"; return 1; }
		systemctl disable max98390-hda-check-upstream.service
		systemctl disable galaxybook-audio.service
		systemctl disable galaxybook-audio-resume.service
		systemctl disable max98390-hda-i2c-setup.service
		systemctl daemon-reload
		systemctl --user -M tester@ show-environment
		systemctl --user -M tester@ is-active --quiet pipewire.socket
		systemctl --user -M tester@ is-active --quiet pipewire-pulse.socket
		systemctl --user -M tester@ is-active --quiet pipewire.service
		systemctl --user -M tester@ is-active --quiet pipewire-pulse.service
		systemctl --user -M tester@ is-active --quiet wireplumber.service
		systemctl --user -M tester@ stop pipewire.socket pipewire.service wireplumber.service
		systemctl is-active --quiet alsa-state.service
		systemctl stop alsa-state.service
		systemctl is-active --quiet alsa-restore.service
		modprobe -r snd_soc_skl_hda_dsp
		modprobe -r snd_sof_probes
		modprobe -r snd_sof_pci_intel_mtl
		modprobe -r snd_sof_intel_hda_generic
		modprobe -r snd_sof_intel_hda_common
		modprobe -r snd_sof_intel_hda
		modprobe -r snd_sof_pci
		modprobe -r snd_sof
		modprobe -r snd_hda_scodec_max98390_i2c
		modprobe -r snd_hda_scodec_max98390
		modprobe max98390_galaxybook
		modprobe snd_sof_pci_intel_mtl
		systemctl start alsa-state.service
		systemctl --user -M tester@ start pipewire.socket pipewire.service wireplumber.service
	CALLS
	assert_grep 'delete I2C client 2-0039' "$root/out" || return 1
	assert_grep 'delete I2C client 2-003d' "$root/out" || return 1
	assert_grep 'The sound card is up' "$root/out" || return 1
	assert_no_grep 'Reboot to start using' "$root/out" || return 1
}

t_reload_rollback() {
	local root log
	root=$(make_root relfail)
	make_loaded_stack "$root"
	GB4_CARD_TIMEOUT=1 GB4_STUB_MODPROBE_FAIL=snd_sof_pci_intel_mtl GB4_STUB_ACTIVE="pipewire.service" \
		gb4 "$root" install.sh --reload >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	log=$root/.stub/log
	assert_grep 'loading the audio stack again with the previous settings' "$root/out" || return 1
	assert_grep '^modprobe -C /[^ ]+ snd_sof_pci_intel_mtl' "$log" || return 1
	assert_grep '^systemctl --user -M tester@ start pipewire.service' "$log" || return 1
	assert_grep 'Reboot to switch to the new drivers' "$root/out" || return 1
}

t_reload_busy() {
	local root log
	root=$(make_root relbusy)
	make_loaded_stack "$root"
	mkdir -p "$root/proc/4242/fd"
	ln -s /dev/snd/pcmC0D0p "$root/proc/4242/fd/7"
	echo aplay >"$root/proc/4242/comm"
	GB4_CARD_TIMEOUT=1 GB4_STUB_ACTIVE="pipewire.service" \
		gb4 "$root" install.sh --reload >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	log=$root/.stub/log
	assert_grep '4242 \(aplay\)' "$root/out" || return 1
	assert_no_grep '^modprobe -r' "$log" || return 1
	assert_grep '^systemctl --user -M tester@ start pipewire.service' "$log" || return 1
}

# Fake sysfs of a working installation for the check tool.
make_live_root() {
	local root=$1 a i2c=/sys/devices/pci0000:00/0000:00:15.2/i2c_designware.2/i2c-2 n=0
	mkdir -p "$root/sys/module/max98390_galaxybook" "$root/sys/module/snd_sof/parameters" \
		"$root/sys/bus/i2c/devices" "$root/sys/bus/hdaudio/devices/ehdaudio0D0/power" \
		"$root/sys/class/devlink" "$root$i2c" "$root/proc/asound/card0/pcm0p/sub0" \
		"$root/proc/asound/card0/pcm0c" "$root/proc/asound/card0/pcm6c" "$root/proc/asound/card0/pcm3p" \
		"$root/proc/asound/card0/pcm4p" "$root/proc/asound/card0/pcm5p"
	echo 0.1.0 >"$root/sys/module/max98390_galaxybook/version"
	echo sof-hda-generic-2ch-galaxybook4.tplg >"$root/sys/module/snd_sof/parameters/tplg_filename"
	echo 0x10ec0298 >"$root/sys/bus/hdaudio/devices/ehdaudio0D0/vendor_id"
	echo suspended >"$root/sys/bus/hdaudio/devices/ehdaudio0D0/power/runtime_status"
	mkdir -p "$root/sys/bus/i2c/drivers/max98390-galaxybook"
	ln -s "$root/sys/module/max98390_galaxybook" "$root/sys/bus/i2c/drivers/max98390-galaxybook/module"
	for a in i2c-MAX98390:00 2-0039 2-003c 2-003d; do
		mkdir -p "$root$i2c/$a/power"
		echo suspended >"$root$i2c/$a/power/runtime_status"
		ln -s "$root/sys/bus/i2c/drivers/max98390-galaxybook" "$root$i2c/$a/driver"
		ln -s "$root$i2c/$a" "$root/sys/bus/i2c/devices/$a"
		mkdir -p "$root/sys/class/devlink/i2c:$a--hdaudio:ehdaudio0D0"
		echo available >"$root/sys/class/devlink/i2c:$a--hdaudio:ehdaudio0D0/status"
		n=$((n + 1))
	done
	ln -s "$root$i2c/i2c-MAX98390:00" "$root/sys/bus/acpi/devices/MAX98390:00/physical_node"
	echo 'id: HDA Analog (*)' >"$root/proc/asound/card0/pcm0p/info"
	echo closed >"$root/proc/asound/card0/pcm0p/sub0/hw_params"
	cat >"$root/.stub/journal" <<'EOF'
sof-audio-pci-intel-mtl 0000:00:1f.3: Booted firmware version: 2.14.1.1
sof-audio-pci-intel-mtl 0000:00:1f.3: loading topology: intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg
EOF
	cat >"$root/.stub/pw-dump.json" <<'EOF'
[ { "type": "PipeWire:Interface:Node", "info": { "props": {
    "media.class": "Audio/Sink",
    "alsa.components": "HDA:8086281d,80860101,00100000 HDA:10ec0298,144dc1d8,00100103 cfg-dmics:2",
    "device.profile.name": "HiFi: Headphones: sink",
    "audio.allowed-rates": "[ 44100 48000 96000 192000 ]" } } },
  { "type": "PipeWire:Interface:Node", "info": { "props": {
    "media.class": "Audio/Sink",
    "alsa.components": "HDA:8086281d,80860101,00100000 HDA:10ec0298,144dc1d8,00100103 cfg-dmics:2",
    "device.profile.name": "HiFi: Speaker: sink",
    "audio.rate": 48000,
    "audio.allowed-rates": "[ 48000 ]" } } },
  { "type": "PipeWire:Interface:Metadata", "props": { "metadata.name": "settings" },
    "metadata": [ { "subject": 0, "key": "clock.allowed-rates", "value": [ 44100, 48000, 96000, 192000 ] } ] } ]
EOF
}

check_tool() {
	local root=$1
	shift
	env GB4_ROOT="$root" GB4_STUB_DIR="$root/.stub/bin" GB4_USER_HOME=/home/tester \
		bash "$SRC/tools/galaxybook4-audio-check" --user tester "$@"
}

t_check_tool() {
	local root out rc
	root=$(make_root chk)
	gb4 "$root" install.sh >/dev/null 2>&1 || { fail "install failed"; return 1; }
	make_live_root "$root"
	out=$(check_tool "$root" 2>&1)
	rc=$?
	assert_eq "$rc" 0 "check tool on a working system" || { echo "$out"; return 1; }
	grep -q '\[ OK \] 4 amplifiers bound to max98390_galaxybook' <<<"$out" || { echo "$out"; fail "amps not reported"; return 1; }
	grep -q '\[ OK \] Amplifiers follow the codec power state' <<<"$out" || { echo "$out"; fail "power not reported"; return 1; }
	if command -v python3 >/dev/null; then
		grep -q 'headphones follow the stream rate' <<<"$out" || { echo "$out"; fail "pipewire not reported"; return 1; }
	fi

	out=$(check_tool "$root" --json 2>&1)
	if command -v python3 >/dev/null; then
		python3 -I -c 'import json,sys; d=json.load(sys.stdin); assert d["status"]=="ok", d' <<<"$out" ||
			{ echo "$out"; fail "invalid JSON"; return 1; }
	fi

	# Broken: wrong topology, one amplifier missing, a leftover file.
	echo sof-hda-generic-2ch.tplg >"$root/sys/module/snd_sof/parameters/tplg_filename"
	rm "$root/sys/bus/i2c/devices/2-003d"
	mkdir -p "$root/etc/modules-load.d"
	echo snd-hda-scodec-max98390 >"$root/etc/modules-load.d/max98390-hda.conf"
	out=$(check_tool "$root" 2>&1)
	rc=$?
	assert_eq "$rc" 1 "check tool on a broken system" || return 1
	grep -q '\[FAIL\] SOF topology parameter' <<<"$out" || { echo "$out"; fail "topology not flagged"; return 1; }
	grep -q '\[FAIL\] 3 of 4 amplifiers' <<<"$out" || { echo "$out"; fail "amps not flagged"; return 1; }
	grep -q '\[FAIL\] Files of earlier workarounds' <<<"$out" || { echo "$out"; fail "leftover not flagged"; return 1; }
	out=$(check_tool "$root" --json 2>&1)
	if command -v python3 >/dev/null; then
		python3 -I -c 'import json,sys; d=json.load(sys.stdin); assert d["status"]=="fail" and d["failures"]>=3, d' <<<"$out" ||
			{ echo "$out"; fail "invalid JSON for failures"; return 1; }
	fi

	# Linux 6.12 and older: the parameter is in snd_sof_pci only.
	root=$(make_root chk2)
	gb4 "$root" install.sh >/dev/null 2>&1 || { fail "install failed"; return 1; }
	make_live_root "$root"
	echo '(null)' >"$root/sys/module/snd_sof/parameters/tplg_filename"
	mkdir -p "$root/sys/module/snd_sof_pci/parameters"
	echo sof-hda-generic-2ch-galaxybook4.tplg >"$root/sys/module/snd_sof_pci/parameters/tplg_filename"
	out=$(check_tool "$root" 2>&1)
	grep -q '\[ OK \] SOF topology: sof-hda-generic-2ch-galaxybook4.tplg' <<<"$out" ||
		{ echo "$out"; fail "snd_sof_pci parameter not read"; return 1; }
	grep -q '\[ OK \] SOF firmware 2.14.1.1' <<<"$out" || { echo "$out"; fail "firmware not reported"; return 1; }
	grep -q 'HDMI/DP 1-3' <<<"$out" || { echo "$out"; fail "HDMI PCMs not reported"; return 1; }

	if command -v python3 >/dev/null; then
		# The speakers must stay at 48 kHz; a fixed headphone rate or a
		# disabled suspend is a failure too.
		sed -i 's/"audio.allowed-rates": "\[ 48000 \]"/"audio.allowed-rates": "[ 44100 48000 96000 ]"/' "$root/.stub/pw-dump.json"
		out=$(check_tool "$root" 2>&1)
		grep -q 'Speaker: sink may run at other rates than 48 kHz' <<<"$out" || { echo "$out"; fail "speaker rates not flagged"; return 1; }
		grep -q '\[FAIL\] PipeWire outputs' <<<"$out" || { echo "$out"; fail "speaker rates not a failure"; return 1; }
		make_live_root "$root"
		sed -i 's/"device.profile.name": "HiFi: Headphones: sink",/&\n    "audio.rate": 44100, "session.suspend-timeout-seconds": 0,/' "$root/.stub/pw-dump.json"
		out=$(check_tool "$root" 2>&1)
		grep -q 'has a fixed rate (44100)' <<<"$out" || { echo "$out"; fail "fixed headphone rate not flagged"; return 1; }
		grep -q 'never suspends' <<<"$out" || { echo "$out"; fail "disabled suspend not flagged"; return 1; }
		make_live_root "$root"
	fi

	# No sound card while the hi-res topology is selected.
	printf '' >"$root/proc/asound/cards"
	out=$(check_tool "$root" 2>&1)
	grep -q 'remove the two tplg_filename lines' <<<"$out" || { echo "$out"; fail "no-card hint missing"; return 1; }
	printf ' 0 [sofhdadsp      ]: sof-hda-dsp - sof-hda-dsp\n' >"$root/proc/asound/cards"

	# A kernel that drives the amplifiers itself (snd_hda_scodec_max98390
	# shipped with the kernel): not a leftover, and the amplifiers are fine.
	local a i2c=/sys/devices/pci0000:00/0000:00:15.2/i2c_designware.2/i2c-2 n
	rm -rf "$root/sys/module/max98390_galaxybook" "$root/sys/bus/i2c/devices"/*
	mkdir -p "$root/sys/module/snd_hda_scodec_max98390" "$root/sys/bus/i2c/drivers/max98390-hda"
	: >"$root/sys/module/snd_hda_scodec_max98390/taint"
	ln -s "$root/sys/module/snd_hda_scodec_max98390" "$root/sys/bus/i2c/drivers/max98390-hda/module"
	for n in 0 1 2 3; do
		a=i2c-MAX98390:00-max98390-hda.$n
		mkdir -p "$root$i2c/$a"
		ln -s "$root/sys/bus/i2c/drivers/max98390-hda" "$root$i2c/$a/driver"
		ln -s "$root$i2c/$a" "$root/sys/bus/i2c/devices/$a"
	done
	out=$(check_tool "$root" 2>&1)
	grep -q "\[ OK \] 4 amplifiers driven by the kernel's own driver" <<<"$out" || { echo "$out"; fail "kernel driver not recognised"; return 1; }
	grep -q 'An earlier amplifier driver is loaded' <<<"$out" && { echo "$out"; fail "kernel driver taken for a leftover"; return 1; }

	# Secure Boot: the hint names the certificate DKMS signs with.
	mkdir -p "$root/var/lib/shim-signed/mok"
	echo cert >"$root/var/lib/shim-signed/mok/MOK.der"
	out=$(GB4_STUB_SB=1 GB4_STUB_SIGNER=key check_tool "$root" 2>&1)
	grep -q 'mokutil --test-key /var/lib/shim-signed/mok/MOK.der' <<<"$out" || { echo "$out"; fail "MOK path"; return 1; }
	return 0
}

# A dry run against the real system (meant for containers): the hardware
# gate is bypassed and nothing is changed, but the distribution detection
# and the package queries run for real.
t_native_dry_run() {
	local out rc
	[[ ${GB4_TEST_NATIVE:-0} == 1 ]] || { echo "    (GB4_TEST_NATIVE not set, skipped)"; return 0; }
	out=$(env -u GB4_ROOT GB4_KVER="${GB4_TEST_KVER:-$(uname -r)}" \
		bash "$(make_repo)/install.sh" --dry-run --force --yes </dev/null 2>&1)
	rc=$?
	# Shown by tests/run-in-containers.sh.
	grep -E 'Distribution:|Kernel:|packages will be installed|^      [a-z]|Command:|dependencies are installed' <<<"$out" |
		sed 's/^ */    /' >"${GB4_TEST_REPORT:-/dev/null}"
	assert_eq "$rc" 0 "native dry run" || { echo "$out" | tail -n 20; return 1; }
	grep -q 'family: unknown' <<<"$out" && { fail "distribution not recognised"; return 1; }
	return 0
}

# The installer with this project's real module source and topology.
t_project_sources() {
	local root
	[[ -f $SRC/kernel/dkms.conf && -f $SRC/topology/SHA256SUMS ]] ||
		{ echo "    (kernel/ or topology/ not present, skipped)"; return 0; }
	root=$(make_root real)
	$SETSID env GB4_ROOT="$root" GB4_STUB_DIR="$root/.stub/bin" GB4_STUB_LOG="$root/.stub/log" \
		GB4_KVER="$KV" GB4_ASSUME_YES=1 GB4_USER_HOME=/home/tester SUDO_USER=tester \
		bash "$SRC/install.sh" >"$root/out" 2>&1 </dev/null || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep '^PACKAGE_VERSION="'"$(cat "$SRC/VERSION")"'"$' \
		"$root/usr/src/galaxybook4-audio-$(cat "$SRC/VERSION")/dkms.conf" || return 1
	assert_grep 'Topology checksum verified' "$root/out" || return 1
	cmp -s "$SRC/topology/sof-hda-generic-2ch-galaxybook4.tplg" \
		"$root/lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg" ||
		fail "installed topology differs" || return 1
}

t_config_syntax() {
	local f
	command -v spa-json-dump >/dev/null || { echo "    (spa-json-dump not installed, skipped)"; return 0; }
	for f in "$SRC"/config/pipewire/*.conf "$SRC"/config/wireplumber/*.conf; do
		spa-json-dump "$f" >/dev/null || fail "spa-json-dump cannot parse ${f#"$SRC"/}" || return 1
	done
}


# Copies of this project's own files (left by a manual install, or edited
# by hand) are replaced and kept in the backup, but never put back by
# uninstall.sh: an old modprobe.d file would select the removed topology.
t_own_path_copies() {
	local root bdir
	root=$(make_root ownpath)
	mkdir -p "$root/etc/pipewire/pipewire.conf.d"
	echo '# someone else' >"$root/etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf"
	echo 'options snd_sof tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg' >"$root/etc/modprobe.d/galaxybook4-audio.conf"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'galaxybook4-audio.conf exists but is not in the manifest' "$root/out" || return 1
	# Edited after installation, then repaired by running install.sh again.
	echo '# my note' >>"$root/etc/modprobe.d/galaxybook4-audio.conf"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "second install failed"; return 1; }
	assert_grep 'galaxybook4-audio.conf was changed after installation; replacing it' "$root/out" || return 1
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_no_file "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_file "$root/etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_no_file "$root/lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg" || return 1
	! grep -rqs tplg_filename "$root/etc/modprobe.d" || fail "a tplg_filename option is left in /etc/modprobe.d" || return 1
	assert_grep 'not restored are kept in' "$root/out" || return 1
	for bdir in "$root"/var/lib/galaxybook4-audio/backup/*; do
		assert_no_grep $'^file\toverwritten' "$bdir/index" || return 1
	done
	grep -qs '# my note' "$root"/var/lib/galaxybook4-audio/backup/*/files/etc/modprobe.d/galaxybook4-audio.conf ||
		fail "the edited copy was not kept" || return 1
}

# A failed upgrade keeps the records of the installed version, and the
# next successful run and uninstall.sh still treat its files as its own.
t_failed_upgrade() {
	local root repo m n_before n_after rc
	root=$(make_root failupg)
	repo=$(make_repo)
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	m=$root/var/lib/galaxybook4-audio/manifest
	n_before=$(grep -c $'^file\t' "$m")
	echo 0.2.0 >"$repo/VERSION"
	GB4_STUB_DKMS_BUILD_RC=1 gb4 "$root" install.sh >"$root/out" 2>&1
	rc=$?
	assert_eq "$rc" 1 "exit code of the failed upgrade" || { echo 0.1.0 >"$repo/VERSION"; return 1; }
	n_after=$(grep -c $'^file\t' "$m")
	assert_eq "$n_after" "$n_before" "file records after the failed upgrade" || { echo 0.1.0 >"$repo/VERSION"; return 1; }
	assert_grep $'^version\t0.1.0$' "$m" || { echo 0.1.0 >"$repo/VERSION"; return 1; }
	assert_grep $'^srctree\t/usr/src/galaxybook4-audio-0.1.0$' "$m" || { echo 0.1.0 >"$repo/VERSION"; return 1; }
	assert_grep $'^setting\thires\ton$' "$m" || { echo 0.1.0 >"$repo/VERSION"; return 1; }
	echo '# my note' >>"$root/etc/modprobe.d/galaxybook4-audio.conf"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { echo 0.1.0 >"$repo/VERSION"; cat "$root/out"; fail "retry failed"; return 1; }
	echo 0.1.0 >"$repo/VERSION"
	assert_grep 'was changed after installation' "$root/out" || return 1
	assert_no_grep 'is not in the manifest' "$root/out" || return 1
	assert_grep $'^version\t0.2.0$' "$m" || return 1
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	! grep -rqs tplg_filename "$root/etc/modprobe.d" || fail "a tplg_filename option is left in /etc/modprobe.d" || return 1
	assert_no_file "$root/usr/src/galaxybook4-audio-0.1.0" || return 1
	assert_no_file "$root/usr/src/galaxybook4-audio-0.2.0" || return 1
}

# A backup whose file is in the way again is not lost.
t_restore_exists() {
	local root
	root=$(make_root rexists)
	add_previous_workarounds "$root"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	echo 'snd-hda-intel' >"$root/etc/modules-load.d/max98390-hda.conf"
	gb4 "$root" uninstall.sh --restore-previous >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_grep 'max98390-hda.conf exists; not overwriting it' "$root/out" || return 1
	assert_grep 'not restored are kept in' "$root/out" || return 1
	ls "$root"/var/lib/galaxybook4-audio/backup/*/files/etc/modules-load.d/max98390-hda.conf >/dev/null 2>&1 ||
		fail "the backup was deleted" || return 1
	assert_grep $'^backup\t' "$root/var/lib/galaxybook4-audio/manifest" || return 1
}

# Kernel releases with regex characters ("+" on Debian 13): a second run
# finds the module installed and does not rebuild it.
t_kernel_name_plus() {
	local root log
	root=$(make_root plus debian)
	KV_T=6.12.48+deb13-amd64
	mkdir -p "$root/lib/modules/$KV_T/build"
	touch "$root/lib/modules/$KV_T/build/Makefile"
	echo "linux-headers-$KV_T" >>"$root/.stub/packages"
	gb4 "$root" install.sh >"$root/out1" 2>&1 || { KV_T=; cat "$root/out1"; fail "first install failed"; return 1; }
	log=$root/.stub/log
	grep -qF "dkms install -m galaxybook4-audio -v 0.1.0 -k $KV_T" "$log" || { KV_T=; fail "no dkms install for $KV_T"; return 1; }
	: >"$log"
	gb4 "$root" install.sh >"$root/out2" 2>&1 || { KV_T=; cat "$root/out2"; fail "second install failed"; return 1; }
	KV_T=
	assert_no_grep '^dkms (add|build|install|remove)' "$log" || return 1
	assert_no_grep '^update-initramfs' "$log" || return 1
	assert_grep 'already installed for 6.12.48\+deb13-amd64' "$root/out2" || return 1
}

# The hi-res topology is selected only with a kernel and a firmware it
# is known to work with.
t_sof_runtime() {
	local root rc m tplg=lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg
	root=$(make_root sof)
	m=$root/var/lib/galaxybook4-audio/manifest
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'Firmware: /lib/firmware/intel/sof-ipc4/mtl/sof-mtl.ri, version 2.14.1.1 \(tested\)' "$root/out" || return 1
	assert_grep '^options snd_sof tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg$' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_grep '^options snd_sof_pci tplg_filename=sof-hda-generic-2ch-galaxybook4.tplg$' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_grep $'^setting\thires\ton$' "$m" || return 1
	assert_grep $'^setting\tfirmware\t2.14.1.1$' "$m" || return 1

	# A file in updates/ is the one the kernel loads.
	make_fw "$root" /lib/firmware/updates/intel/sof-ipc4/mtl/sof-mtl.ri 2 15 0 1
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'version 2.15.0.1 \(expected to work' "$root/out" || return 1

	# Firmware 2.8: the stock topology stays; the topology and the session
	# settings of the earlier run are removed, the driver stays.
	make_fw "$root" /lib/firmware/updates/intel/sof-ipc4/mtl/sof-mtl.ri 2 8 1 1
	gb4 "$root" install.sh >"$root/out" 2>&1
	assert_eq "$?" 0 "exit code with firmware 2.8" || { cat "$root/out"; return 1; }
	assert_grep 'SOF firmware 2.8.1.1' "$root/out" || return 1
	assert_grep 'hi-res topology is not selected' "$root/out" || return 1
	assert_no_grep 'tplg_filename' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_grep '^softdep snd_sof_pci_intel_mtl pre: max98390_galaxybook$' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	assert_no_grep 'Use the SOF topology' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	[[ -n $(tail -n1 "$root/etc/modprobe.d/galaxybook4-audio.conf") ]] ||
		fail "trailing blank line in the modprobe file" || return 1
	assert_no_file "$root/$tplg" || return 1
	assert_no_file "$root/etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_no_file "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_grep $'^setting\thires\toff$' "$m" || return 1
	assert_file "$root/var/lib/dkms/galaxybook4-audio/0.1.0/$KV.installed" || return 1
	# --hires on selects it regardless.
	gb4 "$root" install.sh --hires on >"$root/out" 2>&1 || { cat "$root/out"; fail "--hires on failed"; return 1; }
	assert_grep 'selecting the hi-res topology anyway' "$root/out" || return 1
	assert_file "$root/$tplg" || return 1
	# --hires off keeps the stock topology even with a good firmware.
	rm -f "$root/lib/firmware/updates/intel/sof-ipc4/mtl/sof-mtl.ri"
	gb4 "$root" install.sh --hires off >"$root/out" 2>&1 || { cat "$root/out"; fail "--hires off failed"; return 1; }
	assert_no_file "$root/$tplg" || return 1
	assert_no_grep 'tplg_filename' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1
	gb4 "$root" install.sh --hires=maybe >"$root/out" 2>&1
	assert_eq "$?" 2 "exit code for a bad --hires value" || return 1

	# No firmware at all.
	root=$(make_root sof-none)
	rm -rf "$root/lib/firmware"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install without firmware failed"; return 1; }
	assert_grep 'sof-mtl.ri is not installed \(package: alsa-sof-firmware\)' "$root/out" || return 1
	assert_no_grep 'tplg_filename' "$root/etc/modprobe.d/galaxybook4-audio.conf" || return 1

	# Linux 6.8: no hi-res topology.
	root=$(make_root sof-kernel)
	KV_T=6.8.0-50-generic
	mkdir -p "$root/lib/modules/$KV_T/build"
	touch "$root/lib/modules/$KV_T/build/Makefile"
	echo "kernel-devel-$KV_T" >>"$root/.stub/packages"
	gb4 "$root" install.sh >"$root/out" 2>&1
	rc=$?
	KV_T=
	assert_eq "$rc" 0 "exit code on Linux 6.8" || { cat "$root/out"; return 1; }
	assert_grep 'kernel 6.8.0-50-generic is older than 6.12' "$root/out" || return 1
	assert_no_file "$root/$tplg" || return 1
}

# WirePlumber 0.4 reads Lua configuration only; without WirePlumber the
# PipeWire rate list is not installed (it would release the speakers).
t_session_manager() {
	local root m
	root=$(make_root wp04)
	m=$root/var/lib/galaxybook4-audio/manifest
	GB4_STUB_WP=0.4.17 gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'WirePlumber: 0.4.17' "$root/out" || return 1
	assert_file "$root/etc/wireplumber/main.lua.d/51-galaxybook4-audio.lua" || return 1
	assert_no_file "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_file "$root/etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_grep $'^setting\twireplumber\t0.4$' "$m" || return 1
	# Upgraded to WirePlumber 0.5: the Lua file goes, the drop-in comes.
	GB4_STUB_WP=0.5.8 gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_no_file "$root/etc/wireplumber/main.lua.d/51-galaxybook4-audio.lua" || return 1
	assert_file "$root/etc/wireplumber/wireplumber.conf.d/60-galaxybook4-audio.conf" || return 1
	gb4 "$root" uninstall.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "uninstall failed"; return 1; }
	assert_no_file "$root/etc/wireplumber" || return 1

	# No WirePlumber.
	root=$(make_root wpnone)
	rm "$root/.stub/bin/wireplumber"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_grep 'WirePlumber was not found' "$root/out" || return 1
	assert_no_file "$root/etc/pipewire/pipewire.conf.d/60-galaxybook4-audio.conf" || return 1
	assert_no_file "$root/etc/wireplumber" || return 1
	assert_file "$root/lib/firmware/updates/intel/sof-ipc4-tplg/sof-hda-generic-2ch-galaxybook4.tplg" || return 1

	# No "wireplumber" command, but the configuration of 0.4.
	root=$(make_root wpfiles)
	rm "$root/.stub/bin/wireplumber"
	mkdir -p "$root/usr/share/wireplumber/main.lua.d"
	gb4 "$root" install.sh >"$root/out" 2>&1 || { cat "$root/out"; fail "install failed"; return 1; }
	assert_file "$root/etc/wireplumber/main.lua.d/51-galaxybook4-audio.lua" || return 1
}

# The WirePlumber rules, applied the way WirePlumber applies them, to the
# properties of the outputs of this card.
t_wp_rules() {
	local json out lua
	if command -v spa-json-dump >/dev/null && command -v python3 >/dev/null; then
		json=$(spa-json-dump "$SRC/config/wireplumber/60-galaxybook4-audio.conf") ||
			{ fail "cannot parse the drop-in"; return 1; }
		out=$(python3 -I "$TESTS_DIR/wp-rules.py" <<<"$json" 2>&1) ||
			{ echo "$out"; fail "WirePlumber 0.5 rules"; return 1; }
	else
		echo "    (spa-json-dump or python3 not installed, WirePlumber 0.5 rules not checked)"
	fi
	lua=$(command -v lua5.4 || command -v lua || true)
	if [[ -n $lua ]]; then
		out=$("$lua" "$TESTS_DIR/wp04-rules.lua" "$SRC/config/wireplumber/51-galaxybook4-audio.lua" 2>&1) ||
			{ echo "$out"; fail "WirePlumber 0.4 rules"; return 1; }
	else
		echo "    (lua not installed, WirePlumber 0.4 rules not checked)"
	fi
}

# --- runner -------------------------------------------------------------

ALL_TESTS=(t_shellcheck t_config_syntax t_wp_rules t_hardware_gate t_sof_runtime t_session_manager
	t_install_and_idempotency t_kernel_name_plus t_upgrade t_conflicts t_user_overrides t_dry_run
	t_uninstall_restore t_uninstall_without_manifest t_modified_file_kept t_own_path_copies
	t_failed_upgrade t_restore_exists t_secure_boot t_initramfs t_distro_packages t_image_based
	t_topology_checksum t_build_failure t_partial_install t_reload t_reload_rollback t_reload_busy
	t_check_tool t_project_sources t_native_dry_run)

if (($#)); then
	TESTS=("$@")
else
	TESTS=("${ALL_TESTS[@]}")
fi

for t in "${TESTS[@]}"; do
	CUR=$t
	printf '%-34s' "$t"
	if out=$("$t" 2>&1); then
		echo ok
		PASS=$((PASS + 1))
	else
		echo FAILED
		[[ -n $out ]] && printf '%s\n' "$out" | sed 's/^/  /' | tail -n 40
		FAIL=$((FAIL + 1))
		FAILED+=("$t")
	fi
done

echo
echo "$PASS passed, $FAIL failed${FAILED[*]:+: ${FAILED[*]}}"
((FAIL == 0))
