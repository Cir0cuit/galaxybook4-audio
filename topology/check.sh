#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0
#
# Decode a Galaxy Book4 Ultra SOF topology with "alsatplg -d" and check that
# it is what build.sh is meant to produce:
#
#   - PCM devices: 0 "HDA Analog", 3 "HDMI1", 4 "HDMI2", 5 "HDMI3",
#     6 "DMIC Raw", and no others (the stock "Deepbuffer HDA Analog" PCM 31
#     is gone);
#   - "HDA Analog" playback rates exactly 44100, 48000, 96000, 192000 and
#     capture rates exactly 44100, 48000, formats S16_LE and S32_LE, two
#     channels, no rate_min/rate_max clamp;
#   - the analog pipelines (pipeline.0 to pipeline.3) set
#     SOF_TKN_SCHED_USE_CHAIN_DMA (token 209) to 1, and the analog routes
#     connect the host copiers straight to the HDA "Analog" DAI copiers;
#   - every other object (DMIC, HDMI, shared virtual widgets, DMIC controls,
#     their tuples, data and routes) is identical to the stock
#     sof-hda-generic-2ch.tplg built from the same SOF release, and no DMIC or
#     HDMI object of the stock topology is missing;
#   - the topology carries SOF ABI 3:29:1.
#
# The stock reference is taken from --stock, or from the installed
# distribution file when it is the sof-bin v2025.12.2 build. Without either,
# the DMIC/HDMI objects are compared against a pinned digest of the stock
# objects, which is only valid for the libatopology 1.2.16 decoder. A
# reference file can be produced with "build.sh --verify-stock --output FILE".
#
# Decoding needs alsa-lib (libatopology) 1.2.16 or later: the 1.2.11 and
# 1.2.14 decoders abort on this topology, and 1.2.14 also on the stock one.
#
# Usage: check.sh [--stock STOCK.tplg[.xz|.zst] | --no-stock] [TOPOLOGY.tplg]
#   --stock FILE  compare the DMIC/HDMI objects with this stock topology
#   --no-stock    use only the pinned digest, even if a stock file is installed
# Exit status 0 when every check passes, 1 otherwise.

set -euo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
readonly SCRIPT_DIR
readonly STOCK_NAME=sof-hda-generic-2ch
# sha256 of the uncompressed sof-hda-generic-2ch.tplg in sof-bin v2025.12.2
readonly STOCK_SHA256=0d0dbc484d788adfbe383edef946bdcabfadb7dbdcd7a86914b73c87dfb0d10d
# sha256 of the normalised DMIC/HDMI objects of that file (see shared_digest),
# as decoded by libatopology 1.2.16
readonly SHARED_DIGEST=16e798daf70e1f9c0f84d8856b185a1363d230bbb03d7ef45d20b8a36b11e40a
ALSATPLG=${ALSATPLG:-alsatplg}

# Objects of this topology that are allowed to differ from the stock file.
export ANALOG_RE='^(host-copier\.0\.(playback|capture)|dai-copier\.HDA\.Analog\.(playback|capture)|pipeline\.[0-3]|HDA Analog|Analog|Analog Playback|Analog Capture)(:tuple0)?$'
# Objects of the stock file that this topology drops: the analog mixer, EQ,
# DRC and gain stages, the analog capture pipeline 4 and the deep buffer.
export STOCK_ANALOG_RE='^((gain|mixin|mixout|eqiir|eqfir|drc)\.(1|2|4|15)\.1|module-copier\.4\.2|host-copier\.31\.playback|pipeline\.(4|15))(:tuple0)?$|^(Pre|Post) Mixer |^Analog Capture IIR Eq|^Deepbuffer HDA Analog'

FAILED=0
WORK=
LIBATOPOLOGY=

die() {
	printf 'check.sh: error: %s\n' "$*" >&2
	exit 1
}

pass() {
	printf 'ok      %s\n' "$*"
}

fail() {
	printf 'FAILED  %s\n' "$*"
	FAILED=1
}

# Prints a .tplg, .tplg.xz or .tplg.zst file uncompressed.
uncompressed() {
	case $1 in
	*.xz) xz -dc "$1" ;;
	*.zst) zstd -qdc "$1" ;;
	*) cat "$1" ;;
	esac
}

# Turns "alsatplg -d" output into one line per value:
#   <section>|<object>|<path below the object>|<value>
# Keys written with dots ("pcm.playback.capabilities", which the decoder uses
# when a block has a single child) are split, and the ordering numbers of
# tuple groups ("01_word") are dropped, so that the same object prints the
# same way whatever surrounds it. Quoted values spanning several lines are
# joined. Graph routes become "SectionGraph|<pipeline index>|route|<line>".
flatten() {
	awk '
	function push_tokens(s,    n, i, c, q, t) {
		n = length(s); q = 0; t = ""
		for (i = 1; i <= n; i++) {
			c = substr(s, i, 1)
			if (q) {
				t = t c
				if (c == "\x27") { q = 0 }
				continue
			}
			if (c == "\x27") { q = 1; t = t c; continue }
			if (c ~ /[ \t\n=;,]/) {
				if (t != "") { tok[++ntok] = t; t = "" }
				continue
			}
			if (c ~ /[{}\[\]]/) {
				if (t != "") { tok[++ntok] = t; t = "" }
				tok[++ntok] = c
				continue
			}
			t = t c
		}
		if (t != "") tok[++ntok] = t
	}
	# Splits key k on dots outside quotes into comp[1..n]; returns n.
	function split_key(k,    n, i, c, q, t) {
		n = 0; q = 0; t = ""
		for (i = 1; i <= length(k); i++) {
			c = substr(k, i, 1)
			if (c == "\x27") q = !q
			if (c == "." && !q) { comp[++n] = t; t = ""; continue }
			t = t c
		}
		comp[++n] = t
		return n
	}
	function unquote(s) {
		gsub(/\x27/, "", s)
		return s
	}
	function emit(path, value,    n, i, sec, obj, rest) {
		n = split(path, part, SUBSEP)
		sec = part[1]; obj = (n >= 2) ? unquote(part[2]) : ""
		rest = ""
		for (i = 3; i <= n; i++) {
			# "01_word": the number only orders the tuple groups
			if (part[i] ~ /^[0-9]+_[a-z]+$/) sub(/^[0-9]+_/, "", part[i])
			rest = rest (i > 3 ? "." : "") part[i]
		}
		gsub(/\n[ \t]*/, "", value)
		if (sec == "SectionGraph") {
			if (part[3] == "index") { gidx[obj] = value; return }
			groute[obj, ++gn[obj]] = value
			return
		}
		print sec "|" obj "|" rest "|" value
	}
	{ buf = buf $0 "\n" }
	END {
		push_tokens(buf)
		depth = 0; arr[0] = 0; base[0] = ""
		for (i = 1; i <= ntok; i++) {
			t = tok[i]
			if (t == "}" || t == "]") { depth--; continue }
			if (arr[depth]) {
				key = "#" (++idx[depth])
				nk = 1; comp[1] = key
			} else {
				nk = split_key(t)
				i++
			}
			path = base[depth]
			for (j = 1; j <= nk; j++)
				path = (path == "" ? comp[j] : path SUBSEP comp[j])
			v = arr[depth] ? t : tok[i]
			if (v == "{" || v == "[") {
				depth++
				base[depth] = path; arr[depth] = (v == "["); idx[depth] = 0
				continue
			}
			emit(path, v)
		}
		for (s in gidx)
			for (j = 1; j <= gn[s]; j++)
				print "SectionGraph|" gidx[s] "|route|" unquote(groute[s, j])
	}'
}

# Prints the value at <section>|<object>|<path>, or nothing.
value_of() {
	awk -F'|' -v s="$2" -v o="$3" -v p="$4" \
		'$1 == s && $2 == o && $3 == p { sub(/^[^|]*\|[^|]*\|[^|]*\|/, ""); print; exit }' "$1"
}

# Lines of a flattened topology that belong to DMIC/HDMI and shared objects,
# i.e. everything except the analog objects of this topology and the analog
# objects dropped from the stock one. Routes are kept when neither end is
# such an object.
shared_lines() {
	awk -F'|' '
	function analog(name) {
		return name ~ ENVIRON["ANALOG_RE"] || name ~ ENVIRON["STOCK_ANALOG_RE"]
	}
	$1 == "SectionGraph" {
		n = split($4, ep, ", ")
		if (analog(ep[1]) || analog(ep[n])) next
		print; next
	}
	!analog($2) { print }
	' "$1" | sort
}

# Prints "<section>|<object>" for every object of a flattened topology.
objects() {
	awk -F'|' '$1 != "SectionGraph" { print $1 "|" $2 }' "$1" | sort -u
}

shared_digest() {
	shared_lines "$1" | sha256sum | awk '{ print $1 }'
}

decode() {
	local in=$1 name=$2

	uncompressed "$in" >"$WORK/$name.tplg" || die "cannot read $in"
	"$ALSATPLG" -d "$WORK/$name.tplg" -o "$WORK/$name.conf" >"$WORK/$name.log" 2>&1 || {
		cat "$WORK/$name.log" >&2
		die "alsatplg cannot decode $in (decoding needs libatopology 1.2.16 or later; this is ${LIBATOPOLOGY:-unknown})"
	}
	flatten <"$WORK/$name.conf" >"$WORK/$name.flat"
	[[ -s $WORK/$name.flat ]] || die "nothing decoded from $in"
}

check_pcms() {
	local f=$1 got want

	got=$(awk -F'|' '$1 == "SectionPCM" { n[$2] = 1; if ($3 == "id") id[$2] = $4 }
		END { for (p in n) print (p in id ? id[p] : 0) " " p }' "$f" | sort -n | paste -sd';')
	want='0 HDA Analog;3 HDMI1;4 HDMI2;5 HDMI3;6 DMIC Raw'
	if [[ $got == "$want" ]]; then
		pass "PCMs: $got"
	else
		fail "PCMs: expected '$want', found '$got'"
	fi
}

check_caps() {
	local f=$1 dir=$2 want_rates=$3 caps v

	caps=$(value_of "$f" SectionPCM 'HDA Analog' "pcm.$dir.capabilities")
	caps=${caps//\'/}
	if [[ -z $caps ]]; then
		fail "HDA Analog $dir: no capabilities"
		return
	fi
	v=$(value_of "$f" SectionPCMCapabilities "$caps" rates)
	if [[ $v == "'$want_rates'" ]]; then
		pass "HDA Analog $dir rates: $want_rates"
	else
		fail "HDA Analog $dir rates: expected '$want_rates', found $v"
	fi
	v=$(value_of "$f" SectionPCMCapabilities "$caps" formats)
	if [[ $v == "'S16_LE, S32_LE'" ]]; then
		pass "HDA Analog $dir formats: S16_LE, S32_LE"
	else
		fail "HDA Analog $dir formats: expected 'S16_LE, S32_LE', found $v"
	fi
	if [[ $(value_of "$f" SectionPCMCapabilities "$caps" channels_min) == 2 &&
		$(value_of "$f" SectionPCMCapabilities "$caps" channels_max) == 2 ]]; then
		pass "HDA Analog $dir channels: 2"
	else
		fail "HDA Analog $dir channels: expected 2"
	fi
	if [[ -n $(value_of "$f" SectionPCMCapabilities "$caps" rate_min)$(value_of "$f" SectionPCMCapabilities "$caps" rate_max) ]]; then
		fail "HDA Analog $dir: rate_min/rate_max set"
	else
		pass "HDA Analog $dir: no rate_min/rate_max clamp"
	fi
}

check_chain_dma() {
	local f=$1 p v

	for p in 0 1 2 3; do
		v=$(awk -F'|' -v o="pipeline.$p:tuple0" \
			'$1 == "SectionVendorTuples" && $2 == o && $3 ~ /(^|\.)token209$/ { print $4 }' "$f")
		if [[ $v == 1 ]]; then
			pass "pipeline.$p: use_chain_dma (token 209) = 1"
		else
			fail "pipeline.$p: use_chain_dma (token 209) is '${v:-unset}', expected 1"
		fi
	done
}

check_routes() {
	local f=$1 got want

	got=$(awk -F'|' '$1 == "SectionGraph" {
		re = ENVIRON["ANALOG_RE"]
		n = split($4, ep, ", "); if (ep[1] ~ re || ep[n] ~ re) print $4 }' "$f" |
		sort | paste -sd';')
	want='dai-copier.HDA.Analog.playback, , host-copier.0.playback;host-copier.0.capture, , dai-copier.HDA.Analog.capture'
	if [[ $got == "$want" ]]; then
		pass "analog routes: host copier <-> HDA Analog DAI copier, nothing in between"
	else
		fail "analog routes: expected '$want', found '$got'"
	fi
}

check_abi() {
	local v

	v=$(value_of "$1" SectionData manifest:data0 bytes)
	if [[ $v == "'03:00:1d:00:01:00'" ]]; then
		pass "SOF ABI 3:29:1"
	else
		fail "SOF ABI: expected '03:00:1d:00:01:00', found ${v:-nothing}"
	fi
}

# Finds a stock reference: the installed distribution file, if it is the
# sof-bin v2025.12.2 build.
find_stock() {
	local d f

	for d in /lib/firmware /usr/lib/firmware; do
		for f in "$d/intel/sof-ipc4-tplg/$STOCK_NAME.tplg"{,.xz,.zst}; do
			[[ -f $f ]] || continue
			if [[ $(uncompressed "$f" 2>/dev/null | sha256sum | awk '{ print $1 }') == "$STOCK_SHA256" ]]; then
				printf '%s\n' "$f"
				return 0
			fi
		done
	done
	return 1
}

check_shared() {
	local f=$1 stock=$2 digest missing

	digest=$(shared_digest "$f")
	if [[ -n $stock ]]; then
		decode "$stock" stock
		shared_lines "$WORK/stock.flat" >"$WORK/stock.shared"
		shared_lines "$f" >"$WORK/candidate.shared"
		comm -3 "$WORK/stock.shared" "$WORK/candidate.shared" |
			sed 's/^\t/candidate: /; t; s/^/stock:     /' >"$WORK/shared.diff"
		if [[ ! -s $WORK/shared.diff ]]; then
			pass "DMIC/HDMI objects and routes identical to $(basename "$stock")"
		else
			fail "DMIC/HDMI objects differ from $(basename "$stock")" \
				"($(wc -l <"$WORK/shared.diff") lines; first 40):"
			cut -c1-150 "$WORK/shared.diff" | sed -n '1,40s/^/        /p'
		fi
		missing=$(comm -23 <(objects "$WORK/stock.flat") <(objects "$f") |
			awk -F'|' '$2 !~ ENVIRON["STOCK_ANALOG_RE"]' |
			paste -sd';')
		if [[ -z $missing ]]; then
			pass "no DMIC/HDMI object of the stock topology is missing"
		else
			fail "objects missing compared with the stock topology: $missing"
		fi
		if [[ $digest != "$SHARED_DIGEST" ]]; then
			printf 'note    DMIC/HDMI digest %s (pinned %s)\n' "$digest" "$SHARED_DIGEST"
		fi
	else
		if [[ $LIBATOPOLOGY != 1.2.16 && $LIBATOPOLOGY != 1.2.16.* ]]; then
			fail "no stock topology to compare with, and the pinned digest needs libatopology 1.2.16; pass --stock FILE"
		elif [[ $digest == "$SHARED_DIGEST" ]]; then
			pass "DMIC/HDMI objects and routes match the pinned stock digest"
		else
			fail "DMIC/HDMI digest $digest differs from the pinned stock digest $SHARED_DIGEST"
		fi
	fi
}

usage() {
	sed -n 's/^# \{0,1\}//; /^Usage:/,/^Exit status/p' "${BASH_SOURCE[0]}"
}

TPLG=
STOCK=
NO_STOCK=0
while (($#)); do
	case $1 in
	--no-stock) NO_STOCK=1 ;;
	--stock)
		(($# >= 2)) || die "--stock needs a file"
		STOCK=$2
		shift
		;;
	-h | --help)
		usage
		exit 0
		;;
	-*) die "unknown option: $1" ;;
	*)
		[[ -z $TPLG ]] || die "only one topology can be checked"
		TPLG=$1
		;;
	esac
	shift
done
TPLG=${TPLG:-$SCRIPT_DIR/sof-hda-generic-2ch-galaxybook4.tplg}
[[ -f $TPLG ]] || die "$TPLG not found"
[[ -z $STOCK || -f $STOCK ]] || die "$STOCK not found"
command -v "$ALSATPLG" >/dev/null 2>&1 || die "alsatplg not found"
LIBATOPOLOGY=$("$ALSATPLG" --version 2>/dev/null | awk '/^libatopology version/ { v = $3 } END { print v }')
for tool in awk sort comm paste sha256sum; do
	command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
done

WORK=$(mktemp -d "${TMPDIR:-/tmp}/galaxybook4-tplg-check.XXXXXXXX")
trap 'rm -rf "$WORK"' EXIT

((NO_STOCK)) && [[ -n $STOCK ]] && die "--stock and --no-stock exclude each other"
if [[ -z $STOCK ]] && ((!NO_STOCK)); then
	STOCK=$(find_stock) || STOCK=
fi

printf 'checking %s\n' "$TPLG"
decode "$TPLG" candidate
F=$WORK/candidate.flat

check_abi "$F"
check_pcms "$F"
check_caps "$F" playback '44100, 48000, 96000, 192000'
check_caps "$F" capture '44100, 48000'
check_chain_dma "$F"
check_routes "$F"
check_shared "$F" "$STOCK"

if ((FAILED)); then
	printf 'RESULT: FAILED\n'
	exit 1
fi
printf 'RESULT: all checks passed\n'
