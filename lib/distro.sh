# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Distribution detection and build dependencies (DKMS and the kernel
# headers that match the running kernel).

OS_ID='' OS_ID_LIKE='' OS_VERSION_ID='' OS_NAME='' DISTRO_FAMILY=''

detect_distro() {
	local f line key val
	f=$(rp /etc/os-release)
	[[ -r $f ]] || f=$(rp /usr/lib/os-release)
	OS_ID='' OS_ID_LIKE='' OS_VERSION_ID='' OS_NAME=''
	if [[ -r $f ]]; then
		while IFS= read -r line; do
			[[ $line == *=* ]] || continue
			key=${line%%=*}
			val=${line#*=}
			val=${val#\"}
			val=${val%\"}
			val=${val#\'}
			val=${val%\'}
			case $key in
			ID) OS_ID=${val,,} ;;
			ID_LIKE) OS_ID_LIKE=${val,,} ;;
			VERSION_ID) OS_VERSION_ID=$val ;;
			PRETTY_NAME) OS_NAME=$val ;;
			esac
		done <"$f"
	fi
	DISTRO_FAMILY=$(distro_family "$OS_ID" "$OS_ID_LIKE")
}

# distro_family ID ID_LIKE: fedora, debian, arch, suse or unknown.
distro_family() {
	local id
	# ID_LIKE is a space separated list.
	# shellcheck disable=SC2086
	for id in $1 $2; do
		case $id in
		fedora | rhel | centos | rocky | almalinux | nobara | ultramarine) echo fedora; return ;;
		debian | ubuntu | linuxmint | pop | elementary | zorin | neon | raspbian) echo debian; return ;;
		arch | archarm | endeavouros | manjaro | cachyos | garuda | artix) echo arch; return ;;
		opensuse* | suse | sles | sled) echo suse; return ;;
		esac
	done
	echo unknown
}

is_image_based() {
	[[ -e $(rp /run/ostree-booted) ]]
}

headers_present() {
	[[ -e $(rp "/lib/modules/$KVER/build/Makefile") ]]
}

# arch_kernel_pkgbase: the Arch package that provides the running kernel.
arch_kernel_pkgbase() {
	local f
	f=$(rp "/usr/lib/modules/$KVER/pkgbase")
	if [[ -r $f ]]; then
		tr -d ' \n' <"$f"
		return 0
	fi
	case $KVER in
	*-lts) echo linux-lts ;;
	*-zen*) echo linux-zen ;;
	*-hardened*) echo linux-hardened ;;
	*-rt*) echo linux-rt ;;
	*) echo linux ;;
	esac
}

# debian_header_metas: header meta packages that follow the installed
# kernel image meta packages, so that future kernels get headers too.
debian_header_metas() {
	local pkg suffix
	have_cmd dpkg-query || return 0
	# shellcheck disable=SC2016 # dpkg-query format, not shell
	while read -r pkg; do
		suffix=${pkg#linux-image-}
		[[ $suffix == [0-9]* || $suffix == *-dbg* || $suffix == *unsigned* ]] && continue
		echo "linux-headers-$suffix"
	done < <(sys dpkg-query -W -f '${Package} ${db:Status-Abbrev}\n' 'linux-image-*' 2>/dev/null |
		awk '$2 ~ /^ii/ { print $1 }')
}

# required_packages SECUREBOOT: the packages to install on this
# distribution, one per line.
required_packages() {
	local sb=$1
	case $DISTRO_FAMILY in
	fedora)
		# Debug kernels ("...x86_64+debug") have their own headers package.
		if [[ $KVER == *+debug ]]; then
			printf '%s\n' dkms "kernel-debug-devel-${KVER%+debug}" make gcc
		else
			printf '%s\n' dkms "kernel-devel-$KVER" make gcc
		fi
		;;
	debian)
		printf '%s\n' dkms "linux-headers-$KVER"
		debian_header_metas
		;;
	arch) printf '%s\n' dkms "$(arch_kernel_pkgbase)-headers" ;;
	suse) printf '%s\n' dkms "kernel-${KVER##*-}-devel" ;;
	esac
	if [[ $sb == 1 ]]; then
		printf '%s\n' mokutil openssl
	fi
}

# package_installed NAME
package_installed() {
	# shellcheck disable=SC2016 # dpkg-query format, not shell
	case $DISTRO_FAMILY in
	fedora | suse)
		sys rpm -q "$1" >/dev/null 2>&1 ||
			sys rpm -q --whatprovides "$1" >/dev/null 2>&1
		;;
	debian) sys dpkg-query -W -f '${db:Status-Abbrev}' "$1" 2>/dev/null | grep -q '^ii' ;;
	arch) sys pacman -Q "$1" >/dev/null 2>&1 ;;
	*) return 1 ;;
	esac
}

package_install_cmd() {
	case $DISTRO_FAMILY in
	fedora)
		if have_cmd dnf; then echo dnf install -y; else echo yum install -y; fi
		;;
	debian) echo apt-get install -y ;;
	arch) echo pacman -S --needed --noconfirm ;;
	suse) echo zypper --non-interactive install ;;
	esac
}

# headers_remedy: what to do when the headers of the running kernel cannot
# be installed. Distributions drop the headers of a kernel from their
# repositories once a newer kernel is published.
headers_remedy() {
	info "Usually the repositories have moved on to a newer kernel. Update the"
	info "whole system, including the kernel, reboot into the new kernel, and"
	info "run this script again:"
	case $DISTRO_FAMILY in
	fedora) info "  sudo dnf upgrade --refresh" ;;
	debian) info "  sudo apt update && sudo apt full-upgrade" ;;
	arch) info "  sudo pacman -Syu" ;;
	suse) info "  sudo zypper dup    (Tumbleweed) or sudo zypper update (Leap)" ;;
	esac
}

# arch_stop: stop with the missing-dependency status; a dry run only says
# so and goes on, to show the rest of what would be done.
arch_stop() {
	if [[ $DRY_RUN == 1 ]]; then
		warn "(dry run: continuing; a real run stops here)"
		return 0
	fi
	exit "$EXIT_DEPENDENCY"
}

# arch_headers_check: on Arch, the headers in the package database must
# be the version of the installed kernel package, which must be the
# running kernel. "pacman -S" alone would otherwise install headers for a
# newer kernel, or fail on a stale database.
arch_headers_check() {
	local base inst avail
	base=$(arch_kernel_pkgbase)
	package_installed "$base-headers" && return 0
	if [[ ! -d $(rp "/usr/lib/modules/$KVER/kernel") ]]; then
		error "The running kernel $KVER is no longer installed (the $base package was updated)."
		info "Reboot into the new kernel, then run this script again."
		arch_stop
		return 0
	fi
	inst=$(sys pacman -Q "$base" 2>/dev/null | awk '{ print $2 }')
	avail=$(sys pacman -Si "$base-headers" 2>/dev/null | awk '$1 == "Version" { print $3; exit }')
	if [[ -z $inst || -z $avail || $inst != "$avail" ]]; then
		error "The package database offers $base-headers ${avail:-(none)}, but the installed"
		error "kernel is $base ${inst:-(unknown)}. Installing the headers alone would not match."
		info "Update the system, reboot into the new kernel, and run this script again:"
		info "  sudo pacman -Syu"
		arch_stop
	fi
	return 0
}

install_dependencies() {
	local sb=$1 skip=$2 pkgs=() missing=() p cmd
	if is_image_based; then
		die "$EXIT_DEPENDENCY" "This is an image-based system (rpm-ostree). DKMS modules cannot be installed into its read-only /usr."
	fi
	info "Distribution: ${OS_NAME:-unknown} (ID=$OS_ID${OS_ID_LIKE:+, ID_LIKE=$OS_ID_LIKE}), family: $DISTRO_FAMILY"
	info "Kernel: $KVER"

	if [[ $DISTRO_FAMILY == unknown ]]; then
		if have_cmd dkms && headers_present; then
			info "Unknown distribution, but DKMS and the kernel headers are present."
			return 0
		fi
		error "Unknown distribution. Install these with your package manager, then run this script again:"
		info "  - dkms"
		info "  - the kernel headers for $KVER (so that /lib/modules/$KVER/build exists)"
		[[ $sb == 1 ]] && info "  - mokutil and openssl (Secure Boot is enabled)"
		exit "$EXIT_DEPENDENCY"
	fi

	mapfile -t pkgs < <(required_packages "$sb")
	for p in "${pkgs[@]}"; do
		package_installed "$p" || missing+=("$p")
	done
	if ((${#missing[@]} == 0)); then
		ok "All build dependencies are installed."
	else
		read -r -a cmd <<<"$(package_install_cmd)"
		if [[ $skip == 1 ]]; then
			warn "--no-deps given; these packages are missing: ${missing[*]}"
		else
			info "These packages will be installed:"
			for p in "${missing[@]}"; do
				info "  $p"
			done
			info "Command: ${cmd[*]} ${missing[*]}"
			[[ $DISTRO_FAMILY == arch ]] && arch_headers_check
			confirm "Install them now?" || die "$EXIT_DEPENDENCY" "Dependencies were not installed."
			if [[ $DISTRO_FAMILY == debian && $DRY_RUN != 1 ]]; then
				sys apt-get update || warn "apt-get update failed"
			fi
			if ! run "${cmd[@]}" "${missing[@]}"; then
				error "Installing the packages failed: ${missing[*]}"
				error "The kernel headers for the running kernel $KVER could not be installed."
				headers_remedy
				exit "$EXIT_DEPENDENCY"
			fi
		fi
	fi

	[[ $DRY_RUN == 1 ]] && return 0
	have_cmd dkms || die "$EXIT_DEPENDENCY" "dkms is not installed."
	if ! headers_present; then
		error "The kernel headers for the running kernel $KVER are not installed."
		info "If the package manager installed headers for a newer kernel, reboot into"
		info "that kernel first, then run this script again."
		if [[ $DISTRO_FAMILY != unknown ]]; then
			headers_remedy
		fi
		exit "$EXIT_DEPENDENCY"
	fi
}
