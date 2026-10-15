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
 *    The amplifiers are therefore on before the codec starts a stream.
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
 * If no matching codec appears within GB_AMP_CODEC_TIMEOUT_MS of probe, the
 * amplifiers are kept on so that the speakers never stay silent.
 *
 * Amplifier state
 * ---------------
 * The register set-up is not cached. It is written in full at probe. Each
 * time the output is switched on, a quick read-back of a few programmed
 * registers checks that the amplifier kept it; it is written again if the
 * amplifier lost it (for example after hibernation or a suspend mode that
 * removes power), or after any failed bus transfer.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/acpi.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/dmi.h>
#include <linux/i2c.h>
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
/* Revision found on all amplifiers of the supported models. */
#define GB_AMP_REV_ID_TESTED		0x42

static bool force_on;
module_param(force_on, bool, 0444);
MODULE_PARM_DESC(force_on, "Keep the amplifiers on at all times (diagnostics; default: off)");

static int woofer_volume = -1;
module_param(woofer_volume, int, 0444);
MODULE_PARM_DESC(woofer_volume,
		 "Woofer DSM volume code: level = code / 2 - 80 dB, 160 = 0 dB, max 184 (default: -1 = model value)");

static int tweeter_volume = -1;
module_param(tweeter_volume, int, 0444);
MODULE_PARM_DESC(tweeter_volume,
		 "Tweeter DSM volume code: level = code / 2 - 80 dB, 160 = 0 dB, max 184 (default: -1 = model value)");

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
	bool output_on;
	bool shutdown;
	/* Between the .prepare and .resume (or .complete) callbacks. */
	bool sleeping;
	/* A fallback or force_on reference keeps the amplifier on. */
	bool hold;
	/* The linked codec; set while the device link exists. */
	struct device *codec;

	/* Protected by gb_group.lock. */
	bool linked;
	bool held_fallback;
	bool held_param;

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
	bool fallback;
	struct delayed_work fallback_work;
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

/* DSM volume for this amplifier: the module parameter, else the model value. */
static unsigned int gb_amp_dsm_volume(const struct gb_amp *amp)
{
	int vol = amp->desc->role == GB_AMP_TWEETER ? tweeter_volume : woofer_volume;

	return vol < 0 ? amp->desc->dsm_volume : vol;
}

/* Look up the value the model's init sequence writes to @reg. */
static bool gb_amp_init_value(const struct gb_amp_model *model,
			      unsigned int reg, unsigned int *val)
{
	bool found = false;
	unsigned int i;

	for (i = 0; i < model->init_seq_len; i++) {
		if (model->init_seq[i].reg == reg) {
			*val = model->init_seq[i].def;
			found = true;
		}
	}

	return found;
}

/*
 * Check a few registers that hold their programmed value until the device
 * is reset or loses power. Returns 1 if the configuration is intact, 0 if it
 * was lost, or a negative error code.
 */
static int gb_amp_hw_intact(struct gb_amp *amp)
{
	static const unsigned int pcm_regs[] = {
		MAX98390_PCM_MODE_CFG,
		MAX98390_PCM_MASTER_MODE,
		MAX98390_PCM_CLK_SETUP,
		MAX98390_PCM_SR_SETUP,
	};
	const struct gb_amp_desc *desc = amp->desc;
	u8 pcm[ARRAY_SIZE(pcm_regs)];
	unsigned int val, expect, i;
	int ret;

	ret = regmap_bulk_read(amp->regmap, MAX98390_PCM_MODE_CFG, pcm,
			       ARRAY_SIZE(pcm));
	if (ret)
		return ret;

	for (i = 0; i < ARRAY_SIZE(pcm_regs); i++) {
		if (gb_amp_init_value(amp->model, pcm_regs[i], &expect) &&
		    pcm[i] != expect)
			return 0;
	}

	ret = regmap_read(amp->regmap, MAX98390_PCM_CH_SRC_1, &val);
	if (ret)
		return ret;
	if (val != desc->pcm_channel)
		return 0;

	ret = regmap_read(amp->regmap, MAX98390_DSM_VOL_CTRL, &val);
	if (ret)
		return ret;
	if (val != gb_amp_dsm_volume(amp))
		return 0;

	ret = regmap_read(amp->regmap, MAX98390_DSP_GLOBAL_EN, &val);
	if (ret)
		return ret;
	if (val != 0x01)
		return 0;

	ret = regmap_read(amp->regmap, MAX98390_AMP_EN, &val);
	if (ret)
		return ret;

	return val == MAX98390_AMP_EN_ON;
}

/*
 * Part of the DSM block that the DSP does not update and that therefore reads
 * back as written (DRC timing and thermal protection settings), plus the last
 * register of the block. Comparing them catches a burst write that did not
 * land where intended.
 */
#define GB_DSM_CHECK_START	0x2380
#define GB_DSM_CHECK_END	0x239b

static int gb_amp_dsm_check(struct gb_amp *amp)
{
	const u8 *dsm = amp->desc->dsm;
	u8 buf[GB_DSM_CHECK_END - GB_DSM_CHECK_START + 1];
	unsigned int val;
	int ret;

	ret = regmap_bulk_read(amp->regmap, GB_DSM_CHECK_START, buf, sizeof(buf));
	if (ret)
		return ret;
	if (memcmp(buf, dsm + (GB_DSM_CHECK_START - MAX98390_DSM_START), sizeof(buf)))
		return 1;

	ret = regmap_read(amp->regmap, MAX98390_DSM_END, &val);
	if (ret)
		return ret;

	return val != dsm[MAX98390_DSM_SIZE - 1];
}

/*
 * Write the DSM block in one burst; the device auto-increments the register
 * address. If the block does not read back, write it one register at a time.
 */
static int gb_amp_dsm_write(struct gb_amp *amp)
{
	const u8 *dsm = amp->desc->dsm;
	unsigned int i;
	int ret;

	ret = regmap_bulk_write(amp->regmap, MAX98390_DSM_START, dsm,
				MAX98390_DSM_SIZE);
	if (ret)
		return ret;

	ret = gb_amp_dsm_check(amp);
	if (ret <= 0)
		return ret;

	dev_warn_once(amp->dev,
		      "DSM burst write did not read back; writing one register at a time\n");
	for (i = 0; i < MAX98390_DSM_SIZE; i++) {
		ret = regmap_write(amp->regmap, MAX98390_DSM_START + i, dsm[i]);
		if (ret)
			return ret;
	}

	ret = gb_amp_dsm_check(amp);
	if (ret > 0) {
		dev_warn(amp->dev, "%s: DSM parameters do not read back as written\n",
			 amp->desc->name);
		ret = 0;
	}

	return ret;
}

/*
 * Reset the amplifier and program it from the model table. The speaker
 * output is left off. Called with hw_lock held.
 *
 * The register order follows the datasheet's power-up sequence: with
 * GLOBAL_EN (EN) at 0, clear SPK_EN and DSP_GLOBAL_EN, write the DSM block
 * and volume, then set DSP_GLOBAL_EN and SPK_EN. These are static bits that
 * must not change while EN is set, so they are written only here, and the
 * output is switched on and off with EN alone (gb_amp_output_on/off()).
 */
static int gb_amp_hw_init(struct gb_amp *amp)
{
	const struct gb_amp_model *model = amp->model;
	const struct gb_amp_desc *desc = amp->desc;
	unsigned int rev;
	int ret;

	amp->hw_ready = false;
	/* The software reset clears GLOBAL_EN. */
	amp->output_on = false;

	ret = gb_amp_read_rev(amp, &rev);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_SOFTWARE_RESET, 0x01);
	if (ret)
		goto err;
	/* Reset settle time, as used by the ASoC MAX98390 driver. */
	msleep(20);

	ret = regmap_multi_reg_write(amp->regmap, model->init_seq,
				     model->init_seq_len);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_PCM_CH_SRC_1,
			   desc->pcm_channel);
	if (ret)
		goto err;

	/* The DSP is still disabled here, so the block reads back unchanged. */
	ret = gb_amp_dsm_write(amp);
	if (ret)
		goto err;

	ret = regmap_write(amp->regmap, MAX98390_DSM_VOL_CTRL,
			   gb_amp_dsm_volume(amp));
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
	dev_dbg(amp->dev, "programmed (rev 0x%02x)\n", rev);

	return 0;

err:
	dev_err_ratelimited(amp->dev, "%s: programming failed: %d\n",
			    desc->name, ret);
	return ret;
}

/*
 * Speaker output on and off. GLOBAL_EN has no write restriction; clearing it
 * is a software shutdown that keeps the configuration, so setting it again
 * brings the amplifier back as programmed by gb_amp_hw_init().
 */
static int gb_amp_output_on(struct gb_amp *amp)
{
	return regmap_write(amp->regmap, MAX98390_GLOBAL_EN, 0x01);
}

static int gb_amp_output_off(struct gb_amp *amp)
{
	return regmap_write(amp->regmap, MAX98390_GLOBAL_EN, 0x00);
}

/*
 * Make sure the amplifier is programmed, then switch its output on.
 * Called with hw_lock held. Errors are logged and reported to the caller,
 * which must not pass them on to the codec's resume path.
 */
static int gb_amp_power_up(struct gb_amp *amp)
{
	int ret;

	if (amp->shutdown)
		return 0;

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
		if (ret)
			return ret;
	}

	ret = gb_amp_output_on(amp);
	if (ret) {
		amp->hw_ready = false;
		dev_err_ratelimited(amp->dev, "%s: cannot switch on: %d\n",
				    amp->desc->name, ret);
		return ret;
	}

	amp->output_on = true;

	return 0;
}

/* Called with hw_lock held. */
static void gb_amp_power_down(struct gb_amp *amp)
{
	int ret;

	amp->output_on = false;
	ret = gb_amp_output_off(amp);
	if (ret) {
		/* State unknown: re-program before the next switch-on. */
		amp->hw_ready = false;
		dev_err_ratelimited(amp->dev, "%s: cannot switch off: %d\n",
				    amp->desc->name, ret);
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
	 * pm_runtime_set_active() and pm_runtime_force_resume() on the codec
	 * resume its suppliers while the codec's runtime PM is disabled and
	 * its status is still RPM_SUSPENDED. Outside a system sleep
	 * transition, nothing else resumes the amplifier in that state.
	 * During one, the codec's runtime PM is disabled for other reasons;
	 * gb_amp_complete() then catches up.
	 */
	return !amp->sleeping && !pm_runtime_enabled(codec);
}

/*
 * Switch the output on if the amplifier is runtime active and needed but
 * still off. For callers that may find the amplifier already active, so
 * that its runtime_resume callback did not run.
 */
static void gb_amp_refresh(struct gb_amp *amp)
{
	guard(mutex)(&amp->hw_lock);

	if (amp->output_on || amp->shutdown || amp->sleeping)
		return;
	if (!pm_runtime_active(amp->dev))
		return;
	if (gb_amp_wanted(amp))
		gb_amp_power_up(amp);
}

static int gb_amp_runtime_suspend(struct device *dev)
{
	struct gb_amp *amp = dev_get_drvdata(dev);

	guard(mutex)(&amp->hw_lock);
	gb_amp_power_down(amp);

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
 * Used for suspend, freeze and poweroff. The codec has already suspended
 * and released the amplifier, so it is put into runtime suspend with its
 * output off. It stays there across the transition unless a fallback or
 * force_on reference holds it.
 */
static int gb_amp_suspend(struct device *dev)
{
	return pm_runtime_force_suspend(dev);
}

/*
 * Used for resume, thaw and restore. The amplifier may have lost power
 * (suspend-to-RAM on some platforms, hibernation), or it may have been left
 * in any state by the firmware or by the kernel that loaded a hibernation
 * image. A held amplifier is resumed and re-programmed if needed. Any other
 * amplifier is left runtime suspended with its output off; the codec
 * resumes it when it needs it, and gb_amp_power_up() re-programs it then.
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

/* Copy the group's view of the references to the amplifier. */
static void gb_amp_update_hold(struct gb_amp *amp)
{
	guard(mutex)(&amp->hw_lock);
	amp->hold = amp->held_fallback || amp->held_param;
}

/* Take or drop a runtime PM reference that keeps the amplifier on. */
static void gb_amp_hold(struct gb_amp *amp, bool *held)
{
	if (*held)
		return;

	*held = true;
	gb_amp_update_hold(amp);
	/* The usage count is raised even on error; gb_amp_release() drops it. */
	pm_runtime_get_sync(amp->dev);
	gb_amp_refresh(amp);
}

static void gb_amp_release(struct gb_amp *amp, bool *held)
{
	if (!*held)
		return;

	*held = false;
	gb_amp_update_hold(amp);
	pm_runtime_mark_last_busy(amp->dev);
	pm_runtime_put_autosuspend(amp->dev);
}

static void gb_amp_set_codec(struct gb_amp *amp, struct device *codec)
{
	guard(mutex)(&amp->hw_lock);
	amp->codec = codec;
}

/*
 * The link is created with DL_FLAG_RPM_ACTIVE only if the codec is active,
 * so that the amplifier powers up for a stream that is already running.
 * The extra reference this takes is dropped at the codec's next runtime
 * suspend (see pm_runtime_release_supplier()). If the codec's runtime PM is
 * enabled, the codec is held active meanwhile, so that it cannot suspend
 * before the link exists and leave the amplifier on. A codec that resumes
 * while the link is being created (RPM_RESUMING) does not power the
 * amplifier until its next resume.
 */
static void gb_amp_link(struct gb_amp *amp)
{
	struct device *codec = gb_group.codec;
	u32 flags = DL_FLAG_STATELESS | DL_FLAG_PM_RUNTIME;
	struct device_link *link;
	int codec_ref;

	if (amp->linked || !codec)
		return;

	/* Before the link exists: the codec can resume through it at once. */
	gb_amp_set_codec(amp, codec);

	codec_ref = pm_runtime_get_if_active(codec);
	if (codec_ref > 0 ||
	    (codec_ref < 0 && !pm_runtime_status_suspended(codec)))
		flags |= DL_FLAG_RPM_ACTIVE;

	link = device_link_add(codec, amp->dev, flags);
	if (link && (flags & DL_FLAG_RPM_ACTIVE))
		gb_amp_refresh(amp);
	if (codec_ref > 0)
		pm_runtime_put(codec);

	if (!link) {
		gb_amp_set_codec(amp, NULL);
		dev_warn(amp->dev, "%s: cannot link to %s; keeping the amplifier on\n",
			 amp->desc->name, dev_name(codec));
		gb_amp_hold(amp, &amp->held_fallback);
		return;
	}

	amp->linked = true;
	/* Once linked, the codec decides; drop any fallback reference. */
	gb_amp_release(amp, &amp->held_fallback);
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
	gb_group.fallback = false;
	/* The work re-checks gb_group.codec, so a non-sync cancel is enough. */
	cancel_delayed_work(&gb_group.fallback_work);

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

static void gb_fallback_work_fn(struct work_struct *work)
{
	struct gb_amp *first;
	unsigned int i;

	guard(mutex)(&gb_group.lock);

	if (!gb_group.num_amps || gb_group.codec || gb_group.fallback)
		return;

	gb_group.fallback = true;
	first = gb_group_first_amp();
	if (first)
		dev_warn(first->dev,
			 "no HDA codec %08x (subsystem %08x) found after %u s; keeping the amplifiers on\n",
			 gb_group.model->codec_vendor_id,
			 gb_group.model->codec_subsystem_id,
			 GB_AMP_CODEC_TIMEOUT_MS / 1000);

	for (i = 0; i < GB_AMP_MAX_AMPS; i++) {
		if (gb_group.amps[i])
			gb_amp_hold(gb_group.amps[i], &gb_group.amps[i]->held_fallback);
	}
}

static int gb_group_add_amp(struct gb_amp *amp)
{
	struct device *codec;
	bool first;

	guard(mutex)(&gb_group.lock);

	if (gb_group.amps[amp->index])
		return -EBUSY;

	first = !gb_group.num_amps;
	gb_group.amps[amp->index] = amp;
	gb_group.num_amps++;

	if (force_on)
		gb_amp_hold(amp, &amp->held_param);

	if (first) {
		gb_group.model = amp->model;
		gb_group.fallback = false;

		if (!IS_ENABLED(CONFIG_SND_HDA_CORE)) {
			gb_group.fallback = true;
			dev_warn(amp->dev,
				 "kernel built without HDA core support; keeping the amplifiers on\n");
		} else {
			codec = gb_codec_find(amp->model);
			if (codec)
				gb_group_set_codec(codec);
			else
				schedule_delayed_work(&gb_group.fallback_work,
						      msecs_to_jiffies(GB_AMP_CODEC_TIMEOUT_MS));
		}
	}

	if (gb_group.codec)
		gb_amp_link(amp);
	else if (gb_group.fallback)
		gb_amp_hold(amp, &amp->held_fallback);

	return 0;
}

static void gb_group_del_amp(struct gb_amp *amp)
{
	guard(mutex)(&gb_group.lock);

	gb_amp_unlink(amp);
	gb_amp_release(amp, &amp->held_fallback);
	gb_amp_release(amp, &amp->held_param);

	gb_group.amps[amp->index] = NULL;
	if (--gb_group.num_amps)
		return;

	/* Last amplifier gone: forget the codec; a pending work is a no-op. */
	gb_group_clear_codec();
	gb_group.fallback = false;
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

	scoped_guard(mutex, &amp->hw_lock)
		ret = gb_amp_hw_init(amp);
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
	if (amp->index == 0 && has_acpi_companion(dev))
		gb_amp_create_siblings(amp);

	return 0;
}

static void gb_amp_remove(struct i2c_client *client)
{
	struct gb_amp *amp = i2c_get_clientdata(client);

	gb_amp_remove_siblings(amp);
	gb_group_del_amp(amp);

	pm_runtime_disable(amp->dev);
	pm_runtime_dont_use_autosuspend(amp->dev);
	pm_runtime_set_suspended(amp->dev);

	guard(mutex)(&amp->hw_lock);
	gb_amp_power_down(amp);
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

static void __init gb_amp_check_volume(int *vol, const char *name)
{
	if (*vol >= -1 && *vol <= MAX98390_DSM_VOL_MAX)
		return;

	pr_warn("%s=%d is out of range (0 to %d); using the model value\n",
		name, *vol, MAX98390_DSM_VOL_MAX);
	*vol = -1;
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

	INIT_DELAYED_WORK(&gb_group.fallback_work, gb_fallback_work_fn);
	gb_amp_check_volume(&woofer_volume, "woofer_volume");
	gb_amp_check_volume(&tweeter_volume, "tweeter_volume");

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
	i2c_del_driver(&gb_amp_driver);
#if IS_ENABLED(CONFIG_SND_HDA_CORE)
	bus_unregister_notifier(&snd_hda_bus_type, &gb_hda_bus_nb);
#endif
	cancel_delayed_work_sync(&gb_group.fallback_work);
}
module_exit(gb_amp_exit);

MODULE_DESCRIPTION("MAX98390 speaker amplifiers on Samsung Galaxy Book laptops");
MODULE_AUTHOR("galaxybook4-audio contributors");
MODULE_LICENSE("GPL");
