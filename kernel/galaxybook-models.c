// SPDX-License-Identifier: GPL-2.0
/*
 * Per-model data for the Galaxy Book MAX98390 speaker amplifier driver.
 *
 * Provenance of the register data
 * -------------------------------
 *  - The configuration, protection and filter tables and the DSM volumes of
 *    the Galaxy Book4 Ultra are the values Samsung's Windows amplifier
 *    driver (ADIAmpDriver.sys 1.0.0.44) writes for this model, PCI subsystem
 *    144d:c1d8. Apart from the PCM format below, only registers that driver
 *    writes are written; every other register keeps its reset value.
 *  - Samsung's driver also makes the amplifiers send voltage and current
 *    data back to the audio DSP (0x201d, 0x201f, 0x2022). Nothing receives
 *    it here, so the transmit slots stay off.
 *  - The PCM format (0x2024..0x2027) and the woofer/tweeter and left/right
 *    assignment by I2C address are from the MAX98390 HDA side-codec driver
 *    proposed in thesofproject/linux pull request #5616 by Kevin Cuperus
 *    (GPL-2.0). Samsung's receive slots and filters match the assignment.
 *
 * Coil temperature protection covers the woofers. The tweeters are protected
 * by the high-pass filters in their equaliser. The amplifiers' excursion
 * protection is off, as in Samsung's driver.
 */

#include <linux/dmi.h>
#include <linux/kernel.h>
#include <linux/regmap.h>

#include "galaxybook-amp.h"

static const struct reg_sequence gb_cfg_woofer[] = {
	{ MAX98390_CLK_MON, 0x6f },
	{ MAX98390_DAT_MON, 0x00 },
	{ MAX98390_SPK_GAIN, 0x05 },
	{ MAX98390_MEAS_EN, 0x03 },
	{ MAX98390_PWR_GATE_CTL, 0x2c },
	{ MAX98390_ENV_TRACK_VOUT_HEADROOM, 0x0e },
	{ MAX98390_BOOST_BYPASS1, 0x4a },
	{ MAX98390_FET_SCALING3, 0x03 },
	/* 16 Hz pilot tone at -40 dBFS */
	{ MAX98390_TPROT_PILOT, 0x02 },
	/* excursion protection timing; the block stays off */
	{ MAX98390_EXCURSION_RLS_0, 0xb5 },
	{ MAX98390_EXCURSION_RLS_1, 0x01 },
	/* coil temperature limit: 110.0 C (100 / 4096 C per step) */
	{ MAX98390_TPROT_THRESH_0, 0x99 },
	{ MAX98390_TPROT_THRESH_1, 0x11 },
	/* reference temperature: 27.1 C */
	{ MAX98390_TPROT_ROOM_TEMP_0, 0x56 },
	{ MAX98390_TPROT_ROOM_TEMP_1, 0x04 },
	/*
	 * coil resistance at the reference temperature: 3.571 ohm, stored
	 * as 3.6667 * 2^20 / R. A resistance above the real one makes the
	 * limit act too late.
	 */
	{ MAX98390_TPROT_RECIP_RDC_0, 0xbb },
	{ MAX98390_TPROT_RECIP_RDC_1, 0x6d },
	{ MAX98390_TPROT_RECIP_RDC_2, 0x10 },
	/* temperature coefficient of copper */
	{ MAX98390_TPROT_RECIP_TCONST_0, 0x64 },
	{ MAX98390_TPROT_RECIP_TCONST_1, 0xb6 },
	{ MAX98390_TPROT_RECIP_TCONST_2, 0x28 },
	/* skip the first 4 gain calculations, largest attenuation step */
	{ MAX98390_TPROT_ATTN, 0x0b },
	/* power gating limit: 85 C */
	{ MAX98390_TPROT_PG_THRESH_0, 0x99 },
	{ MAX98390_TPROT_PG_THRESH_1, 0x0d },
	{ MAX98390_EXCURSION_THRESH, 0x64 },
	{ MAX98390_EXCURSION_DELAY, 0x78 },
	{ MAX98390_DSM_VOL_ENA, 0x00 },
	/* equaliser and coil temperature protection on */
	{ MAX98390_DSMIG_EN, 0x21 },
};

/* DSMIG_EN switches on the equaliser and the thermal filter only. */
static const struct gb_amp_filter gb_filters_woofer[] = {
	/* stereo bass high-pass */
	{ 0x2100, { 0x0e95d0, 0xe2d461, 0x0e95d0, 0xe2f475, 0x0d4bb4 } },
	/* stereo bass low-pass */
	{ 0x2114, { 0x00100a, 0x002015, 0x00100a, 0xe2f475, 0x0d4bb4 } },
	/* equaliser 1 */
	{ 0x2128, { 0x0fece5, 0xe02635, 0x0fece5, 0xe0264c, 0x0fd9e1 } },
	/* equaliser 2 */
	{ 0x213c, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 3 */
	{ 0x2150, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 4 */
	{ 0x2164, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 5 */
	{ 0x2178, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 6 */
	{ 0x218c, { 0x004fb5, 0x009f6b, 0x004fb5, 0xe7cc67, 0x097270 } },
	/* equaliser 7 */
	{ 0x21a0, { 0x1103b4, 0xe5f149, 0x0ae59a, 0xe5f149, 0x0be94e } },
	/* equaliser 8 */
	{ 0x21b4, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* low-frequency extension */
	{ 0x21c8, { 0x0fc556, 0xe1d77b, 0x0ea777, 0xe1bde0, 0x0e5332 } },
	/* SPL filter */
	{ 0x2204, { 0x0f7efb, 0xe1020b, 0x0f7efb, 0xe117d5, 0x0f13c0 } },
	/* excursion filter */
	{ 0x2218, { 0x000ae5, 0x0015cb, 0x000ae5, 0xe117d5, 0x0f13c0 } },
	/* excursion high-pass 1 */
	{ 0x222c, { 0x0edbf5, 0xe24817, 0x0edbf5, 0xe25cef, 0x0dccc1 } },
	/* excursion high-pass 2 */
	{ 0x2240, { 0x0edbf5, 0xe24817, 0x0edbf5, 0xe25cef, 0x0dccc1 } },
	/* excursion high-pass 3 */
	{ 0x2254, { 0x0edbf5, 0xe24817, 0x0edbf5, 0xe25cef, 0x0dccc1 } },
	/* excursion high-pass 4 */
	{ 0x2268, { 0x0edbf5, 0xe24817, 0x0edbf5, 0xe25cef, 0x0dccc1 } },
	/* excursion high-pass 5 */
	{ 0x227c, { 0x0edbf5, 0xe24817, 0x0edbf5, 0xe25cef, 0x0dccc1 } },
	/* thermal filter */
	{ 0x22cc, { 0x008de8, 0x000000, 0xff7218, 0xe125ce, 0x0ee42f } },
};

static const struct reg_sequence gb_cfg_tweeter[] = {
	{ MAX98390_CLK_MON, 0x6f },
	{ MAX98390_DAT_MON, 0x00 },
	{ MAX98390_SPK_GAIN, 0x05 },
	{ MAX98390_MEAS_EN, 0x03 },
	{ MAX98390_PWR_GATE_CTL, 0x2c },
	{ MAX98390_ENV_TRACK_VOUT_HEADROOM, 0x0e },
	{ MAX98390_BOOST_BYPASS1, 0x4a },
	{ MAX98390_FET_SCALING3, 0x03 },
	{ MAX98390_DSM_VOL_ENA, 0x00 },
	/* equaliser on; it holds the high-pass filters of the tweeter */
	{ MAX98390_DSMIG_EN, 0x20 },
};

static const struct gb_amp_filter gb_filters_tweeter[] = {
	/* equaliser 1 */
	{ 0x2128, { 0x0d4605, 0xe573f6, 0x0d4605, 0xe5e9c0, 0x0b01d5 } },
	/* equaliser 2 */
	{ 0x213c, { 0x098710, 0xecf1e0, 0x098710, 0xefa4e5, 0x05c125 } },
	/* equaliser 3 */
	{ 0x2150, { 0x0e9822, 0xf22e50, 0x0cbc16, 0xf22e50, 0x0b5438 } },
	/* equaliser 4 */
	{ 0x2164, { 0x0fa07d, 0xe39ce1, 0x0e59e8, 0xe39ce1, 0x0dfa66 } },
	/* equaliser 5 */
	{ 0x2178, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 6 */
	{ 0x218c, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 7 */
	{ 0x21a0, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
	/* equaliser 8 */
	{ 0x21b4, { 0x100000, 0x000000, 0x000000, 0x000000, 0x000000 } },
};

/*
 * Written after the software reset. The amplifier is an I2S clock consumer
 * of the HDA codec's digital speaker output and runs at a fixed 48 kHz,
 * which is also the rate the audio policy feeds to the speaker path.
 */
static const struct reg_sequence gb_amp_init_seq_samsung[] = {
	/* I2S, 32-bit slots */
	{ MAX98390_PCM_MODE_CFG, 0xc0 },
	/* clock consumer, MCLK rate code 12.288 MHz */
	{ MAX98390_PCM_MASTER_MODE, 0x1c },
	/* 64 BCLK per frame */
	{ MAX98390_PCM_CLK_SETUP, 0x44 },
	{ MAX98390_PCM_SR_SETUP, MAX98390_PCM_SR_48000 },
};

/* Galaxy Book4 Ultra (960XGL): two woofers and two tweeters. */
static const struct gb_amp_model gb_amp_model_960xgl = {
	.name = "Galaxy Book4 Ultra",
	.num_amps = 4,
	.amps = {
		{
			.addr = 0x38,
			.name = "left woofer",
			.role = GB_AMP_WOOFER,
			.pcm_channel = 0,
			.dsm_volume = 0x94,	/* -6 dB */
			.cfg = gb_cfg_woofer,
			.cfg_len = ARRAY_SIZE(gb_cfg_woofer),
			.filters = gb_filters_woofer,
			.num_filters = ARRAY_SIZE(gb_filters_woofer),
		}, {
			.addr = 0x39,
			.name = "right woofer",
			.role = GB_AMP_WOOFER,
			.pcm_channel = 1,
			.dsm_volume = 0x94,	/* -6 dB */
			.cfg = gb_cfg_woofer,
			.cfg_len = ARRAY_SIZE(gb_cfg_woofer),
			.filters = gb_filters_woofer,
			.num_filters = ARRAY_SIZE(gb_filters_woofer),
		}, {
			.addr = 0x3c,
			.name = "left tweeter",
			.role = GB_AMP_TWEETER,
			.pcm_channel = 0,
			.dsm_volume = 0x8d,	/* -9.5 dB */
			.cfg = gb_cfg_tweeter,
			.cfg_len = ARRAY_SIZE(gb_cfg_tweeter),
			.filters = gb_filters_tweeter,
			.num_filters = ARRAY_SIZE(gb_filters_tweeter),
		}, {
			.addr = 0x3d,
			.name = "right tweeter",
			.role = GB_AMP_TWEETER,
			.pcm_channel = 1,
			.dsm_volume = 0x8d,	/* -9.5 dB */
			.cfg = gb_cfg_tweeter,
			.cfg_len = ARRAY_SIZE(gb_cfg_tweeter),
			.filters = gb_filters_tweeter,
			.num_filters = ARRAY_SIZE(gb_filters_tweeter),
		},
	},
	.init_seq = gb_amp_init_seq_samsung,
	.init_seq_len = ARRAY_SIZE(gb_amp_init_seq_samsung),
	/* Realtek ALC298 with Samsung subsystem ID, Meteor Lake HDA/DSP */
	.codec_vendor_id = 0x10ec0298,
	.codec_subsystem_id = 0x144dc1d8,
	.hda_pci_vendor = 0x8086,
	.hda_pci_device = 0x7e28,
};

/*
 * Only models whose amplifier layout has been checked on real hardware are
 * listed. A sibling model is added with its own gb_amp_model entry.
 */
const struct dmi_system_id gb_amp_dmi_table[] = {
	{
		.ident = "Samsung Galaxy Book4 Ultra",
		.matches = {
			DMI_EXACT_MATCH(DMI_SYS_VENDOR, "SAMSUNG ELECTRONICS CO., LTD."),
			DMI_EXACT_MATCH(DMI_PRODUCT_NAME, "960XGL"),
			/* Board names carry a per-SKU suffix after "NP960XGL". */
			DMI_MATCH(DMI_BOARD_NAME, "NP960XGL"),
		},
		.driver_data = (void *)&gb_amp_model_960xgl,
	},
	{ }
};
