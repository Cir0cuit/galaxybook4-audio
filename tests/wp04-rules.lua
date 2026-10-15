-- SPDX-License-Identifier: GPL-2.0-only
--
-- Load the WirePlumber 0.4 rule file given as the first argument the way
-- WirePlumber 0.4 does (after 50-alsa-config.lua has created
-- alsa_monitor.rules), apply its rules to the properties of the outputs
-- of the Galaxy Book4 Ultra sound card, and check the resulting sample
-- rate settings.
--
-- Matching as in WirePlumber 0.4 (alsa.lua, rulesApplyProperties): a rule
-- applies when all constraints of one of its "matches" entries hold;
-- "equals" compares strings, "matches" is a glob (GPatternSpec: "*" and
-- "?"). Every matching rule applies, in order.

alsa_monitor = { rules = { { matches = { { { "device.name", "matches", "alsa_card.*" } } },
  apply_properties = { ["api.alsa.use-acp"] = true } } } }

dofile(arg[1])

local function glob(pattern, s)
  local p = pattern:gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".")
  return s:match("^" .. p .. "$") ~= nil
end

local function holds(c, props)
  local have = props[c[1]]
  if have == nil then
    return false
  end
  if c[2] == "equals" or c[2] == "=" then
    return tostring(have) == tostring(c[3])
  elseif c[2] == "matches" or c[2] == "#" then
    return glob(c[3], tostring(have))
  end
  error("verb not handled by this test: " .. c[2])
end

local function apply(props)
  local out = {}
  for k, v in pairs(props) do
    out[k] = v
  end
  for _, r in ipairs(alsa_monitor.rules) do
    for _, m in ipairs(r.matches) do
      local all = true
      for _, c in ipairs(m) do
        if not holds(c, props) then
          all = false
        end
      end
      if all then
        for k, v in pairs(r.apply_properties or {}) do
          out[k] = v
        end
        break
      end
    end
  end
  return out
end

local components = "HDA:8086281d,80860101,00100000 HDA:10ec0298,144dc1d8,00100103 " ..
  "cfg-dmics:2 iec61937-pcm:5,4,3,0,0"

local function node(profile, device, stream)
  return {
    ["device.name"] = "alsa_card.pci-0000_00_1f.3-platform-skl_hda_dsp_generic",
    ["api.alsa.card.name"] = "sof-hda-dsp",
    ["alsa.components"] = components,
    ["device.profile.name"] = profile,
    ["alsa.device"] = device or "0",
    ["api.alsa.pcm.stream"] = stream or "playback",
  }
end

local other = node("HiFi: Headphones: sink")
other["api.alsa.card.name"] = "HDA NVidia"
other["alsa.components"] = "HDA:10de0097,10de0000,00100100"

local hp = "44100,48000,96000,192000"
local cases = {
  { "headphones", node("HiFi: Headphones: sink"), { ["audio.allowed-rates"] = hp, ["audio.rate"] = "nil" } },
  { "speaker", node("HiFi: Speaker: sink"), { ["audio.allowed-rates"] = "48000", ["audio.rate"] = "48000" } },
  { "pro audio", node("pro-output-0"), { ["audio.allowed-rates"] = "48000", ["audio.rate"] = "nil" } },
  { "unknown analog profile", node("HiFi: Line Out: sink"), { ["audio.allowed-rates"] = "48000" } },
  { "HDMI 1", node("HiFi: HDMI1: sink", "3"), { ["audio.allowed-rates"] = "nil", ["audio.rate"] = "nil" } },
  { "jack microphone", node("HiFi: Mic2: source", "0", "capture"), { ["audio.allowed-rates"] = "nil" } },
  { "other card", other, { ["audio.allowed-rates"] = "nil", ["audio.rate"] = "nil" } },
}

local failed = 0
for _, case in ipairs(cases) do
  local got = apply(case[2])
  for k, want in pairs(case[3]) do
    local v = tostring(got[k])
    if v ~= want then
      print(string.format("FAIL %s: %s is %s, expected %s", case[1], k, v, want))
      failed = failed + 1
    end
  end
end
if failed > 0 then
  os.exit(1)
end
print(#cases .. " cases ok")
