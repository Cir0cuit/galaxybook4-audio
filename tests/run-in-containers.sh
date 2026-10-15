#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Run the installer tests in containers of the supported distributions
# (rootless podman). In each container this runs tests/run-tests.sh, a
# dry run of install.sh against the container itself, and a lookup of the
# packages the installer would ask for in the distribution's repositories.
#
# Usage: tests/run-in-containers.sh [fedora|debian|ubuntu|arch|opensuse...]

set -euo pipefail

SRC=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

declare -A IMAGE=(
	[fedora]=registry.fedoraproject.org/fedora:44
	[debian]=docker.io/library/debian:trixie
	[ubuntu]=docker.io/library/ubuntu:24.04
	[arch]=docker.io/library/archlinux:latest
	[opensuse]=registry.opensuse.org/opensuse/tumbleweed:latest
)
# A kernel release string of each distribution, for the package names.
declare -A KERNEL=(
	[fedora]=6.17.1-300.fc44.x86_64
	[debian]=6.12.48+deb13-amd64
	[ubuntu]=6.8.0-85-generic
	[arch]=6.17.1-arch1-1
	[opensuse]=6.17.1-1-default
)
# Tools the tests need that the base images may lack. Ubuntu 24.04 ships
# WirePlumber 0.4; Lua lets t_wp_rules check the Lua rules for it.
declare -A PREPARE=(
	[fedora]='dnf -y -q install gawk findutils diffutils util-linux python3 >/dev/null 2>&1'
	[debian]='true'
	[ubuntu]='apt-get -qq update && apt-get -qq install -y lua5.4 >/dev/null 2>&1'
	[arch]='pacman -Sy --noconfirm --needed diffutils >/dev/null 2>&1'
	[opensuse]='zypper -n -q install gawk findutils diffutils util-linux python3 >/dev/null 2>&1'
)
# Look the installer's package names up in the repositories.
declare -A LOOKUP=(
	[fedora]='dnf -q repoquery --latest-limit 1 --qf "%{name} %{version}\n" dkms kernel-devel make gcc mokutil openssl'
	[debian]='apt-get -qq update && apt-cache policy dkms linux-headers-amd64 mokutil openssl | grep -E "^[a-z]|Candidate"'
	[ubuntu]='apt-get -qq update && apt-cache policy dkms linux-headers-generic linux-headers-generic-hwe-24.04 mokutil openssl | grep -E "^[a-z]|Candidate"'
	[arch]='pacman -Sy >/dev/null && pacman -Si dkms linux-headers linux-lts-headers linux-zen-headers mokutil openssl | grep -E "^(Name|Version)"'
	[opensuse]='zypper -n -q refresh >/dev/null && zypper -n info dkms kernel-default-devel mokutil openssl | grep -E "^(Name|Version)"'
)

if (($#)); then
	DISTROS=("$@")
else
	DISTROS=(fedora debian ubuntu arch opensuse)
fi

# The containers get a copy of the installer files, so that the volume
# relabelling for SELinux only touches the copy.
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp -a "$SRC/install.sh" "$SRC/uninstall.sh" "$SRC/VERSION" "$SRC/lib" "$SRC/config" \
	"$SRC/tools" "$SRC/tests" "$STAGE/"

declare -A RESULT=()
for d in "${DISTROS[@]}"; do
	[[ -n ${IMAGE[$d]:-} ]] || { echo "unknown distribution: $d" >&2; exit 2; }
	echo "=== $d (${IMAGE[$d]})"
	script=$(
		cat <<EOF
set -e
${PREPARE[$d]}
cp -a /src /tmp/src
echo "--- tests"
bash /tmp/src/tests/run-tests.sh
echo "--- native dry run"
GB4_TEST_NATIVE=1 GB4_TEST_KVER=${KERNEL[$d]} GB4_TEST_REPORT=/tmp/native.txt \
	bash /tmp/src/tests/run-tests.sh t_native_dry_run
cat /tmp/native.txt
echo "--- package lookup"
${LOOKUP[$d]}
EOF
	)
	if podman run --rm -v "$STAGE:/src:ro,Z" "${IMAGE[$d]}" bash -c "$script"; then
		RESULT[$d]=ok
	else
		RESULT[$d]=FAILED
	fi
done

echo
for d in "${DISTROS[@]}"; do
	printf '%-10s %s\n' "$d" "${RESULT[$d]}"
done
for d in "${DISTROS[@]}"; do
	[[ ${RESULT[$d]} == ok ]] || exit 1
done
