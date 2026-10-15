# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Building and installing the amplifier driver with DKMS.

DKMS_OUTPUT=

# dkms_versions NAME: the versions of NAME that DKMS knows, one per line.
# Handles both "name/version, ..." (DKMS 3) and "name, version, ..." (DKMS 2).
dkms_versions() {
	have_cmd dkms || return 0
	sys dkms status -m "$1" 2>/dev/null |
		sed -n -E "s#^$1(/|, )([^,: ]+).*#\\2#p" | sort -u
}

# dkms_state NAME VERSION KVER: "installed", "built", "added" or "none".
dkms_state() {
	local line
	# Kernel releases can hold regex characters ("6.12.48+deb13-amd64"), so
	# match the kernel field as a fixed string.
	line=$(sys dkms status -m "$1" -v "$2" -k "$3" 2>/dev/null | grep -F -- ", $3," | head -n1)
	case $line in
	*": installed"*) echo installed ;;
	*": built"*) echo built ;;
	*) if sys dkms status -m "$1" -v "$2" 2>/dev/null | grep -q .; then echo added; else echo none; fi ;;
	esac
}

# dkms_do ARGS...: run dkms, show its output and keep it in DKMS_OUTPUT.
dkms_do() {
	local tmp rc
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] dkms $*"
		return 0
	fi
	tmp=$(mktemp)
	if sys dkms "$@" </dev/null 2>&1 | tee "$tmp" | sed 's/^/    | /'; then
		rc=0
	else
		rc=$?
	fi
	DKMS_OUTPUT+=$(<"$tmp")$'\n'
	rm -f "$tmp"
	return "$rc"
}

tree_hash() {
	(cd "$1" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum) | sha256sum | cut -d' ' -f1
}

# stage_kernel_source REPO VERSION DIR: copy the module source to DIR and
# write the version into its dkms.conf.
stage_kernel_source() {
	local repo=$1 ver=$2 dir=$3 conf name
	[[ -f $repo/kernel/dkms.conf ]] || die "$EXIT_ERROR" "$repo/kernel/dkms.conf is missing"
	cp -a "$repo/kernel/." "$dir/"
	# Drop build results of a local build of the source tree.
	find "$dir" \( -name '*.o' -o -name '*.ko' -o -name '*.ko.*' -o -name '*.mod' \
		-o -name '*.mod.c' -o -name '.*.cmd' -o -name 'Module.symvers' \
		-o -name 'modules.order' -o -name '.tmp_versions' \) -prune -exec rm -rf {} +
	conf=$dir/dkms.conf
	sed -i -e "s/@VERSION@/$ver/g" -e "s/@PKGVER@/$ver/g" \
		-e "s/^PACKAGE_VERSION=.*/PACKAGE_VERSION=\"$ver\"/" "$conf"
	grep -q "^PACKAGE_VERSION=\"$ver\"" "$conf" ||
		die "$EXIT_ERROR" "kernel/dkms.conf has no PACKAGE_VERSION line"
	name=$(sed -n 's/^PACKAGE_NAME=["'\'']\{0,1\}\([^"'\'']*\).*/\1/p' "$conf")
	[[ $name == "$GB4_NAME" ]] ||
		die "$EXIT_ERROR" "kernel/dkms.conf: PACKAGE_NAME is '$name', expected '$GB4_NAME'"
	grep -Eq '^AUTOINSTALL=["'\'']?yes' "$conf" ||
		warn "kernel/dkms.conf does not set AUTOINSTALL=\"yes\"; new kernels will not get the module automatically."
	find "$dir" -type d -exec chmod 0755 {} +
	find "$dir" -type f -exec chmod 0644 {} +
}

# remove_own_dkms_version VERSION: unregister an installed version of this
# project and delete its source tree.
remove_own_dkms_version() {
	local v=$1 src=$SRC_PREFIX-$1 owner
	info "Removing $GB4_NAME/$v from DKMS"
	dkms_do remove "$GB4_NAME/$v" --all || warn "dkms remove $GB4_NAME/$v failed"
	if [[ -d $(rp "$src") ]]; then
		if owner=$(owner_of "$src/dkms.conf"); then
			warn "$src belongs to the package $owner; leaving it."
		else
			remove_tree "$src"
		fi
	fi
}

# build_dkms_module REPO VERSION: put the module source in place, register
# it with DKMS and build it for the running kernel. Nothing that the
# running system uses is changed yet, so a failed build leaves the
# earlier setup working.
build_dkms_module() {
	local repo=$1 ver=$2 stage d rc
	DKMS_DEST=$SRC_PREFIX-$ver
	stage=$(mktemp -d)
	stage_kernel_source "$repo" "$ver" "$stage"

	DKMS_STATE=$(dkms_state "$GB4_NAME" "$ver" "$KVER")
	if [[ -d $(rp "$DKMS_DEST") && $(tree_hash "$(rp "$DKMS_DEST")") == "$(tree_hash "$stage")" ]]; then
		info "unchanged  $DKMS_DEST"
	else
		if [[ $DKMS_STATE != none ]]; then
			info "The module source of $GB4_NAME/$ver changed; rebuilding."
			dkms_do remove "$GB4_NAME/$ver" --all || warn "dkms remove $GB4_NAME/$ver failed"
			DKMS_STATE=none
		fi
		if [[ $DRY_RUN == 1 ]]; then
			info "[dry-run] copy kernel/ to $DKMS_DEST"
		else
			rm -rf "$(rp "$DKMS_DEST")"
			mkdir -p "$(rp "$DKMS_DEST")"
			cp -a "$stage/." "$(rp "$DKMS_DEST")/"
			chmod 0755 "$(rp "$DKMS_DEST")"
			selinux_relabel "$DKMS_DEST"
			info "installed  $DKMS_DEST"
		fi
		CHANGED=1
	fi
	rm -rf "$stage"

	if [[ $DKMS_STATE == none ]]; then
		dkms_do add -m "$GB4_NAME" -v "$ver" || die "$EXIT_ERROR" "dkms add failed"
	fi
	if [[ $DKMS_STATE == installed ]]; then
		info "$GB4_NAME/$ver is already installed for $KVER"
		return 0
	fi
	if [[ $DKMS_STATE != built ]]; then
		info "Building $GB4_NAME/$ver for kernel $KVER"
		if dkms_do build -m "$GB4_NAME" -v "$ver" -k "$KVER"; then
			rc=0
		else
			rc=$?
		fi
		if ((rc == 77)); then
			die "$EXIT_DEPENDENCY" "The amplifier driver does not support kernel $KVER (BUILD_EXCLUSIVE in dkms.conf)."
		elif ((rc != 0)); then
			error "Building the amplifier driver failed; the system was not changed otherwise."
			info "Build log: /var/lib/dkms/$GB4_NAME/$ver/build/make.log"
			exit "$EXIT_ERROR"
		fi
	fi
}

# install_dkms_module VERSION: install the built module, then drop other
# versions of this project.
install_dkms_module() {
	local ver=$1 v d path
	for v in $(dkms_versions "$GB4_NAME"); do
		[[ $v == "$ver" ]] || remove_own_dkms_version "$v"
	done
	for d in "$(rp "$SRC_PREFIX")"-*; do
		[[ -d $d && $d != "$(rp "$DKMS_DEST")" && -f $d/dkms.conf ]] || continue
		grep -q "^PACKAGE_NAME=\"\\{0,1\\}$GB4_NAME" "$d/dkms.conf" || continue
		owner_of "${d#"$R"}/dkms.conf" >/dev/null && continue
		info "Removing stale source tree ${d#"$R"}"
		remove_tree "${d#"$R"}"
	done

	if [[ $DKMS_STATE != installed ]]; then
		dkms_do install -m "$GB4_NAME" -v "$ver" -k "$KVER" ||
			die "$EXIT_ERROR" "dkms install failed"
		CHANGED=1
		DKMS_RAN=1
	fi
	if [[ $DRY_RUN != 1 ]]; then
		path=$(sys modinfo -k "$KVER" -n "$MODULE_NAME" 2>/dev/null) ||
			die "$EXIT_ERROR" "modinfo cannot find $MODULE_NAME for $KVER after installation"
		ok "Module: $path"
	fi
	install_other_kernels "$ver"
	manifest_add dkms "$GB4_NAME" "$ver"
	manifest_add srctree "$DKMS_DEST"
}
DKMS_STATE='' DKMS_DEST=''
DKMS_RAN=0

# install_other_kernels VERSION: also build for the other installed kernels
# that have headers, so that booting one of them does not depend on DKMS
# running at boot. Failures are reported but do not stop the installation.
install_other_kernels() {
	local ver=$1 k
	for k in "$(rp /lib/modules)"/*/; do
		k=${k%/}
		k=${k##*/}
		[[ $k != "$KVER" && -e $(rp "/lib/modules/$k/build/Makefile") ]] || continue
		[[ $(dkms_state "$GB4_NAME" "$ver" "$k") == installed ]] && continue
		info "Building $GB4_NAME/$ver for the installed kernel $k"
		if dkms_do install -m "$GB4_NAME" -v "$ver" -k "$k"; then
			DKMS_RAN=1
		else
			warn "Could not build the amplifier driver for kernel $k; it is not needed unless you boot that kernel."
		fi
	done
}
