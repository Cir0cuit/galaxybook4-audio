# shellcheck shell=bash disable=SC2034
# SPDX-License-Identifier: GPL-2.0-only
#
# Live reload of the audio stack (--reload): stop the audio session,
# unload the SOF driver stack and the amplifier drivers, load the new
# driver, load SOF again with the new topology and restart the session.
# If anything fails, the stack is loaded again with the previous settings.

USER_AUDIO_UNITS=(pipewire.socket pipewire-pulse.socket pipewire.service
	pipewire-pulse.service wireplumber.service)
SYSTEM_AUDIO_UNITS=(alsa-state.service alsa-restore.service)
OLD_AMP_MODULES=(snd_hda_scodec_max98390_i2c snd_hda_scodec_max98390)
SOF_FALLBACK_MODULES=(snd_soc_skl_hda_dsp snd_sof_probes snd_sof_pci_intel_mtl
	snd_sof_intel_hda_generic soundwire_intel snd_sof_intel_hda_sdw_bpt
	snd_sof_intel_hda_common snd_sof_intel_hda snd_sof_pci snd_sof)
SOF_PCI_MODULE_DEFAULT=snd_sof_pci_intel_mtl
CARD_TIMEOUT=${GB4_CARD_TIMEOUT:-20}

declare -a STOPPED_USER_UNITS=() STOPPED_SYSTEM_UNITS=()
RELOAD_USER='' USER_CTL_METHOD='' SOF_PCI_MODULE='' RELOAD_PCI=''

# --- the user's audio session -------------------------------------------

user_ctl() {
	local uid
	if [[ $USER_CTL_METHOD == machine ]]; then
		sys systemctl --user -M "$RELOAD_USER@" "$@"
	else
		uid=$(user_uid "$RELOAD_USER")
		sys runuser -u "$RELOAD_USER" -- env XDG_RUNTIME_DIR="/run/user/$uid" \
			DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
			systemctl --user "$@"
	fi
}

stop_user_audio() {
	local unit
	RELOAD_USER=$(target_user) || {
		warn "No user given (run with sudo, or pass --user NAME); the audio session is not restarted."
		return 0
	}
	if sys systemctl --user -M "$RELOAD_USER@" show-environment >/dev/null 2>&1; then
		USER_CTL_METHOD=machine
	else
		USER_CTL_METHOD=runuser
	fi
	for unit in "${USER_AUDIO_UNITS[@]}"; do
		user_ctl is-active --quiet "$unit" 2>/dev/null && STOPPED_USER_UNITS+=("$unit")
	done
	((${#STOPPED_USER_UNITS[@]})) || return 0
	info "Stopping the audio session of $RELOAD_USER: ${STOPPED_USER_UNITS[*]}"
	user_ctl stop "${STOPPED_USER_UNITS[@]}" || warn "stopping the audio session failed"
}

start_user_audio() {
	((${#STOPPED_USER_UNITS[@]})) || return 0
	info "Starting the audio session of $RELOAD_USER"
	user_ctl start "${STOPPED_USER_UNITS[@]}" || warn "starting the audio session failed"
	STOPPED_USER_UNITS=()
}

stop_system_audio() {
	local unit
	for unit in "${SYSTEM_AUDIO_UNITS[@]}"; do
		if sys systemctl is-active --quiet "$unit" 2>/dev/null; then
			STOPPED_SYSTEM_UNITS+=("$unit")
			sys systemctl stop "$unit" || warn "systemctl stop $unit failed"
		fi
	done
}

start_system_audio() {
	local unit
	for unit in "${STOPPED_SYSTEM_UNITS[@]}"; do
		sys systemctl start "$unit" || warn "systemctl start $unit failed"
	done
	STOPPED_SYSTEM_UNITS=()
}

# sound_device_users: processes that still have a sound device open.
sound_device_users() {
	local fd target pid
	declare -A pids=()
	for fd in "$(rp /proc)"/[0-9]*/fd/*; do
		target=$(readlink "$fd" 2>/dev/null) || continue
		[[ $target == /dev/snd/pcm* || $target == /dev/snd/control* || $target == /dev/snd/hw* ]] || continue
		pid=${fd#"$(rp /proc)"/}
		pid=${pid%%/*}
		pids[$pid]=1
	done
	for pid in "${!pids[@]}"; do
		printf '%s (%s)\n' "$pid" "$(cat "$(rp "/proc/$pid/comm")" 2>/dev/null)"
	done
}

# --- kernel modules -----------------------------------------------------

module_loaded() {
	[[ -d $(rp "/sys/module/$1") ]]
}

declare -A MOD_USERS=()
read_module_table() {
	local name users
	MOD_USERS=()
	[[ -r $(rp /proc/modules) ]] || return 1
	while read -r name _ _ users _; do
		users=${users//,/ }
		[[ $users == - ]] && users=
		MOD_USERS[$name]=$users
	done <"$(rp /proc/modules)"
}

# Modules depending on MODULE come before it.
declare -A _visited=()
declare -a UNLOAD_ORDER=()
_visit_module() {
	local m=$1 u
	[[ -n ${_visited[$m]:-} ]] && return 0
	_visited[$m]=1
	for u in ${MOD_USERS[$m]:-}; do
		[[ $u == \[*\] ]] && continue
		_visit_module "$u"
	done
	UNLOAD_ORDER+=("$m")
}

# sof_unload_order: the SOF stack modules in a safe unload order, computed
# from the drivers bound below the audio controller and from /proc/modules.
sof_unload_order() {
	local pci=$1 d mod
	_visited=() UNLOAD_ORDER=()
	if ! read_module_table || [[ -z ${MOD_USERS[snd_sof]+x} ]]; then
		UNLOAD_ORDER=("${SOF_FALLBACK_MODULES[@]}")
		return 0
	fi
	# Machine driver and other drivers of devices below the controller,
	# except the codec drivers, which stay loaded and bind again.
	for d in "$(rp "/sys/bus/pci/devices/$pci")"/*/driver; do
		[[ -e $d/module ]] || continue
		mod=$(basename "$(readlink -f "$d/module")")
		[[ $mod == snd_hda_codec* || $mod == snd_soc_dmic ]] && continue
		_visit_module "$mod"
	done
	_visit_module snd_sof
}

unload_module() {
	module_loaded "$1" || return 0
	info "unload     $1"
	sys modprobe -r "$1" 2>/dev/null || sys rmmod "$1"
}

load_module() {
	info "load       $*"
	sys modprobe "$@"
}

# The amplifier I2C clients that the earlier workaround created from user
# space on the bus of the ACPI device.
remove_user_i2c_clients() {
	local node bus addr dev
	node=$(readlink -f "$(rp "/sys/bus/acpi/devices/$HW_ACPI_AMP")/physical_node" 2>/dev/null) || return 0
	[[ -n $node ]] || return 0
	bus=$(basename "$(dirname "$node")")
	[[ $bus == i2c-[0-9]* ]] || return 0
	for addr in 39 3c 3d; do
		dev=$(rp "/sys/bus/i2c/devices/${bus#i2c-}-00$addr")
		[[ -e $dev ]] || continue
		info "delete I2C client ${bus#i2c-}-00$addr"
		echo "0x$addr" >"$(rp "/sys/bus/i2c/devices/$bus")/delete_device" ||
			warn "could not delete I2C client 0x$addr"
	done
}

card_ready() {
	grep -q 'sof-hda-dsp' "$(rp /proc/asound/cards)" 2>/dev/null &&
		[[ -e $(rp /sys/bus/hdaudio/devices/ehdaudio0D0) ]]
}

wait_for_card() {
	local i
	have_cmd udevadm && sys udevadm settle --timeout="$CARD_TIMEOUT" 2>/dev/null
	for ((i = 0; i < CARD_TIMEOUT * 2; i++)); do
		card_ready && return 0
		sleep 0.5
	done
	return 1
}

unload_sof_stack() {
	local m
	sof_unload_order "$1"
	for m in "${UNLOAD_ORDER[@]}"; do
		unload_module "$m" || return 1
	done
	! module_loaded snd_sof
}

# load_sof_previous_config: load SOF with every modprobe.d file except the
# one of this project, i.e. with the stock topology.
load_sof_previous_config() {
	local tmp d f
	tmp=$(mktemp -d)
	for d in /usr/lib/modprobe.d /lib/modprobe.d /usr/local/lib/modprobe.d /run/modprobe.d /etc/modprobe.d; do
		for f in "$(rp "$d")"/*.conf; do
			[[ -f $f && ${f##*/} != "$GB4_NAME.conf" ]] && cp -f "$f" "$tmp/"
		done
	done
	sys modprobe -C "$tmp" "$SOF_PCI_MODULE"
	local rc=$?
	rm -rf "$tmp"
	return "$rc"
}

reload_rollback() {
	warn "The reload failed; loading the audio stack again with the previous settings."
	if module_loaded "$SOF_PCI_MODULE" && wait_for_card; then
		:
	else
		unload_sof_stack "$RELOAD_PCI" || true
		load_sof_previous_config || true
		if wait_for_card; then
			warn "Audio runs with the stock topology until the next reboot."
		else
			error "The sound card did not come back. Reboot to restore audio."
		fi
	fi
	start_system_audio
	start_user_audio
}

# reload_audio MODE: MODE is "install" (load the new driver) or
# "uninstall" (load the stack without it).
reload_audio() {
	local mode=$1 holders line
	if [[ $DRY_RUN == 1 ]]; then
		info "[dry-run] reload the audio drivers and restart the audio session"
		return 0
	fi
	RELOAD_PCI=$(hda_pci_device) || die "$EXIT_HARDWARE" "Audio controller not found."
	SOF_PCI_MODULE=$SOF_PCI_MODULE_DEFAULT
	if [[ -e $(rp "/sys/bus/pci/devices/$RELOAD_PCI/driver/module") ]]; then
		SOF_PCI_MODULE=$(basename "$(readlink -f "$(rp "/sys/bus/pci/devices/$RELOAD_PCI/driver/module")")")
	fi
	if [[ $SOF_PCI_MODULE != snd_sof_pci_intel_* ]]; then
		error "The audio controller is driven by $SOF_PCI_MODULE, not by SOF."
		info "Reboot instead of reloading."
		return 1
	fi

	stop_user_audio
	stop_system_audio
	holders=$(sound_device_users)
	if [[ -n $holders ]]; then
		error "These programs still use the sound card:"
		while IFS= read -r line; do info "  $line"; done <<<"$holders"
		info "Close them and run with --reload again, or reboot."
		start_system_audio
		start_user_audio
		return 1
	fi

	if ! unload_sof_stack "$RELOAD_PCI"; then
		error "Could not unload the SOF driver stack."
		reload_rollback
		return 1
	fi

	remove_user_i2c_clients
	local m
	for m in "${OLD_AMP_MODULES[@]}" "$MODULE_NAME"; do
		unload_module "$m" || warn "could not unload $m"
	done

	if [[ $mode == install ]]; then
		if ! load_module "$MODULE_NAME"; then
			error "Loading $MODULE_NAME failed."
			reload_rollback
			return 1
		fi
	elif [[ -n ${RELOAD_EXTRA_MODULES:-} ]]; then
		# shellcheck disable=SC2086
		load_module -a $RELOAD_EXTRA_MODULES || warn "loading $RELOAD_EXTRA_MODULES failed"
	fi

	if ! load_module "$SOF_PCI_MODULE" || ! wait_for_card; then
		error "The sound card did not come up with the new settings."
		reload_rollback
		return 1
	fi
	ok "The sound card is up."
	start_system_audio
	start_user_audio
	return 0
}
