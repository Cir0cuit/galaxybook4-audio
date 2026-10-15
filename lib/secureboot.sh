# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Secure Boot: with Secure Boot on, the kernel only loads modules signed by
# a key it trusts. DKMS signs the modules it builds with its own key; that
# key has to be enrolled as a Machine Owner Key (MOK) once.

SB_EFIVAR=/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c
MOK_CERT=
SB_ACTION_NEEDED=0

secure_boot_enabled() {
	local out byte f
	if have_cmd mokutil && out=$(sys mokutil --sb-state 2>/dev/null); then
		case $out in
		*"SecureBoot enabled"*) return 0 ;;
		*"SecureBoot disabled"*) return 1 ;;
		esac
	fi
	f=$(rp "$SB_EFIVAR")
	[[ -r $f ]] || return 1
	# The variable data follows a 4-byte attribute header.
	byte=$(od -An -tu1 -j4 -N1 "$f" 2>/dev/null | tr -d ' ')
	[[ $byte == 1 ]]
}

# mok_cert_from_output TEXT: the certificate path DKMS reported.
mok_cert_from_output() {
	sed -n 's/^.*Public certificate (MOK): *//p' <<<"$1" | tail -n1
}

# mok_cert_from_config: the certificate set in the DKMS configuration.
mok_cert_from_config() {
	local f val=
	for f in "$(rp /etc/dkms/framework.conf)" "$(rp /etc/dkms/framework.conf.d)"/*.conf; do
		[[ -r $f ]] || continue
		val=$(sed -n 's/^[[:space:]]*mok_certificate=["'\'']\{0,1\}\([^"'\'']*\).*/\1/p' "$f" | tail -n1)
		[[ -n $val ]] && MOK_FROM_CONF=$val
	done
	[[ -n ${MOK_FROM_CONF:-} ]] && printf '%s' "$MOK_FROM_CONF"
}

# find_mok_cert [DKMS OUTPUT]: set MOK_CERT to the certificate DKMS signs
# with. Prefers what DKMS printed, then its configuration, then the
# defaults DKMS itself uses.
find_mok_cert() {
	local out=${1:-} c
	c=$(mok_cert_from_output "$out")
	[[ -z $c ]] && c=$(mok_cert_from_config)
	if [[ -z $c ]]; then
		if [[ $OS_ID == ubuntu || -e $(rp /var/lib/shim-signed/mok/MOK.der) ]]; then
			c=/var/lib/shim-signed/mok/MOK.der
		else
			c=/var/lib/dkms/mok.pub
		fi
	fi
	MOK_CERT=$c
}

# prepare_signing_key: have DKMS create its signing key before the build,
# so its enrollment can be checked. Older DKMS versions lack generate_mok;
# they create the key during the build instead.
prepare_signing_key() {
	local out
	[[ $DRY_RUN == 1 ]] && { info "[dry-run] dkms generate_mok"; return 0; }
	# On Ubuntu DKMS signs with the shim-signed MOK. When that key is
	# missing DKMS creates it and asks for an enrollment password through
	# debconf, which cannot work from this script. Create the key here
	# without the prompt; check_enrollment imports it on the terminal.
	if have_cmd update-secureboot-policy &&
		[[ ! -e $(rp /var/lib/shim-signed/mok/MOK.der) ]]; then
		run update-secureboot-policy --new-key </dev/null ||
			warn "update-secureboot-policy --new-key failed"
	fi
	if out=$(sys dkms generate_mok </dev/null 2>&1); then
		find_mok_cert "$out"
	else
		find_mok_cert ""
	fi
	info "DKMS signing certificate: $MOK_CERT"
}

module_signer() {
	sys modinfo -k "$KVER" -F signer "$MODULE_NAME" 2>/dev/null | head -n1
}

# check_enrollment: make sure the kernel will accept the DKMS key, or
# queue its enrollment.
check_enrollment() {
	local out signer
	[[ $DRY_RUN == 1 ]] && { info "[dry-run] check MOK enrollment"; return 0; }
	signer=$(module_signer)
	if [[ -z $signer ]]; then
		error "Secure Boot is enabled but $MODULE_NAME is not signed."
		info "The kernel will refuse to load it. Check the DKMS signing setup"
		info "(/etc/dkms/framework.conf) and run this script again."
		SB_ACTION_NEEDED=1
		return 0
	fi
	info "Module signed by: $signer"
	if [[ ! -r $(rp "$MOK_CERT") ]]; then
		error "The DKMS certificate $MOK_CERT does not exist."
		SB_ACTION_NEEDED=1
		return 0
	fi
	out=$(sys mokutil --test-key "$(rp "$MOK_CERT")" 2>&1 || true)
	case $out in
	*"already enrolled"*)
		ok "The DKMS signing key is enrolled."
		return 0
		;;
	*"enrollment request"*)
		warn "The DKMS signing key is waiting to be enrolled."
		mok_reboot_steps
		SB_ACTION_NEEDED=2
		return 0
		;;
	esac

	warn "The DKMS signing key is not enrolled yet. Until it is, the kernel"
	warn "will refuse to load $MODULE_NAME and the speakers stay silent."
	if { : </dev/tty; } 2>/dev/null; then
		info "mokutil now asks for a one-time password. You will type it again"
		info "once, in the blue MOK manager screen at the next boot."
		if sys mokutil --import "$(rp "$MOK_CERT")" </dev/tty >/dev/tty 2>&1; then
			mok_reboot_steps
			SB_ACTION_NEEDED=2
			return 0
		fi
		error "mokutil --import failed."
	fi
	error "Enroll the key yourself, then reboot:"
	info "  sudo mokutil --import $MOK_CERT"
	SB_ACTION_NEEDED=1
}

mok_reboot_steps() {
	info "At the next boot the MOK manager starts. Choose:"
	info "  Enroll MOK -> Continue -> Yes -> enter the password -> Reboot"
}
