/* SPDX-License-Identifier: GPL-2.0 */
/*
 * Speaker amplifier driver for Samsung Galaxy Book laptops that wire Maxim
 * MAX98390 amplifiers to the CPU I2C bus.
 *
 * Shared definitions: register map subset and the per-model tables.
 */

#ifndef GALAXYBOOK_AMP_H
#define GALAXYBOOK_AMP_H

#include <linux/dmi.h>
#include <linux/regmap.h>
#include <linux/types.h>

/*
 * MAX98390 registers used by this driver. Addresses and field meanings
 * follow the in-kernel ASoC driver (sound/soc/codecs/max98390.h).
 */
#define MAX98390_SOFTWARE_RESET			0x2000
#define MAX98390_INT_EN3			0x200d
#define MAX98390_IRQ_CTRL			0x2011
#define MAX98390_CLK_MON			0x2012
#define MAX98390_DAT_MON			0x2014
#define MAX98390_WDOG_CTRL			0x2015
#define MAX98390_MEAS_ADC_THERM_WARN_THRESH	0x2017
#define MAX98390_PCM_RX_EN_A			0x201b
#define MAX98390_PCM_CH_SRC_1			0x2021
#define MAX98390_PCM_MODE_CFG			0x2024
#define MAX98390_PCM_MASTER_MODE		0x2025
#define MAX98390_PCM_CLK_SETUP			0x2026
#define MAX98390_PCM_SR_SETUP			0x2027
#define MAX98390_AMP_EN				0x203a
#define MAX98390_PWR_GATE_CTL			0x2050
#define MAX98390_BROWNOUT_INFINITE_HOLD		0x2056
#define MAX98390_BROWNOUT_LVL_HOLD		0x2058
#define MAX98390_ENV_TRACK_VOUT_HEADROOM	0x2076
#define MAX98390_BOOST_BYPASS1			0x207c
#define MAX98390_FET_SCALING3			0x2081
#define MAX98390_DSMIG_DEBUZZER_THRESHOLD	0x23b5
#define MAX98390_DSM_VOL_ENA			0x23b9
#define MAX98390_DSM_VOL_CTRL			0x23ba
#define MAX98390_DSMIG_EN			0x23e0
#define MAX98390_DSP_GLOBAL_EN			0x23e1
#define MAX98390_GLOBAL_EN			0x23ff
#define MAX98390_REV_ID				0x24ff

/*
 * AMP_EN (0x203a): bit 0 (SPK_EN) enables the speaker path, bit 7 is always
 * set. SPK_EN must not change while GLOBAL_EN is set.
 */
#define MAX98390_AMP_EN_OFF			0x80
#define MAX98390_AMP_EN_ON			0x81

/* DSM_VOL_CTRL (0x23ba): code / 2 - 80 dB; codes above 0xb8 are reserved. */
#define MAX98390_DSM_VOL_MAX			0xb8

/* PCM_SR_SETUP (0x2027) code for 48 kHz. */
#define MAX98390_PCM_SR_48000			0x08

/* The DSM parameter block covers every register from 0x2050 to 0x23e0. */
#define MAX98390_DSM_START			MAX98390_PWR_GATE_CTL
#define MAX98390_DSM_END			MAX98390_DSMIG_EN
#define MAX98390_DSM_SIZE			(MAX98390_DSM_END - MAX98390_DSM_START + 1)

#define GB_AMP_MAX_AMPS				4

enum gb_amp_role {
	GB_AMP_WOOFER,
	GB_AMP_TWEETER,
};

/**
 * struct gb_amp_desc - one amplifier of a model
 * @addr: 7-bit I2C address, as listed in the ACPI I2cSerialBus resource
 * @name: human-readable position, used in log messages
 * @role: woofer or tweeter
 * @pcm_channel: PCM_CH_SRC_1 value, 0 = left slot, 1 = right slot
 * @dsm_volume: DSM_VOL_CTRL value written after the DSM block, unless a
 *	module parameter overrides it
 * @dsm: DSM parameter block for registers 0x2050..0x23e0
 */
struct gb_amp_desc {
	u8 addr;
	const char *name;
	enum gb_amp_role role;
	u8 pcm_channel;
	u8 dsm_volume;
	const u8 *dsm;
};

/**
 * struct gb_amp_model - one laptop model
 * @name: model name for log messages
 * @num_amps: number of entries in @amps; must match the ACPI resource count
 * @amps: amplifiers, in ACPI I2cSerialBus resource order
 * @init_seq: register sequence written after a software reset, before the
 *	DSM block
 * @init_seq_len: number of entries in @init_seq
 * @codec_vendor_id: HDA codec vendor/device ID that feeds the amplifiers
 * @codec_subsystem_id: HDA codec subsystem ID of this model
 * @hda_pci_vendor: PCI vendor ID of the HDA/DSP controller
 * @hda_pci_device: PCI device ID of the HDA/DSP controller
 */
struct gb_amp_model {
	const char *name;
	unsigned int num_amps;
	struct gb_amp_desc amps[GB_AMP_MAX_AMPS];
	const struct reg_sequence *init_seq;
	unsigned int init_seq_len;
	u32 codec_vendor_id;
	u32 codec_subsystem_id;
	u16 hda_pci_vendor;
	u16 hda_pci_device;
};

extern const struct dmi_system_id gb_amp_dmi_table[];

#endif /* GALAXYBOOK_AMP_H */
