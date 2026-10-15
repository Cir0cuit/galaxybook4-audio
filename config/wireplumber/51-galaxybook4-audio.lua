-- galaxybook4-audio: Samsung Galaxy Book4 Ultra audio (WirePlumber 0.4)
--
-- WirePlumber 0.4 reads Lua configuration only. These are the rules of
-- 60-galaxybook4-audio.conf (for WirePlumber 0.5 and later) in that form.
--
-- The headphone output and the speakers share one PCM (device 0). The
-- speaker amplifiers run at 48 kHz only, so every output of that PCM is
-- held at 48 kHz first, and only the headphone output of the HiFi profile
-- is then allowed to follow the stream rate (44.1, 48, 96 or 192 kHz).
-- HDMI outputs (PCM devices 3, 4 and 5) are not changed.
--
-- The file name sorts after 50-alsa-config.lua, which creates the rule
-- list, and before 90-enable-all.lua, which starts the ALSA monitor.

local function analog_output(extra)
  local m = {
    { "api.alsa.card.name", "equals", "sof-hda-dsp" },
    { "alsa.components", "matches", "*HDA:10ec0298,144dc1d8*" },
    { "api.alsa.pcm.stream", "equals", "playback" },
    { "alsa.device", "equals", "0" },
  }
  if extra then
    table.insert(m, extra)
  end
  return { m }
end

alsa_monitor.rules = alsa_monitor.rules or {}

-- Volume in hardware steps only: without the decibel table PipeWire sets the
-- ALC298 output amplifier alone and adds no software gain to the samples.
table.insert(alsa_monitor.rules, {
  matches = {
    { { "device.name", "equals", "alsa_card.pci-0000_00_1f.3-platform-skl_hda_dsp_generic" } },
  },
  apply_properties = {
    ["api.alsa.ignore-dB"] = true,
  },
})

-- Every output of the analog PCM: 48 kHz.
table.insert(alsa_monitor.rules, {
  matches = analog_output(nil),
  apply_properties = {
    ["audio.allowed-rates"] = "48000",
  },
})

-- The headphone output: the rates the ALC298 DAC plays natively.
table.insert(alsa_monitor.rules, {
  matches = analog_output({ "device.profile.name", "matches", "HiFi*: Headphones: sink" }),
  apply_properties = {
    ["audio.allowed-rates"] = "44100,48000,96000,192000",
  },
})

-- The speakers: fixed at 48 kHz.
table.insert(alsa_monitor.rules, {
  matches = analog_output({ "device.profile.name", "matches", "HiFi*: Speaker: sink" }),
  apply_properties = {
    ["audio.rate"] = 48000,
    ["audio.allowed-rates"] = "48000",
  },
})
