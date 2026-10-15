# SPDX-License-Identifier: GPL-2.0-only
#
# Apply the monitor.alsa.rules of the WirePlumber 0.5 drop-in (read as JSON
# from "spa-json-dump" on stdin) to the properties of the outputs of the
# Galaxy Book4 Ultra sound card, the way PipeWire's pw_conf_match_rules()
# does, and check the resulting sample rate settings.
#
# Matching: every key of a match object must match; a value starting with
# "!" negates, "~" starts an extended regular expression (searched, as
# regexec() does), anything else must be equal; null matches a missing
# property. Every matching rule applies, in order.

import json
import re
import sys

COMPONENTS = ("HDA:8086281d,80860101,00100000 HDA:10ec0298,144dc1d8,00100103 "
              "cfg-dmics:2 iec61937-pcm:5,4,3,0,0")
CARD = {
    "api.alsa.card.name": "sof-hda-dsp",
    "alsa.components": COMPONENTS,
}


def node(profile, device="0", stream="playback", **extra):
    props = dict(CARD)
    props.update({
        "device.profile.name": profile,
        "alsa.device": device,
        "api.alsa.pcm.stream": stream,
    })
    props.update(extra)
    return props


def value_matches(want, have):
    if want is None:
        return have is None
    want = str(want)
    success = False
    skip = 0
    if want.startswith("!"):
        success = True
        skip = 1
    if have is not None:
        if want[skip:].startswith("~"):
            if re.search(want[skip + 1:], have):
                success = not success
        elif have == want[skip:]:
            success = not success
    return success


def apply_rules(rules, props):
    props = dict(props)
    for rule in rules:
        if any(all(value_matches(v, props.get(k)) for k, v in m.items())
               for m in rule.get("matches", [])):
            props.update(rule.get("actions", {}).get("update-props", {}))
    return props


HP = [44100, 48000, 96000, 192000]
CASES = [
    ("headphones", node("HiFi: Headphones: sink"), {"audio.allowed-rates": HP, "audio.rate": None}),
    ("speaker", node("HiFi: Speaker: sink"), {"audio.allowed-rates": [48000], "audio.rate": 48000}),
    ("pro audio", node("pro-output-0", **{"device.profile.pro": "true"}),
     {"audio.allowed-rates": [48000], "audio.rate": None}),
    ("unknown analog profile", node("HiFi: Line Out: sink"), {"audio.allowed-rates": [48000]}),
    ("HDMI 1", node("HiFi: HDMI1: sink", device="3"), {"audio.allowed-rates": None, "audio.rate": None}),
    ("HDMI pro", node("pro-output-5", device="5"), {"audio.allowed-rates": None}),
    ("jack microphone", node("HiFi: Mic2: source", stream="capture"), {"audio.allowed-rates": None}),
    ("other card", dict(node("HiFi: Headphones: sink"), **{
        "api.alsa.card.name": "HDA NVidia", "alsa.components": "HDA:10de0097,10de0000,00100100"}),
     {"audio.allowed-rates": None, "audio.rate": None}),
]


def main():
    conf = json.load(sys.stdin)
    rules = conf["monitor.alsa.rules"]
    failed = 0
    for name, props, want in CASES:
        got = apply_rules(rules, props)
        for key, value in want.items():
            if got.get(key) != value:
                print(f"FAIL {name}: {key} is {got.get(key)!r}, expected {value!r}")
                failed += 1
    if failed:
        sys.exit(1)
    print(f"{len(CASES)} cases ok")


main()
