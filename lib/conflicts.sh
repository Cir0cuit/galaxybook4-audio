# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Earlier community workarounds for Galaxy Book audio that conflict with
# this project. Only files with a known name AND the expected content are
# removed, never a file that belongs to a package; a backup of each is kept.
# Other settings that look related are listed but not changed.

LEGACY_DKMS=max98390-hda
LEGACY_UNIT_DIR=/etc/systemd/system

# unit name -> text the unit file must contain
declare -A LEGACY_UNITS=(
	[max98390-hda-i2c-setup.service]=max98390-hda-i2c-setup
	[max98390-hda-check-upstream.service]=max98390-hda-check-upstream
	[max98390-hda-check-upstream.timer]=max98390-hda-check-upstream
	[galaxybook-audio.service]=realtek-alc298-audio-init
	[galaxybook-audio-resume.service]=realtek-alc298-audio-init
)

# Results of scan_previous.
declare -a PREV_UNITS=() PREV_FILES=() PREV_DKMS=() PREV_KEPT=()

# Every line that is not blank or a comment.
config_lines() {
	sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e '/^[[:space:]]*$/d' "$1"
}

is_legacy_modules_load() {
	local line
	while IFS= read -r line; do
		line=${line//[[:space:]]/}
		case ${line//_/-} in
		snd-hda-scodec-max98390 | snd-hda-scodec-max98390-i2c) ;;
		*) return 1 ;;
		esac
	done < <(config_lines "$1")
}

is_legacy_model_option() {
	local line n=0
	while IFS= read -r line; do
		[[ $line =~ ^[[:space:]]*options[[:space:]]+snd[-_]hda[-_]intel[[:space:]]+model=alc298-samsung-amp[-a-z0-9]*$ ]] ||
			return 1
		n=$((n + 1))
	done < <(config_lines "$1")
	((n > 0))
}

# consider PATH CHECK...: add PATH to PREV_FILES when it exists, passes
# CHECK and no package owns it.
consider() {
	local path=$1 real pkg
	shift
	real=$(rp "$path")
	[[ -f $real ]] || return 0
	if ! "$@" "$real"; then
		PREV_KEPT+=("$path: content not recognised, left in place")
		return 0
	fi
	if pkg=$(owner_of "$path"); then
		PREV_KEPT+=("$path: belongs to the package $pkg, left in place")
		return 0
	fi
	PREV_FILES+=("$path")
}

contains() {
	grep -Eq "$1" "$2"
}

# Scripts may sit in /usr/local/sbin or /usr/local/bin, which are the same
# directory on some systems; list each real file once.
declare -A _seen_real=()
consider_script() {
	local path=$1 pattern=$2 key
	[[ -f $(rp "$path") ]] || return 0
	key=$(readlink -f "$(rp "$path")")
	[[ -n ${_seen_real[$key]:-} ]] && return 0
	_seen_real[$key]=1
	consider "$path" contains "$pattern"
}

scan_previous() {
	local unit f dir v pkg
	PREV_UNITS=() PREV_FILES=() PREV_DKMS=() PREV_KEPT=()
	_seen_real=()

	for unit in "${!LEGACY_UNITS[@]}"; do
		f=$LEGACY_UNIT_DIR/$unit
		[[ -f $(rp "$f") ]] || continue
		if ! contains "${LEGACY_UNITS[$unit]}" "$(rp "$f")"; then
			PREV_KEPT+=("$f: content not recognised, left in place")
		elif pkg=$(owner_of "$f"); then
			PREV_KEPT+=("$f: belongs to the package $pkg, left in place")
		else
			PREV_UNITS+=("$unit")
		fi
	done

	consider /etc/modules-load.d/max98390-hda.conf is_legacy_modules_load
	consider /etc/modprobe.d/galaxybook-audio.conf is_legacy_model_option

	for dir in /usr/local/sbin /usr/local/bin; do
		consider_script "$dir/max98390-hda-i2c-setup.sh" 'new_device'
		for f in "$(rp "$dir")"/max98390-hda-check-upstream*; do
			[[ -f $f ]] && consider_script "${f#"$R"}" 'max98390'
		done
		consider_script "$dir/realtek-alc298-audio-init.sh" 'hda-verb'
		for f in "$(rp "$dir")"/realtek-alc298-audio-init.sh.orig*; do
			[[ -f $f ]] && consider_script "${f#"$R"}" 'hda-verb'
		done
	done

	for v in $(dkms_versions "$LEGACY_DKMS"); do
		if pkg=$(owner_of "/usr/src/$LEGACY_DKMS-$v/dkms.conf"); then
			error "The DKMS module $LEGACY_DKMS/$v was installed by the package $pkg."
			info "Remove that package with the package manager, then run this script again."
			exit "$EXIT_DEPENDENCY"
		fi
		PREV_DKMS+=("$v")
	done
	return 0
}

report_previous() {
	local x
	if ((${#PREV_UNITS[@]} + ${#PREV_FILES[@]} + ${#PREV_DKMS[@]} == 0)); then
		ok "No earlier workarounds found."
	else
		info "Earlier workarounds that conflict with this project:"
		for x in "${PREV_DKMS[@]}"; do
			info "  DKMS module   $LEGACY_DKMS/$x"
		done
		for x in "${PREV_UNITS[@]}"; do
			info "  systemd unit  $x"
		done
		for x in "${PREV_FILES[@]}"; do
			info "  file          $x"
		done
	fi
	for x in "${PREV_KEPT[@]}"; do
		warn "$x"
	done
}

unit_enabled_state() {
	local s
	if have_cmd systemctl; then
		s=$(sys systemctl is-enabled "$1" 2>/dev/null || true)
		[[ $s == enabled* ]] && { echo enabled; return; }
	elif compgen -G "$(rp "$LEGACY_UNIT_DIR")/*.wants/$1" >/dev/null; then
		echo enabled
		return
	fi
	echo disabled
}

remove_previous() {
	local unit state v src dest
	((${#PREV_UNITS[@]} + ${#PREV_FILES[@]} + ${#PREV_DKMS[@]} == 0)) && return 0
	info "Backup: $(backup_dir)"

	# Disable the units first (without stopping them: the running audio
	# session keeps working until the reboot).
	for unit in "${PREV_UNITS[@]}"; do
		state=$(unit_enabled_state "$unit")
		backup_index_add unit previous "$unit" "$state"
		if [[ $state == enabled ]]; then
			if have_cmd systemctl; then
				run systemctl disable "$unit" || warn "systemctl disable $unit failed"
			fi
		fi
		# Links that "systemctl disable" did not remove (or all of them
		# when there is no systemctl).
		local w
		if [[ $DRY_RUN != 1 ]] || ! have_cmd systemctl; then
			for w in "$(rp "$LEGACY_UNIT_DIR")"/*.wants/"$unit"; do
				[[ -L $w ]] && remove_path "${w#"$R"}"
			done
		fi
		backup_file previous "$LEGACY_UNIT_DIR/$unit"
		remove_path "$LEGACY_UNIT_DIR/$unit"
	done
	if ((${#PREV_UNITS[@]})) && have_cmd systemctl; then
		run systemctl daemon-reload || warn "systemctl daemon-reload failed"
	fi

	for v in "${PREV_DKMS[@]}"; do
		src=/usr/src/$LEGACY_DKMS-$v
		if [[ -d $(rp "$src") ]]; then
			dest=$(backup_dir)/dkms/$LEGACY_DKMS-$v
			if [[ $DRY_RUN == 1 ]]; then
				info "[dry-run] back up $src"
			else
				mkdir -p "$(rp "$dest")"
				cp -a "$(rp "$src")/." "$(rp "$dest")/"
			fi
			backup_index_add dkms previous "$LEGACY_DKMS" "$v" "dkms/$LEGACY_DKMS-$v"
		fi
		info "Removing DKMS module $LEGACY_DKMS/$v"
		dkms_do remove "$LEGACY_DKMS/$v" --all || warn "dkms remove $LEGACY_DKMS/$v failed"
		[[ -d $(rp "$src") ]] && remove_tree "$src"
	done

	local f
	for f in "${PREV_FILES[@]}"; do
		backup_file previous "$f"
		remove_path "$f"
	done
	CHANGED=1
}

# --- settings that are only reported ------------------------------------

declare -a SUSPICIOUS=()

suspect() {
	SUSPICIOUS+=("$1")
}

# scan_modprobe_lines FILE: module options that change which audio driver
# or topology is used.
scan_modprobe_lines() {
	local file=$1 n=0 line norm
	while IFS= read -r line; do
		n=$((n + 1))
		norm=${line%%#*}
		norm=${norm//-/_}
		[[ $norm =~ ^[[:space:]]*$ ]] && continue
		if [[ $norm =~ ^[[:space:]]*blacklist[[:space:]]+(snd_hda_intel|snd_sof[a-z_]*|snd_soc_skl_hda_dsp|snd_hda_codec_alc269|snd_hda_codec_realtek[a-z_]*|snd_soc_max98390|max98390[a-z_]*)[[:space:]]*$ ]] ||
			[[ $norm =~ ^[[:space:]]*options[[:space:]]+snd[[:space:]].*slots= ]] ||
			[[ $norm =~ ^[[:space:]]*options[[:space:]]+(snd_hda_intel|snd_sof[a-z_]*|snd_intel_dspcfg|snd_soc_skl_hda_dsp|snd_hda_codec[a-z_0-9]*)[[:space:]] ]] ||
			[[ $norm =~ ^[[:space:]]*(install|remove|softdep)[[:space:]]+(snd_[a-z_0-9]*|max98390[a-z_]*)[[:space:]] ]]; then
			suspect "${file#"$R"}:$n: ${line}"
		fi
	done <"$file"
}

scan_suspicious() {
	local f real line n kept
	SUSPICIOUS=()
	for f in "$(rp /etc/modprobe.d)"/*.conf "$(rp /run/modprobe.d)"/*.conf; do
		[[ -f $f ]] || continue
		[[ ${f#"$R"} == "$MODPROBE_DEST" ]] && continue
		# Already handled as an earlier workaround.
		for kept in "${PREV_FILES[@]}"; do
			[[ ${f#"$R"} == "$kept" ]] && continue 2
		done
		scan_modprobe_lines "$f"
	done

	for f in "$(rp /etc/modules-load.d)"/*.conf; do
		[[ -f $f ]] || continue
		for kept in "${PREV_FILES[@]}"; do
			[[ ${f#"$R"} == "$kept" ]] && continue 2
		done
		n=0
		while IFS= read -r line; do
			n=$((n + 1))
			[[ ${line//-/_} =~ ^[[:space:]]*(snd_|max98390) ]] &&
				suspect "${f#"$R"}:$n: $line"
		done <"$f"
	done

	real=$(rp /proc/cmdline)
	if [[ -r $real ]]; then
		for line in $(<"$real"); do
			case ${line//-/_} in
			snd_intel_dspcfg.* | snd_sof* | snd_hda_intel.* | snd.* | modprobe.blacklist=*snd*)
				suspect "kernel command line: $line" ;;
			esac
		done
	fi

	for f in "$(rp "$LEGACY_UNIT_DIR")"/*.service; do
		[[ -f $f ]] || continue
		[[ -n ${LEGACY_UNITS[${f##*/}]:-} ]] && continue
		if grep -Eq 'hda-verb|max98390|/new_device|alsactl[[:space:]]+init' "$f"; then
			suspect "${f#"$R"}: systemd unit that touches the sound hardware"
		fi
	done

	for f in "$(rp /etc/pipewire)"/*.conf.d/*.conf "$(rp /etc/pipewire)"/*.conf \
		"$(rp /etc/wireplumber)"/wireplumber.conf.d/*.conf \
		"$(rp /etc/wireplumber)"/*.lua.d/*.lua; do
		[[ -f $f ]] || continue
		[[ ${f#"$R"} == "$PW_DEST" || ${f#"$R"} == "$WP_DEST" || ${f#"$R"} == "$WP04_DEST" ]] && continue
		scan_rate_settings "$f" "system-wide"
	done

	for line in $(dkms_other_audio_modules); do
		suspect "DKMS module $line: another audio driver built with DKMS"
	done

	# Modules of the earlier driver that DKMS does not manage (the ones it
	# manages go with "dkms remove"). A module under kernel/ is the
	# kernel's own driver, not a workaround.
	local managed
	managed=$(find "$(rp /var/lib/dkms)" -path "*/$KVER/*" -name 'snd-hda-scodec-max98390*' \
		-printf '%f\n' 2>/dev/null || true)
	while IFS= read -r f; do
		[[ -n $f ]] || continue
		[[ ${f#"$(rp "/lib/modules/$KVER")"} == /kernel/* ]] && continue
		grep -qxF "${f##*/}" <<<"$managed" && continue
		suspect "${f#"$R"}: MAX98390 HDA module not installed through DKMS"
	done < <(find "$(rp "/lib/modules/$KVER")" -name 'snd-hda-scodec-max98390*' 2>/dev/null)
	return 0
}

dkms_other_audio_modules() {
	have_cmd dkms || return 0
	sys dkms status 2>/dev/null | sed -n -E 's#^([^/, ]+)[/, ].*#\1#p' | sort -u |
		grep -E 'max98390|snd|sof|alc2|hda|audio' |
		grep -vx -e "$GB4_NAME" -e "$LEGACY_DKMS" || true
}

# scan_rate_settings FILE LABEL: list lines that set sample rates or keep
# devices from suspending.
RATE_KEYS='default\.clock\.(rate|allowed-rates|force-rate)|clock\.force-rate|audio\.(rate|allowed-rates)|session\.suspend-timeout-seconds|api\.alsa\.headroom'
scan_rate_settings() {
	local file=$1 label=$2 n=0 line
	while IFS= read -r line; do
		n=$((n + 1))
		[[ $line =~ ^[[:space:]]*# ]] && continue
		if [[ $line =~ ($RATE_KEYS) ]]; then
			suspect "${file#"$R"}:$n ($label): ${line#"${line%%[![:space:]]*}"}"
		fi
	done <"$file"
}

report_suspicious() {
	local x
	((${#SUSPICIOUS[@]} == 0)) && return 0
	warn "These settings may affect audio on this machine. They were not changed;"
	warn "review them and remove what is no longer needed:"
	for x in "${SUSPICIOUS[@]}"; do
		info "  $x"
	done
}

# user_overrides MOVE: PipeWire and WirePlumber files of the user that
# override the system-wide settings this project installs. They are listed;
# with MOVE set to 1 (--move-user-overrides), or when the user agrees at
# the prompt, they are moved into the backup, which uninstall.sh puts back.
declare -a USER_OVERRIDES=()
user_overrides() {
	local move=$1 user home f found=() files=() line n hit answer
	USER_OVERRIDES=()
	user=$(target_user) || return 0
	home=$(user_home "$user") || return 0
	for f in "$(rp "$home")"/.config/pipewire/pipewire.conf \
		"$(rp "$home")"/.config/pipewire/*.conf.d/*.conf \
		"$(rp "$home")"/.config/wireplumber/wireplumber.conf \
		"$(rp "$home")"/.config/wireplumber/wireplumber.conf.d/*.conf \
		"$(rp "$home")"/.config/wireplumber/*.lua.d/*.lua; do
		[[ -f $f ]] || continue
		n=0 hit=0
		while IFS= read -r line; do
			n=$((n + 1))
			[[ $line =~ ^[[:space:]]*(#|--) ]] && continue
			if [[ $line =~ ($RATE_KEYS) ]]; then
				found+=("${f#"$R"}:$n: ${line#"${line%%[![:space:]]*}"}")
				hit=1
			fi
		done <"$f"
		((hit)) && files+=("${f#"$R"}")
	done
	((${#found[@]} == 0)) && return 0
	USER_OVERRIDES=("${files[@]}")
	warn "Settings in the home directory of $user override the system-wide"
	warn "configuration of this project (files in ~/.config are read last):"
	for line in "${found[@]}"; do
		info "  $line"
	done
	info "audio.rate / default.clock.rate fix the rate and stop the headphone"
	info "output from following the stream rate; audio.allowed-rates and"
	info "default.clock.allowed-rates replace the lists set here; a"
	info "session.suspend-timeout-seconds of 0 keeps the codec and the speaker"
	info "amplifiers powered while idle."

	if [[ $move != 1 ]]; then
		# Moving files out of a home directory is never done on --yes
		# alone; it needs this explicit answer or --move-user-overrides.
		if [[ $DRY_RUN != 1 ]] && { : </dev/tty; } 2>/dev/null; then
			printf 'Move these %d file(s) into the backup of %s? (uninstall.sh puts them back) [y/N] ' \
				"${#files[@]}" "$GB4_NAME" >/dev/tty
			read -r answer </dev/tty || answer=
			[[ $answer == [Yy]* ]] && move=1
		fi
	fi
	if [[ $move != 1 ]]; then
		info "These files were not changed. \"install.sh --move-user-overrides\" moves"
		info "them into the backup of this project."
		return 0
	fi
	for f in "${files[@]}"; do
		backup_file user "$f"
		remove_path "$f" "(moved into $(backup_dir))"
	done
	info "Restart the audio session of $user (or log out and in) to apply this."
}
