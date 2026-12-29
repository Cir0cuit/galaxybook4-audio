// SPDX-License-Identifier: GPL-2.0
/*
 * Speaker amplifier driver for Samsung Galaxy Book laptops with Maxim
 * MAX98390 amplifiers on the CPU I2C bus.
 *
 * Instantiation
 * -------------
 * The firmware describes all amplifiers of a laptop as one ACPI device
 * (_HID "MAX98390") with one I2cSerialBus resource per amplifier. The I2C
 * core creates a client for the first resource only. When that client
 * probes, it creates clients for the other resources from the same ACPI
 * node, as drivers/platform/x86/serial-multi-instantiate.c does, and they
 * bind to this driver through its I2C device ID. Each amplifier is
 * identified by its I2C address in the per-model table.
 *
 * The driver binds only on models listed in gb_amp_dmi_table. The ACPI ID
 * "MX98390", used by the ASoC driver on other machines, is not claimed.
 *
 * Power control
 * -------------
 * The amplifiers take their audio from the HDA codec's digital speaker
 * output, so they only need to be on while the codec is powered. Each
 * amplifier is made a runtime PM supplier of the codec device with a
 * stateless device link (DL_FLAG_PM_RUNTIME), so no codec driver change is
 * needed. The PM core (drivers/base/power/runtime.c) then:
 *
 *  - resumes every supplier before it runs the consumer's runtime_resume
 *    callback: __rpm_callback() calls rpm_get_suppliers(), which calls
 *    pm_runtime_get_sync() on each supplier, before invoking the callback.
 *    The amplifiers are therefore checked before the codec starts a stream;
 *    the last check releases all outputs (see "Amplifier state").
 *  - releases the supplier references only after the consumer's
 *    runtime_suspend callback has returned successfully
 *    (__rpm_put_suppliers() after the callback, then rpm_suspend_suppliers()
 *    once the consumer is RPM_SUSPENDED). The amplifiers therefore switch off
 *    after the codec has stopped, followed by their own autosuspend delay.
 *  - device_link_add() also moves the consumer behind the supplier in the
 *    system sleep order, so the codec suspends before and resumes after the
 *    amplifiers.
 *
 * Other parts of the kernel runtime resume an amplifier too: the ACPI PM
 * domain of the ACPI-enumerated amplifier (before system suspend and after a
 * resume through firmware) and the driver core before unbinding. Switching
 * the output on then would enable the speakers with no I2S clock. The
 * runtime_resume callback therefore checks whether the codec asked for the
 * amplifier (see gb_amp_wanted()). If not, it fails with -EAGAIN, which
 * leaves the amplifier runtime suspended without a sticky error, so that the
 * codec's next resume calls it again. During a system sleep transition it
 * succeeds without switching the output on instead, and the system sleep
 * callbacks put the amplifier back into the right state.
 *
 * The codec device is created by the sound driver after this driver may
 * already have probed, and it is removed and re-created when the sound
 * driver stack is reloaded. A notifier on the HDA bus therefore creates the
 * links when a matching codec appears and removes them before it goes away.
 * Without a matching codec the amplifiers stay off; if none has appeared
 * GB_AMP_CODEC_TIMEOUT_MS after probe, an error is logged.
 *
 * Amplifier state
 * ---------------
 * The register set-up is not cached. It is written in full at probe and read
 * back completely, filters included, before the amplifier's DSP is enabled.
 * Each time the output is switched on, a short read-back of the settings that
 * matter for the format, the level and the speaker protection checks that the
 * amplifier kept them; the full set-up runs again if the amplifier lost them
 * (for example after hibernation or a suspend mode that removes power), or
 * after any failed bus transfer.
 *
 * No output is switched on unless every amplifier of the model has passed its
 * check since it was last suspended (gb_group.verified). An amplifier that
 * fails takes the others down with it (gb_sync_work_fn()). The speakers then
 * stay off until the failed amplifier passes a later check. It is checked when
 * the codec resumes after both have been runtime suspended, and after a system
 * sleep. With force_on, or with HDA power saving off, only a system sleep or a
 * reload of the module checks it again.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/acpi.h>
#include <linux/bitops.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/dmi.h>
#include <linux/i2c.h>
#include <linux/ktime.h>
#include <linux/minmax.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/pci.h>
#include <linux/pm.h>
#include <linux/pm_runtime.h>
#include <linux/regmap.h>
#include <linux/string.h>
#include <linux/workqueue.h>
#if IS_ENABLED(CONFIG_SND_HDA_CORE)
#include <sound/hdaudio.h>
#endif

#include "galaxybook-amp.h"

#define GB_AMP_DRV_NAME			"max98390-galaxybook"
#define GB_AMP_AUTOSUSPEND_MS		1000
#define GB_AMP_CODEC_TIMEOUT_MS		60000
/* Interval for switching off an amplifier that did not respond to it. */
#define GB_AMP_OFF_RETRY_MS		1000
/* Attempts to switch it off when the driver is removed. */
#define GB_AMP_REMOVE_TRIES		5
/*
 * Time from GLOBAL_EN = 0 to the next GLOBAL_EN = 1. The datasheet asks for
 * at least 6 ms with volume ramp-down enabled; the ramp takes 8 ms.
 */
#define GB_AMP_OFF_ON_MS		10
/* Revision found on all amplifiers of the supported models. */
#define GB_AMP_REV_ID_TESTED		0x42

static bool force_on;
module_param(force_on, bool, 0444);
MODULE_PARM_DESC(force_on, "Keep the amplifiers on at all times once all of them passed their checks (diagnostics; default: off)");

static int woofer_volume = -1;
module_param(woofer_volume, int, 0444);
MODULE_PARM_DESC(woofer_volume,
		 "Lower woofer DSM volume code: level = code / 2 - 80 dB, at most the model value (default: -1 = model value)");

static int tweeter_volume = -1;
module_param(tweeter_volume, int, 0444);
MODULE_PARM_DESC(tweeter_volume,
		 "Lower tweeter DSM volume code: level = code / 2 - 80 dB, at most the model value (default: -1 = model value)");

struct gb_amp {
	struct device *dev;
	struct i2c_client *client;
	struct regmap *regmap;
	const struct gb_amp_model *model;
	const struct gb_amp_desc *desc;
	unsigned int index;

	/* Serialises register sequences; protects the fields up to @codec. */
	struct mutex hw_lock;
	bool hw_ready;
	/* True until a switch-off has succeeded. */
	bool output_on;
	/* The last switch-off failed; gb_off_retry_work_fn() repeats it. */
	bool off_failed;
	ktime_t off_time;
	bool shutdown;
	/* Resumed for the codec and not suspended since. */
	bool requested;
	/* Between the .prepare and .resume (or .complete) callbacks. */
	bool sleeping;
	/* A force_on reference keeps the amplifier on. */
	bool hold;
	/* The linked codec; set while the device link exists. */
	struct device *codec;

	/* Protected by gb_group.lock. */
	bool linked;
	bool held;

	/* Clients created from the ACPI node; used by the first amplifier only. */
	struct i2c_client *siblings[GB_AMP_MAX_AMPS];
};

/*
 * One ACPI node describes all amplifiers of a laptop, so there is a single
 * group per system. Lock order: gb_group.lock, then gb_amp.hw_lock.
 */
static struct {
	/* Protects the group, the codec reference and the amplifiers' links. */
	struct mutex lock;
	const struct gb_amp_model *model;
	struct gb_amp *amps[GB_AMP_MAX_AMPS];
	unsigned int num_amps;
	struct device *codec;
	/* All amplifiers have had their chance to probe. */
	bool complete;
	/* Last state reported by gb_group_sync(). */
	enum { GB_SPEAKERS_UNKNOWN, GB_SPEAKERS_READY, GB_SPEAKERS_BLOCKED } state;
	struct delayed_work codec_timeout_work;
	/*
	 * Not under @lock, one bit per amplifier. @verified: passed its check
	 * since it was last suspended. @failed: did not pass its last check.
	 */
	unsigned long verified;
	unsigned long failed;
	struct work_struct sync_work;
	struct delayed_work off_retry_work;
} gb_group = {
	.lock = __MUTEX_INITIALIZER(gb_group.lock),
};

/* ---- Register access ---------------------------------------------------- */

static bool gb_amp_readable_reg(struct device *dev, unsigned int reg)
{
	switch (reg) {
	case MAX98390_SOFTWARE_RESET ... MAX98390_INT_EN3:
	case MAX98390_IRQ_CTRL ... MAX98390_WDOG_CTRL:
	case MAX98390_MEAS_ADC_THERM_WARN_THRESH ... MAX98390_BROWNOUT_INFINITE_HOLD:
	case MAX98390_BROWNOUT_LVL_HOLD ... MAX98390_DSMIG_DEBUZZER_THRESHOLD:
	case MAX98390_DSM_VOL_ENA ... MAX98390_REV_ID:
		return true;
	default:
		return false;
	}
}

/*
 * No register cache: every read goes to the device, and the configuration is
 * re-written from the model table whenever it may have been lost.
 */
static const struct regmap_config gb_amp_regmap_config = {
	.reg_bits = 16,
	.val_bits = 8,
	.max_register = MAX98390_REV_ID,
	.readable_reg = gb_amp_readable_reg,
	.cache_type = REGCACHE_NONE,
};

static int gb_amp_read_rev(struct gb_amp *amp, unsigned int *rev)
{
	int ret;

	ret = regmap_read(amp->regmap, MAX98390_REV_ID, rev);
	if (ret)
		return ret;

	/* All-zero or all-one data means nothing answered at this address. */
	if (*rev == 0x00 || *rev == 0xff)
		return -ENODEV;

	return 0;
}

/*
 * DSM volume for this amplifier: the module parameter, else the model value.
 * The parameter can only lower the level.
 */
static unsigned int gb_amp_dsm_volume(const struct gb_amp *amp)
{
	int vol = amp->desc->role == GB_AMP_TWEETER ? tweeter_volume : woofer_volume;

	return vol < 0 ? amp->desc->dsm_volume :
			 min_t(unsigned int, vol, amp->desc->dsm_volume);
}

/*
 * Look up the value that gb_amp_hw_init() leaves in @reg before it enables
 * the DSP. Returns false for a register that is not programmed.
 */
static bool gb_amp_expected(const struct gb_amp *amp, unsigned int reg,
			    unsigned int *val)
{
	const struct gb_amp_model *model = amp->model;
	const struct gb_amp_desc *desc = amp->desc;
	unsigned int i;

	switch (reg) {
	case MAX98390_PCM_RX_EN_A:
		*val = BIT(desc->pcm_channel);
		return true;
	case MAX98390_PCM_CH_SRC_1:
		*val = desc->pcm_channel;
		return true;
	case MAX98390_DSM_VOL_CTRL:
		*val = gb_amp_dsm_volume(amp);
		return true;
	}

	for (i = 0; i < desc->cfg_len; i++) {
		if (desc->cfg[i].reg == reg) {
			*val = desc->cfg[i].def;
			return true;
		}
	}
	for (i = 0; i < model->init_seq_len; i++) {
		if (model->init_seq[i].reg == reg) {
			*val = model->init_seq[i].def;
			return true;
		}
	}

	return false;
}

/* Compare one register. Returns 1 if it matches, 0 if not, or an error. */
static int gb_amp_check_reg(struct gb_amp *amp, unsigned int reg,
			    unsigned int expect)
{
	unsigned int val;
	int ret;

	ret = regmap_read(amp->regmap, reg, &val);
	if (ret)
		return ret;
	if (val == expect)
		return 1;

	dev_dbg(amp->dev, "register 0x%04x is 0x%02x, expected 0x%02x\n",
		reg, val, expect);
	return 0;
}

/* Registers compared by gb_amp_hw_intact(), in addition to the enable bits. */
static const u16 gb_amp_intact_regs[] = {
	MAX98390_CLK_MON,
	MAX98390_PCM_RX_EN_A,
	MAX98390_PCM_CH_SRC_1,
	MAX98390_PCM_MODE_CFG,
	MAX98390_PCM_MASTER_MODE,
	MAX98390_PCM_CLK_SETUP,
	MAX98390_PCM_SR_SETUP,
	MAX98390_SPK_GAIN,
	MAX98390_MEAS_EN,
	MAX98390_TPROT_THRESH_0,
	MAX98390_TPROT_THRESH_1,
	MAX98390_TPROT_ROOM_TEMP_0,
	MAX98390_TPROT_ROOM_TEMP_1,
	MAX98390_TPROT_RECIP_RDC_0,
	MAX98390_TPROT_RECIP_RDC_1,
	MAX98390_TPROT_RECIP_RDC_2,
	MAX98390_TPROT_ATTN,
	MAX98390_DSM_VOL_CTRL,
	MAX98390_DSMIG_EN,
};

/*
 * Check the settings for format, level and protection. They hold their value
 * until the device is reset or loses power. The filters are not included:
 * they read as zero while the DSP is enabled, and are lost only together with
 * the other registers. Returns 1 if the configuration is intact, 0 if it was
 * lost, or a negative error code.
 */
static int gb_amp_hw_intact(struct gb_amp *amp)
{
	unsigned int expect, i;
	int ret;

	for (i = 0; i < ARRAY_SIZE(gb_amp_intact_regs); i++) {
		if (!gb_amp_expected(amp, gb_amp_intact_regs[i], &expect))
			continue;
		ret = gb_amp_check_reg(amp, gb_amp_intact_regs[i], expect);
		if (ret <= 0)
			return ret;
	}

	ret = gb_amp_check_reg(amp, MAX98390_DSP_GLOBAL_EN, 0x01);
	if (ret <= 0)
		return ret;

	return gb_amp_check_reg(amp, MAX98390_AMP_EN, MAX98390_AMP_EN_ON);
}

/* The registers of one filter, in the byte order of the device. */
static void gb_amp_filter_bytes(const struct gb_amp_filter *filter, u8 *buf)
{
	unsigned int i;

	for (i = 0; i < GB_AMP_FILTER_COEFS; i++) {
		buf[4 * i] = 0x00;
		buf[4 * i + 1] = filter->coef[i];
		buf[4 * i + 2] = filter->coef[i] >> 8;
		buf[4 * i + 3] = filter->coef[i] >> 16;
	}
}

/*
 * The device auto-increments the register address, so each coefficient is
 * written from its lowest to its highest byte, as the datasheet requires.
 */
static int gb_amp_write_filters(struct gb_amp *amp)
{
	const struct gb_amp_desc *desc = amp->desc;
	u8 buf[GB_AMP_FILTER_SIZE];
	unsigned int i;
	int ret;

	for (i = 0; i < desc->num_filters; i++) {
		gb_amp_filter_bytes(&desc->filters[i], buf);
		ret = regmap_bulk_write(amp->regmap, desc->filters[i].reg, buf,
					sizeof(buf));
		if (ret)
			return ret;
	}

	return 0;
}

static int gb_amp_verify_reg(struct gb_amp *amp, unsigned int reg)
{
	unsigned int expect;
	int ret;

	if (!gb_amp_expected(amp, reg, &expect))
		return -EINVAL;

	ret = gb_amp_check_reg(amp, reg, expect);
	if (ret)
		return ret < 0 ? ret : 0;

	dev_err_ratelimited(amp->dev, "%s: register 0x%04x does not read back as written\n",
			    amp->desc->name, reg);
	return -EIO;
}

/*
 * Read back everything that was programmed. The DSP and the output must be
 * off, otherwise the filters read as zero.
 */
static int gb_amp_verify(struct gb_amp *amp)
{
	const struct gb_amp_model *model = amp->model;
	const struct gb_amp_desc *desc = amp->desc;
	u8 expect[GB_AMP_FILTER_SIZE], buf[GB_AMP_FILTER_SIZE];
	unsigned int i;
	int ret;

	for (i = 0; i < model->init_seq_len; i++) {
		ret = gb_amp_verify_reg(amp, model->init_seq[i].reg);
		if (ret)
			return ret;
	}

	for (i = 0; i < desc->cfg_len; i++) {
		ret = gb_amp_verify_reg(amp, desc->cfg[i].reg);
		if (ret)
			return ret;
	}

	ret = gb_amp_verify_reg(amp, MAX98390_PCM_RX_EN_A);
	if (ret)
		return ret;
	ret = gb_amp_verify_reg(amp, MAX98390_PCM_CH_SRC_1);
	if (ret)
		return ret;
	ret = gb_amp_verify_reg(amp, MAX98390_DSM_VOL_CTRL);
	if (ret)
		return ret;

	for (i = 0; i < desc->num_filters; i++) {
		gb_amp_filter_bytes(&desc->filters[i], expect);
		memset(buf, 0xff, sizeof(buf));
		ret = regmap_bulk_read(amp->regmap, desc->filters[i].reg, buf,
				       sizeof(buf));
		if (ret)
			return ret;
		if (memcmp(buf, expect, sizeof(buf))) {
			dev_err_ratelimited(amp->dev,
					    "%s: filter at 0x%04x does not read back as written\n",
					    desc->name, desc->filters[i].reg);
			return -EIO;
		}
	}

	return 0;
}

/* Withdraw the amplifier's check result; the others must not play then. */
static void gb_amp_unverify(struct gb_amp *amp)
{
	if (test_and_clear_bit(amp->index, &gb_group.verified))
		schedule_work(&gb_group.sync_work);
}

/*
 * Reset the amplifier, program it from the model table and verify it. The
 * speaker output is left off. Called with hw_lock held.
 *
 * The register order follows the datasheet's power-up sequence: with
 * GLOBAL_EN (EN) at 0, clear SPK_EN and DSP_GLOBAL_EN, write the
 * configuration and the filters, then set DSP_GLOBAL_EN and SPK_EN. These are
 * static bits that must not change while EN is set, so they are written only
 * here, and the output is switched on and off with EN alone
 * (gb_amp_output_on/off()).
 */
static int gb_amp_hw_init(struct gb_amp *amp)
{
	const struct gb_amp_model *model = amp->model;
	const struct gb_amp_desc *desc = amp->desc;
	unsigned int rev;
	int ret;

	amp->hw_ready = false;
	gb_amp_unverify(amp);

	ret = gb_amp_read_rev(amp, &rev);
	if (ret)
		goto err;

	/* The software reset clears GLOBAL_EN. */
	ret = regmap_write(amp->regmap, MAX98390_SOFTWARE_RESET, 0x01);
	if (ret)
		goto err;
	amp->output_on = false;
	amp->off_failed = false;
	/* Reset settle time, as used by the ASoC MAX98390 driver. */
	msleep(20);

	ret = regmap_write(amp->regmap, MAX98390_GLOBAL_EN, 0x00);
	if (ret)
		goto err;
	/* Let the output stage settle, as the datasheet asks. */
	msleep(50);
	ret = regmap_write(amp->regmap, MAX98390_AMP_EN, MAX98390_AMP_EN_OFF);
	if (ret)
		goto err;
	ret = regmap_write(amp->regmap, MAX98390_DSP_GLOBAL_EN, 0x00);
	if (ret)
		goto err;

	ret = regmap_multi_reg_write(amp->regmap, model->init_seq,
				     model->init_seq_len);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_PCM_RX_EN_A,
			   BIT(desc->pcm_channel));
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_PCM_CH_SRC_1,
			   desc->pcm_channel);
	if (ret)
		goto err;

	ret = regmap_multi_reg_write(amp->regmap, desc->cfg, desc->cfg_len);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_DSM_VOL_CTRL,
			   gb_amp_dsm_volume(amp));
	if (ret)
		goto err;

	ret = gb_amp_write_filters(amp);
	if (ret)
		goto err;

	ret = gb_amp_verify(amp);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_DSP_GLOBAL_EN, 0x01);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_AMP_EN, MAX98390_AMP_EN_ON);
	if (ret)
		goto err;

	ret = gb_amp_hw_intact(amp);
	if (ret <= 0) {
		if (!ret)
			ret = -EIO;
		goto err;
	}

	amp->hw_ready = true;
	clear_bit(amp->index, &gb_group.failed);
	dev_dbg(amp->dev, "programmed (rev 0x%02x)\n", rev);

	return 0;

err:
	dev_err_ratelimited(amp->dev, "%s: programming failed: %d\n",
			    desc->name, ret);
	return ret;
}

/*
 * Speaker output on and off. GLOBAL_EN may be changed while the device runs;
 * clearing it is a software shutdown that keeps the configuration, so setting
 * it again brings the amplifier back as programmed by gb_amp_hw_init().
 */
static int gb_amp_output_on(struct gb_amp *amp)
{
	s64 since_off = ktime_us_delta(ktime_get(), amp->off_time);

	if (since_off < GB_AMP_OFF_ON_MS * USEC_PER_MSEC)
		fsleep(GB_AMP_OFF_ON_MS * USEC_PER_MSEC - since_off);

	/* Even a write that reports an error may have reached the device. */
	amp->output_on = true;

	return regmap_write(amp->regmap, MAX98390_GLOBAL_EN, 0x01);
}

static int gb_amp_output_off(struct gb_amp *amp)
{
	int ret;

	ret = regmap_write(amp->regmap, MAX98390_GLOBAL_EN, 0x00);
	amp->off_time = ktime_get();
	if (!ret) {
		amp->output_on = false;
		amp->off_failed = false;
	}

	return ret;
}

/* Whether every amplifier of the model is verified. */
static bool gb_group_verified(const struct gb_amp_model *model)
{
	unsigned long all = BIT(model->num_amps) - 1;

	return (READ_ONCE(gb_group.verified) & all) == all;
}

/*
 * Switch off an amplifier in an unknown state. If GLOBAL_EN cannot be
 * cleared, try a software reset, which clears it too. If that fails as well,
 * gb_off_retry_work_fn() repeats the attempt. Called with hw_lock held.
 */
static void gb_amp_force_off(struct gb_amp *amp)
{
	int ret;

	amp->hw_ready = false;
	set_bit(amp->index, &gb_group.failed);
	gb_amp_unverify(amp);

	ret = gb_amp_output_off(amp);
	if (!ret)
		return;

	ret = regmap_write(amp->regmap, MAX98390_SOFTWARE_RESET, 0x01);
	if (!ret) {
		amp->output_on = false;
		amp->off_failed = false;
		return;
	}

	if (!amp->output_on || amp->off_failed)
		return;

	amp->off_failed = true;
	dev_err(amp->dev, "%s: cannot switch off: %d; trying again every %u ms\n",
		amp->desc->name, ret, GB_AMP_OFF_RETRY_MS);
	queue_delayed_work(system_freezable_wq, &gb_group.off_retry_work,
			   msecs_to_jiffies(GB_AMP_OFF_RETRY_MS));
}

/*
 * Make sure the amplifier is programmed and intact, and record the result in
 * gb_group.verified. The output is not switched on. Called with hw_lock held.
 */
static int gb_amp_check(struct gb_amp *amp)
{
	int ret;

	if (amp->hw_ready) {
		ret = gb_amp_hw_intact(amp);
		if (ret == 0)
			dev_info(amp->dev, "%s: configuration lost, re-programming\n",
				 amp->desc->name);
		if (ret <= 0)
			amp->hw_ready = false;
	}

	if (!amp->hw_ready) {
		ret = gb_amp_hw_init(amp);
		if (ret) {
			gb_amp_force_off(amp);
			/* Report it, also if nothing was verified before. */
			schedule_work(&gb_group.sync_work);
			return ret;
		}
	}

	if (!test_and_set_bit(amp->index, &gb_group.verified))
		schedule_work(&gb_group.sync_work);

	return 0;
}

/* Called with hw_lock held and all amplifiers verified. */
static void gb_amp_enable(struct gb_amp *amp)
{
	int ret;

	ret = gb_amp_output_on(amp);
	if (ret) {
		dev_err_ratelimited(amp->dev, "%s: cannot switch on: %d\n",
				    amp->desc->name, ret);
		gb_amp_force_off(amp);
	}
}

/*
 * Check the amplifier, and switch its output on if all amplifiers are
 * verified. Otherwise the output stays off, and gb_group_sync() switches it on
 * after the last amplifier has passed. Called with hw_lock held. Errors are
 * logged; they must not reach the codec's resume path.
 */
static void gb_amp_power_up(struct gb_amp *amp)
{
	if (amp->shutdown || gb_amp_check(amp))
		return;

	if (gb_group_verified(amp->model))
		gb_amp_enable(amp);
}

/* Called with hw_lock held. */
static void gb_amp_power_down(struct gb_amp *amp)
{
	int ret;

	ret = gb_amp_output_off(amp);
	if (ret) {
		dev_err_ratelimited(amp->dev, "%s: switch-off failed: %d\n",
				    amp->desc->name, ret);
		gb_amp_force_off(amp);
	}
}

/* ---- Power management --------------------------------------------------- */

/*
 * Whether the amplifier output is needed. Called with hw_lock held, from the
 * runtime_resume callback or with the amplifier runtime active.
 *
 * The codec's runtime status is read without its lock. In the cases that
 * matter it cannot change under us: the codec is resuming the amplifier
 * from its own resume path and waits for this callback.
 */
static bool gb_amp_wanted(struct gb_amp *amp)
{
	struct device *codec = amp->codec;

	if (amp->hold)
		return true;
	if (!codec)
		return false;

	/*
	 * A runtime resume of the codec resumes its suppliers while the
	 * codec is RPM_RESUMING; an active codec needs the amplifiers too.
	 */
	if (!pm_runtime_status_suspended(codec))
		return true;

	/*
	 * pm_runtime_set_active() on the codec resumes its suppliers while
	 * the codec's runtime PM is disabled and its status is still
	 * RPM_SUSPENDED. Outside a system sleep
	 * transition, nothing else resumes the amplifier in that state.
	 * During one, the codec's runtime PM is disabled for other reasons;
	 * gb_amp_complete() then catches up.
	 */
	return !amp->sleeping && !pm_runtime_enabled(codec);
}

/*
 * Whether the output is off but should be on. Called with hw_lock held.
 *
 * An amplifier that was resumed for the codec counts until it suspends: a
 * codec that suspends briefly and resumes within the autosuspend delay finds
 * the amplifier active and does not reach its runtime_resume callback.
 */
static bool gb_amp_startable(struct gb_amp *amp)
{
	return !amp->output_on && !amp->shutdown && !amp->sleeping &&
	       pm_runtime_active(amp->dev) &&
	       (amp->requested || gb_amp_wanted(amp));
}

/*
 * Check the amplifier and switch its output on if it is needed but still off.
 * For callers that may find the amplifier already active, so that its
 * runtime_resume callback did not run.
 */
static void gb_amp_refresh(struct gb_amp *amp)
{
	guard(mutex)(&amp->hw_lock);

	if (gb_amp_startable(amp))
		gb_amp_power_up(amp);
}

/* The next start needs a new check of every amplifier. */
static int gb_amp_runtime_suspend(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);

	guard(mutex)(&amp->hw_lock);
	amp->requested = false;
	gb_amp_power_down(amp);
	clear_bit(amp->index, &gb_group.verified);

	return 0;
}

/*
 * When the amplifier is needed, this callback returns 0 even if the device
 * fails: an amplifier error must not fail the codec's runtime resume (and
 * with it all audio on the codec, including headphones). A failed transfer
 * clears hw_ready instead, so the next resume re-programs the device.
 *
 * When nothing needs the amplifier, it returns -EAGAIN, which the PM core
 * does not record as a runtime PM error, and the amplifier stays runtime
 * suspended with its output off. The codec's runtime resume, which never
 * takes this path, then reaches this callback again.
 */
static int gb_amp_runtime_resume(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);

	guard(mutex)(&amp->hw_lock);

	if (amp->shutdown)
		return 0;

	if (gb_amp_wanted(amp)) {
		amp->requested = true;
		gb_amp_power_up(amp);
		return 0;
	}

	/*
	 * The ACPI PM domain resumes the ACPI-enumerated amplifier before its
	 * .suspend, .freeze and .poweroff callbacks and ignores errors. Stay
	 * active with the output off; gb_amp_suspend() suspends it again.
	 */
	if (amp->sleeping)
		return 0;

	return -EAGAIN;
}

static int gb_amp_prepare(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);

	guard(mutex)(&amp->hw_lock);
	amp->sleeping = true;

	return 0;
}

/*
 * Used for suspend, freeze and poweroff. The amplifier is put into runtime
 * suspend with its output off. If the codec has a stream open, or force_on
 * holds the amplifier, its usage count stays raised and gb_amp_resume() starts
 * it again. All amplifiers pass here before the first one resumes, so no check
 * from before the transition counts afterwards.
 */
static int gb_amp_suspend(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);
	int ret;

	ret = pm_runtime_force_suspend(dev);
	clear_bit(amp->index, &gb_group.verified);

	return ret;
}

/*
 * Used for resume, thaw and restore. The amplifier may have lost power
 * (suspend-to-RAM on some platforms, hibernation), or it may have been left
 * in any state by the firmware or by the kernel that loaded a hibernation
 * image. An amplifier that was in use is resumed, checked and re-programmed if
 * needed. An idle one is left runtime suspended with its output off; the codec
 * resumes it when it needs it, and gb_amp_power_up() checks it then.
 */
static int gb_amp_resume(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);
	int ret;

	scoped_guard(mutex, &amp->hw_lock)
		amp->sleeping = false;

	/* Never fails the system resume; the amplifier is not essential. */
	ret = pm_runtime_force_resume(dev);
	if (ret)
		dev_dbg(dev, "runtime resume failed: %d\n", ret);

	guard(mutex)(&amp->hw_lock);
	if (pm_runtime_status_suspended(dev))
		gb_amp_power_down(amp);

	return 0;
}

/*
 * Runs after the codec's .complete callback. If a codec resume reached the
 * amplifier while it was still marked as sleeping (an aborted system
 * suspend), the output is switched on here.
 */
static void gb_amp_complete(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);

	scoped_guard(mutex, &amp->hw_lock)
		amp->sleeping = false;

	gb_amp_refresh(amp);
}

static const struct dev_pm_ops gb_amp_pm_ops = {
	.prepare = pm_sleep_ptr(gb_amp_prepare),
	.complete = pm_sleep_ptr(gb_amp_complete),
	SYSTEM_SLEEP_PM_OPS(gb_amp_suspend, gb_amp_resume)
	RUNTIME_PM_OPS(gb_amp_runtime_suspend, gb_amp_runtime_resume, NULL)
};

/* ---- Codec lookup ------------------------------------------------------- */

#if IS_ENABLED(CONFIG_SND_HDA_CORE)
static bool gb_codec_matches(struct device *dev, const struct gb_amp_model *model)
{
	struct hdac_device *codec;
	struct device *parent;
	struct pci_dev *pdev;

	if (dev->bus != &snd_hda_bus_type)
		return false;

	codec = dev_to_hdac_dev(dev);
	if (codec->vendor_id != model->codec_vendor_id ||
	    codec->subsystem_id != model->codec_subsystem_id)
		return false;

	/* The codec must sit on this machine's HDA/DSP controller. */
	for (parent = dev->parent; parent; parent = parent->parent) {
		if (!dev_is_pci(parent))
			continue;
		pdev = to_pci_dev(parent);
		return pdev->vendor == model->hda_pci_vendor &&
		       pdev->device == model->hda_pci_device;
	}

	return false;
}

static int gb_codec_match(struct device *dev, const void *data)
{
	return gb_codec_matches(dev, data);
}

/* Returns a referenced device or NULL. */
static struct device *gb_codec_find(const struct gb_amp_model *model)
{
	return bus_find_device(&snd_hda_bus_type, NULL, model, gb_codec_match);
}
#else
static struct device *gb_codec_find(const struct gb_amp_model *model)
{
	return NULL;
}
#endif

/* ---- Group handling (all with gb_group.lock held) ------------------------ */

static struct gb_amp *gb_group_first_amp(void)
{
	unsigned int i;

	for (i = 0; i < GB_AMP_MAX_AMPS; i++) {
		if (gb_group.amps[i])
			return gb_group.amps[i];
	}

	return NULL;
}

/* Take a runtime PM reference that keeps the amplifier on (force_on). */
static void gb_amp_hold(struct gb_amp *amp)
{
	if (amp->held)
		return;

	amp->held = true;
	scoped_guard(mutex, &amp->hw_lock)
		amp->hold = true;
	/* The usage count is raised even on error; gb_amp_release() drops it. */
	pm_runtime_get_sync(amp->dev);
	gb_amp_refresh(amp);
}

static void gb_amp_release(struct gb_amp *amp)
{
	if (!amp->held)
		return;

	amp->held = false;
	scoped_guard(mutex, &amp->hw_lock)
		amp->hold = false;
	pm_runtime_mark_last_busy(amp->dev);
	pm_runtime_put_autosuspend(amp->dev);
}

static void gb_amp_set_codec(struct gb_amp *amp, struct device *codec)
{
	guard(mutex)(&amp->hw_lock);
	amp->codec = codec;
}

/*
 * Link the amplifier to the codec, @active telling whether the codec is
 * active. In that case the amplifier is resumed here for a stream that is
 * already running. The extra reference this takes is dropped at the codec's
 * next runtime suspend (see pm_runtime_release_supplier()).
 */
static bool gb_amp_add_link(struct gb_amp *amp, struct device *codec, bool active)
{
	u32 flags = DL_FLAG_STATELESS | DL_FLAG_PM_RUNTIME;

	if (active)
		flags |= DL_FLAG_RPM_ACTIVE;
	if (!device_link_add(codec, amp->dev, flags))
		return false;
	if (active)
		gb_amp_refresh(amp);

	return true;
}

/*
 * The codec's usage count is held, so that it cannot suspend before the link
 * exists and leave the amplifier on. A codec that is resuming meanwhile may
 * have passed its suppliers before this one was added. Wait for it, and if it
 * is active then, create the link again for an active codec. The codec's
 * resume never takes gb_group.lock, so it can be waited for here.
 */
static void gb_amp_link(struct gb_amp *amp)
{
	struct device *codec = gb_group.codec;
	bool active, ok;

	if (amp->linked || !codec)
		return;

	/* Before the link exists: the codec can resume through it at once. */
	gb_amp_set_codec(amp, codec);

	pm_runtime_get_noresume(codec);
	active = READ_ONCE(codec->power.runtime_status) == RPM_ACTIVE;
	ok = gb_amp_add_link(amp, codec, active);
	if (ok && !active) {
		pm_runtime_barrier(codec);
		if (!pm_runtime_status_suspended(codec)) {
			device_link_remove(codec, amp->dev);
			ok = gb_amp_add_link(amp, codec, true);
		}
	}
	pm_runtime_put(codec);

	if (!ok) {
		gb_amp_set_codec(amp, NULL);
		dev_err(amp->dev, "%s: cannot link to %s; the speakers stay off\n",
			amp->desc->name, dev_name(codec));
		return;
	}

	amp->linked = true;
}

static void gb_amp_unlink(struct gb_amp *amp)
{
	if (!amp->linked)
		return;

	/* Remove the link first: a codec resume through it needs amp->codec. */
	device_link_remove(gb_group.codec, amp->dev);
	gb_amp_set_codec(amp, NULL);
	amp->linked = false;
}

static void gb_group_set_codec(struct device *codec)
{
	struct gb_amp *first = gb_group_first_amp();
	unsigned int i;

	gb_group.codec = codec;
	/* The work re-checks gb_group.codec, so a non-sync cancel is enough. */
	cancel_delayed_work(&gb_group.codec_timeout_work);

	for (i = 0; i < GB_AMP_MAX_AMPS; i++) {
		if (gb_group.amps[i])
			gb_amp_link(gb_group.amps[i]);
	}

	if (first)
		dev_info(first->dev, "amplifiers follow the power state of %s\n",
			 dev_name(codec));
}

static void gb_group_clear_codec(void)
{
	unsigned int i;

	if (!gb_group.codec)
		return;

	for (i = 0; i < GB_AMP_MAX_AMPS; i++) {
		if (gb_group.amps[i])
			gb_amp_unlink(gb_group.amps[i]);
	}

	put_device(gb_group.codec);
	gb_group.codec = NULL;
}

static void gb_codec_timeout_work_fn(struct work_struct *work)
{
	struct gb_amp *first;

	guard(mutex)(&gb_group.lock);

	first = gb_group_first_amp();
	if (!first || gb_group.codec)
		return;

	dev_err(first->dev,
		"no HDA codec %08x (subsystem %08x) found after %u s; the speakers stay off\n",
		gb_group.model->codec_vendor_id,
		gb_group.model->codec_subsystem_id,
		GB_AMP_CODEC_TIMEOUT_MS / 1000);
}

/*
 * Bring all outputs in line with gb_group.verified: off if one amplifier is
 * not verified, otherwise on where the amplifier is needed. Queued after
 * every check that changes the result and every failure, because an amplifier
 * cannot take the locks of the others from its own runtime PM callback. A
 * normal suspend does not queue it; the next resume does.
 */
static void gb_group_sync(void)
{
	struct gb_amp *first = gb_group_first_amp();
	unsigned int i, bad = 0;
	struct gb_amp *amp;

	lockdep_assert_held(&gb_group.lock);

	if (!first)
		return;

	/* Some checks may be older than others: repeat them before a start. */
	for (i = 0; i < GB_AMP_MAX_AMPS && gb_group_verified(gb_group.model); i++) {
		amp = gb_group.amps[i];
		if (!amp)
			continue;
		guard(mutex)(&amp->hw_lock);
		if (gb_amp_startable(amp))
			gb_amp_check(amp);
	}

	for (i = 0; i < gb_group.model->num_amps; i++) {
		amp = gb_group.amps[i];
		if (!amp) {
			bad++;
			continue;
		}
		guard(mutex)(&amp->hw_lock);
		if (gb_group_verified(gb_group.model)) {
			if (gb_amp_startable(amp))
				gb_amp_enable(amp);
		} else if (amp->output_on && !amp->off_failed) {
			gb_amp_power_down(amp);
		}
		if (test_bit(i, &gb_group.failed))
			bad++;
	}

	/* An amplifier that was not checked yet is no failure. */
	if (!gb_group.complete)
		return;
	if (!bad && gb_group.state != GB_SPEAKERS_READY) {
		gb_group.state = GB_SPEAKERS_READY;
		dev_info(first->dev, "all %u amplifiers passed their checks\n",
			 gb_group.model->num_amps);
	} else if (bad && gb_group.state != GB_SPEAKERS_BLOCKED) {
		gb_group.state = GB_SPEAKERS_BLOCKED;
		dev_err(first->dev, "%u of %u amplifiers missing or failed; all speakers stay off\n",
			bad, gb_group.model->num_amps);
	}
}

/* Keep trying to switch off amplifiers that did not respond to it. */
static void gb_off_retry_work_fn(struct work_struct *work)
{
	bool again = false;
	unsigned int i;

	guard(mutex)(&gb_group.lock);

	for (i = 0; i < GB_AMP_MAX_AMPS; i++) {
		struct gb_amp *amp = gb_group.amps[i];

		if (!amp)
			continue;
		guard(mutex)(&amp->hw_lock);
		if (!amp->off_failed)
			continue;
		gb_amp_force_off(amp);
		if (amp->off_failed)
			again = true;
		else
			dev_info(amp->dev, "%s: switched off\n", amp->desc->name);
	}

	if (again)
		queue_delayed_work(system_freezable_wq, &gb_group.off_retry_work,
				   msecs_to_jiffies(GB_AMP_OFF_RETRY_MS));
}

static void gb_sync_work_fn(struct work_struct *work)
{
	guard(mutex)(&gb_group.lock);
	gb_group_sync();
}

static int gb_group_add_amp(struct gb_amp *amp)
{
	struct device *codec;

	guard(mutex)(&gb_group.lock);

	if (gb_group.amps[amp->index])
		return -EBUSY;

	gb_group.amps[amp->index] = amp;

	if (!gb_group.num_amps++) {
		gb_group.model = amp->model;
		gb_group.state = GB_SPEAKERS_UNKNOWN;
		gb_group.complete = false;

		codec = gb_codec_find(amp->model);
		if (codec)
			gb_group_set_codec(codec);
		else
			schedule_delayed_work(&gb_group.codec_timeout_work,
					      msecs_to_jiffies(GB_AMP_CODEC_TIMEOUT_MS));
	} else if (gb_group.codec) {
		gb_amp_link(amp);
	}

	if (force_on)
		gb_amp_hold(amp);

	if (gb_group.num_amps == amp->model->num_amps)
		gb_group.complete = true;
	/* A codec that is already playing may be waiting for this amplifier. */
	schedule_work(&gb_group.sync_work);

	return 0;
}

/* From now on, missing amplifiers are not reported. */
static void gb_group_expect_removal(void)
{
	guard(mutex)(&gb_group.lock);
	gb_group.complete = false;
}

static void gb_group_del_amp(struct gb_amp *amp)
{
	guard(mutex)(&gb_group.lock);

	gb_amp_unlink(amp);
	gb_amp_release(amp);

	gb_group.amps[amp->index] = NULL;
	clear_bit(amp->index, &gb_group.verified);
	clear_bit(amp->index, &gb_group.failed);
	if (--gb_group.num_amps) {
		/* The others must not play without it. */
		schedule_work(&gb_group.sync_work);
		return;
	}

	/* Last amplifier gone: forget the codec; a pending work is a no-op. */
	gb_group_clear_codec();
}

#if IS_ENABLED(CONFIG_SND_HDA_CORE)
static int gb_hda_bus_notify(struct notifier_block *nb, unsigned long action,
			     void *data)
{
	struct device *dev = data;

	guard(mutex)(&gb_group.lock);

	if (!gb_group.num_amps)
		return NOTIFY_DONE;

	switch (action) {
	case BUS_NOTIFY_ADD_DEVICE:
		if (dev == gb_group.codec || !gb_codec_matches(dev, gb_group.model))
			break;
		/*
		 * Only one codec on the machine matches. A different one means
		 * that the device held so far is being removed: probe can find
		 * it on the bus after its BUS_NOTIFY_DEL_DEVICE has run.
		 */
		gb_group_clear_codec();
		gb_group_set_codec(get_device(dev));
		break;
	/*
	 * DEL runs before device_del() purges the device's links. REMOVED
	 * covers a codec that probe found after its DEL notification.
	 */
	case BUS_NOTIFY_DEL_DEVICE:
	case BUS_NOTIFY_REMOVED_DEVICE:
		if (dev == gb_group.codec)
			gb_group_clear_codec();
		break;
	default:
		break;
	}

	return NOTIFY_DONE;
}

static struct notifier_block gb_hda_bus_nb = {
	.notifier_call = gb_hda_bus_notify,
};
#endif

/* ---- Probe and removal -------------------------------------------------- */

/*
 * Create I2C clients for the remaining I2cSerialBus resources of the ACPI
 * node. A resource whose address is already taken (for example by a client
 * created from user space with new_device) is skipped with an explanation.
 */
static void gb_amp_create_siblings(struct gb_amp *amp)
{
	struct acpi_device *adev = ACPI_COMPANION(amp->dev);
	struct i2c_adapter *adapter = amp->client->adapter;
	struct i2c_board_info info;
	struct i2c_client *client;
	char name[48];
	int count, i, ret;

	count = i2c_acpi_client_count(adev);
	if (count < 0) {
		dev_err(amp->dev, "cannot count ACPI I2C resources: %d\n", count);
		return;
	}

	if (count != amp->model->num_amps)
		dev_warn(amp->dev, "ACPI lists %d amplifiers, %s has %u\n",
			 count, amp->model->name, amp->model->num_amps);
	count = min_t(int, count, amp->model->num_amps);

	for (i = 1; i < count; i++) {
		memset(&info, 0, sizeof(info));
		strscpy(info.type, GB_AMP_DRV_NAME, sizeof(info.type));
		snprintf(name, sizeof(name), "%s-%s.%d", acpi_dev_name(adev),
			 GB_AMP_DRV_NAME, i);
		info.dev_name = name;

		client = i2c_acpi_new_device_by_fwnode(acpi_fwnode_handle(adev),
						       i, &info);
		if (IS_ERR(client)) {
			ret = PTR_ERR(client);
			if (ret == -EBUSY)
				dev_err(amp->dev,
					"address 0x%02x on %s is in use by another I2C device; remove it (echo 0x%02x > /sys/bus/i2c/devices/%s/delete_device) and whatever creates it, then reload %s\n",
					info.addr, dev_name(&adapter->dev),
					info.addr, dev_name(&adapter->dev),
					KBUILD_MODNAME);
			else
				dev_err(amp->dev,
					"cannot create I2C device for ACPI resource %d: %d\n",
					i, ret);
			continue;
		}

		amp->siblings[i] = client;
	}
}

static void gb_amp_remove_siblings(struct gb_amp *amp)
{
	int i;

	for (i = GB_AMP_MAX_AMPS - 1; i > 0; i--) {
		if (amp->siblings[i]) {
			i2c_unregister_device(amp->siblings[i]);
			amp->siblings[i] = NULL;
		}
	}
}

static int gb_amp_probe(struct i2c_client *client)
{
	struct device *dev = &client->dev;
	const struct dmi_system_id *dmi_id;
	const struct gb_amp_model *model;
	struct gb_amp *amp;
	unsigned int i, rev;
	int ret;

	dmi_id = dmi_first_match(gb_amp_dmi_table);
	if (!dmi_id) {
		dev_dbg(dev, "not a supported model\n");
		return -ENODEV;
	}
	model = dmi_id->driver_data;

	amp = devm_kzalloc(dev, sizeof(*amp), GFP_KERNEL);
	if (!amp)
		return -ENOMEM;

	for (i = 0; i < model->num_amps; i++) {
		if (model->amps[i].addr == client->addr)
			break;
	}
	if (i == model->num_amps)
		return dev_err_probe(dev, -ENODEV,
				     "address 0x%02x is not an amplifier of %s\n",
				     client->addr, model->name);

	amp->dev = dev;
	amp->client = client;
	amp->model = model;
	amp->desc = &model->amps[i];
	amp->index = i;
	mutex_init(&amp->hw_lock);

	/* The ACPI-enumerated client is the first resource of the node. */
	if (has_acpi_companion(dev) && amp->index != 0)
		dev_warn(dev, "ACPI device at 0x%02x is not the first amplifier\n",
			 client->addr);

	amp->regmap = devm_regmap_init_i2c(client, &gb_amp_regmap_config);
	if (IS_ERR(amp->regmap))
		return dev_err_probe(dev, PTR_ERR(amp->regmap),
				     "cannot create register map\n");

	ret = gb_amp_read_rev(amp, &rev);
	if (ret)
		return dev_err_probe(dev, ret, "no MAX98390 at 0x%02x\n",
				     client->addr);
	if (rev != GB_AMP_REV_ID_TESTED)
		dev_warn(dev, "untested MAX98390 revision 0x%02x\n", rev);

	scoped_guard(mutex, &amp->hw_lock) {
		ret = gb_amp_hw_init(amp);
		if (ret)
			gb_amp_force_off(amp);
	}
	if (ret)
		return dev_err_probe(dev, ret, "cannot program %s\n",
				     amp->desc->name);

	i2c_set_clientdata(client, amp);

	/* The amplifier is programmed with its output off. */
	pm_runtime_set_autosuspend_delay(dev, GB_AMP_AUTOSUSPEND_MS);
	pm_runtime_use_autosuspend(dev);
	pm_runtime_set_suspended(dev);
	/*
	 * Always run the system sleep callbacks, even when runtime suspended:
	 * the amplifier may lose its configuration across the transition.
	 */
	dev_pm_set_driver_flags(dev, DPM_FLAG_NO_DIRECT_COMPLETE);
	device_enable_async_suspend(dev);
	pm_runtime_enable(dev);

	ret = gb_group_add_amp(amp);
	if (ret) {
		pm_runtime_disable(dev);
		pm_runtime_dont_use_autosuspend(dev);
		return dev_err_probe(dev, ret, "%s is already bound to another device\n",
				     amp->desc->name);
	}

	dev_info(dev, "%s: %s amplifier at 0x%02x, revision 0x%02x\n",
		 model->name, amp->desc->name, client->addr, rev);
	if (gb_amp_dsm_volume(amp) != amp->desc->dsm_volume)
		dev_info(dev, "%s: DSM volume 0x%02x set by module parameter\n",
			 amp->desc->name, gb_amp_dsm_volume(amp));

	/* Must not hold gb_group.lock: the new clients probe synchronously. */
	if (amp->index == 0 && has_acpi_companion(dev)) {
		gb_amp_create_siblings(amp);
		/* Report amplifiers that did not probe. */
		scoped_guard(mutex, &gb_group.lock)
			gb_group.complete = true;
		schedule_work(&gb_group.sync_work);
	}

	return 0;
}

static void gb_amp_remove(struct i2c_client *client)
{
	struct gb_amp *amp = i2c_get_clientdata(client);
	unsigned int i;

	/* The first amplifier takes the others with it; that is no failure. */
	if (amp->index == 0)
		gb_group_expect_removal();
	gb_amp_remove_siblings(amp);
	gb_group_del_amp(amp);

	pm_runtime_disable(amp->dev);
	pm_runtime_dont_use_autosuspend(amp->dev);
	pm_runtime_set_suspended(amp->dev);

	/* gb_off_retry_work_fn() no longer sees the amplifier. */
	guard(mutex)(&amp->hw_lock);
	for (i = 0; i < GB_AMP_REMOVE_TRIES; i++) {
		if (i)
			msleep(100);
		if (!gb_amp_output_off(amp) ||
		    !regmap_write(amp->regmap, MAX98390_SOFTWARE_RESET, 0x01))
			return;
	}
	dev_err(amp->dev, "%s: does not respond; its output may still be on\n",
		amp->desc->name);
}

static void gb_amp_shutdown(struct i2c_client *client)
{
	struct gb_amp *amp = i2c_get_clientdata(client);

	if (!amp)
		return;

	guard(mutex)(&amp->hw_lock);
	amp->shutdown = true;
	gb_amp_power_down(amp);
}

static const struct acpi_device_id gb_amp_acpi_ids[] = {
	{ "MAX98390", 0 },
	{ }
};
MODULE_DEVICE_TABLE(acpi, gb_amp_acpi_ids);

static const struct i2c_device_id gb_amp_i2c_ids[] = {
	{ GB_AMP_DRV_NAME },
	{ }
};
MODULE_DEVICE_TABLE(i2c, gb_amp_i2c_ids);

static struct i2c_driver gb_amp_driver = {
	.driver = {
		.name = GB_AMP_DRV_NAME,
		.acpi_match_table = gb_amp_acpi_ids,
		.pm = pm_ptr(&gb_amp_pm_ops),
	},
	.probe = gb_amp_probe,
	.remove = gb_amp_remove,
	.shutdown = gb_amp_shutdown,
	.id_table = gb_amp_i2c_ids,
};

static void __init gb_amp_check_volume(int vol, u8 limit, const char *name)
{
	if (vol > limit)
		pr_warn("%s=%d is above the limit of this model; using %u\n",
			name, vol, limit);
}

static void __init gb_amp_check_volumes(void)
{
	const struct dmi_system_id *dmi_id = dmi_first_match(gb_amp_dmi_table);
	const struct gb_amp_model *model;
	bool woofer = false, tweeter = false;
	unsigned int i;

	if (!dmi_id)
		return;

	model = dmi_id->driver_data;
	for (i = 0; i < model->num_amps; i++) {
		const struct gb_amp_desc *desc = &model->amps[i];

		if (desc->role == GB_AMP_WOOFER && !woofer) {
			gb_amp_check_volume(woofer_volume, desc->dsm_volume, "woofer_volume");
			woofer = true;
		} else if (desc->role == GB_AMP_TWEETER && !tweeter) {
			gb_amp_check_volume(tweeter_volume, desc->dsm_volume, "tweeter_volume");
			tweeter = true;
		}
	}
}

/*
 * Kernels that drive these amplifiers themselves (through the HDA side-codec
 * driver snd-hda-scodec-max98390-i2c) do not create an I2C client for the
 * ACPI node. serial-multi-instantiate creates the clients instead, and this
 * driver never binds. Say so, rather than staying silent.
 */
static void __init gb_amp_check_enumeration(void)
{
	struct acpi_device *adev;
	struct device *phys;

	if (!dmi_first_match(gb_amp_dmi_table))
		return;

	adev = acpi_dev_get_first_match_dev("MAX98390", NULL, -1);
	if (!adev)
		return;

	phys = acpi_get_first_physical_node(adev);
	if (phys && !i2c_verify_client(phys))
		pr_warn("%s is enumerated as %s, not as an I2C device: this kernel sets the amplifiers up for its own MAX98390 driver, and this module stays unused\n",
			acpi_dev_name(adev), dev_name(phys));

	acpi_dev_put(adev);
}

static int __init gb_amp_init(void)
{
	int ret;

	INIT_DELAYED_WORK(&gb_group.codec_timeout_work, gb_codec_timeout_work_fn);
	INIT_WORK(&gb_group.sync_work, gb_sync_work_fn);
	INIT_DELAYED_WORK(&gb_group.off_retry_work, gb_off_retry_work_fn);
	gb_amp_check_volumes();

#if IS_ENABLED(CONFIG_SND_HDA_CORE)
	ret = bus_register_notifier(&snd_hda_bus_type, &gb_hda_bus_nb);
	if (ret)
		return ret;
#endif

	ret = i2c_add_driver(&gb_amp_driver);
	if (ret) {
#if IS_ENABLED(CONFIG_SND_HDA_CORE)
		bus_unregister_notifier(&snd_hda_bus_type, &gb_hda_bus_nb);
#endif
		return ret;
	}

	gb_amp_check_enumeration();

	return 0;
}
module_init(gb_amp_init);

static void __exit gb_amp_exit(void)
{
	gb_group_expect_removal();
	i2c_del_driver(&gb_amp_driver);
#if IS_ENABLED(CONFIG_SND_HDA_CORE)
	bus_unregister_notifier(&snd_hda_bus_type, &gb_hda_bus_nb);
#endif
	cancel_delayed_work_sync(&gb_group.codec_timeout_work);
	cancel_work_sync(&gb_group.sync_work);
	cancel_delayed_work_sync(&gb_group.off_retry_work);
}
module_exit(gb_amp_exit);

MODULE_DESCRIPTION("MAX98390 speaker amplifiers on Samsung Galaxy Book laptops");
MODULE_AUTHOR("galaxybook4-audio contributors");
MODULE_LICENSE("GPL");
