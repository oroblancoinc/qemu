/*
 * ESP32-C3 RTC CNTL
 *
 * Copyright (c) 2023 Espressif Systems (Shanghai) Co. Ltd.
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License version 2 or
 * (at your option) any later version.
 */

#include "qemu/osdep.h"
#include "qemu/log.h"
#include "qemu/error-report.h"
#include "qapi/error.h"
#include "hw/core/hw-error.h"
#include "hw/core/sysbus.h"
#include "hw/core/irq.h"
#include "hw/core/qdev-properties.h"
#include "hw/misc/esp32c3_rtc_cntl.h"
#include "system/runstate.h"


#define RTCCNTL_DEBUG     0
#define RTCCNTL_WARNING   0


static void esp32c3_reset_request(void *opaque, int n, int level)
{
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(opaque);
    /* Make sure the "reset reason" is correct */
    assert(n < ESP32C3_COUNT_RESET);

    if (level) {
        s->reason = n;
        qemu_irq_raise(s->cpu_reset);
    }
}


/*
 * Deep sleep.
 *
 * esp_deep_sleep_start() powers the digital domain down (DIG_PWC.DG_WRAP_PD_EN)
 * and sets STATE0.SLEEP_EN; the chip stops there and comes back through reset
 * when a wake source fires. Without a model the guest instead spins, interrupts
 * off, on a wake flag nothing will ever raise: forever, or until the interrupt
 * watchdog panics it if that is enabled.
 *
 * The machine is suspended here instead, the way a PC machine handles S3: the
 * CPU stops, the run state becomes "suspended" (QMP event SUSPEND), and a
 * wakeup request (QMP system_wakeup, event WAKEUP) resets it with the
 * deep-sleep reset reason, which is what the ROM and
 * esp_sleep_get_wakeup_cause() look for. The wake is reported as a GPIO one when the guest armed GPIO wake, the
 * only source a board's buttons use. Timer wake is not modelled: a sleep armed
 * with nothing else lasts until it is woken from outside.
 *
 * Light sleep (SLEEP_EN without the power-down) is left as it was.
 */
#define RTC_WAKEUP_GPIO_TRIG    (1u << 2)

static void esp32c3_rtc_cntl_deep_sleep(ESP32C3RtcCntlState *s)
{
    s->deep_sleep = true;
    qemu_system_suspend_request();
}

static void esp32c3_rtc_cntl_wakeup(Notifier *notifier, void *data)
{
    ESP32C3RtcCntlState *s = container_of(notifier, ESP32C3RtcCntlState, wakeup);
    const uint32_t armed = FIELD_EX32(s->wakeup_state, RTC_CNTL_RTC_WAKEUP_STATE, RTC_WAKEUP_ENA);

    if (!s->deep_sleep) {
        return;
    }
    s->deep_sleep = false;
    s->wakeup_cause = (armed & RTC_WAKEUP_GPIO_TRIG) ? RTC_WAKEUP_GPIO_TRIG : armed;
    esp32c3_reset_request(s, ESP32C3_DEEPSLEEP_RESET, 1);
}


static uint64_t esp32c3_rtc_cntl_read(void* opaque, hwaddr addr, unsigned int size)
{
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(opaque);
    uint64_t r = 0;

    switch(addr) {
        case A_RTC_CNTL_RTC_OPTIONS0:
            r = s->options0;
            break;
        case A_RTC_CNTL_RTC_RESET_STATE:
            r = s->reason;
            break;
        case A_RTC_CNTL_DIG_PWC:
            r = s->dig_pwc;
            break;
        case A_RTC_CNTL_RTC_WAKEUP_STATE:
            r = s->wakeup_state;
            break;
        case A_RTC_CNTL_RTC_SLP_WAKEUP_CAUSE:
            r = s->wakeup_cause;
            break;

        case A_RTC_CNTL_RTC_STORE0:
        case A_RTC_CNTL_RTC_STORE1:
        case A_RTC_CNTL_RTC_STORE2:
        case A_RTC_CNTL_RTC_STORE3:
            r = s->scratch_reg[(addr - A_RTC_CNTL_RTC_STORE0) / 4];
            break;

        case A_RTC_CNTL_RTC_STORE4:
        case A_RTC_CNTL_RTC_STORE5:
        case A_RTC_CNTL_RTC_STORE6:
        case A_RTC_CNTL_RTC_STORE7:
            r = s->scratch_reg[(addr - A_RTC_CNTL_RTC_STORE4) / 4 + 4];
            break;
        default:
#if RTCCNTL_WARNING
            /* Other registers are not supported yet */
            warn_report("[RTCCNTL] Unsupported read to %08lx", addr);
#endif
            break;
    }

    return r;
}


static void esp32c3_rtc_cntl_write(void* opaque, hwaddr addr, uint64_t value, unsigned int size)
{
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(opaque);
    const uint32_t c_value = value;

    switch(addr) {
        case A_RTC_CNTL_RTC_OPTIONS0:
            CLEAR_BIT(value, R_RTC_CNTL_RTC_OPTIONS0_SW_SYS_RST_SHIFT);
            CLEAR_BIT(value, R_RTC_CNTL_RTC_OPTIONS0_SW_PROCPU_RST_SHIFT);
            s->options0 = value;
            /* Check if we have to reset the CPU/machine */
            if (FIELD_EX32(c_value, RTC_CNTL_RTC_OPTIONS0, SW_SYS_RST)) {
                esp32c3_reset_request(opaque, ESP32C3_RTC_SW_SYS_RESET, 1);
            } else if (FIELD_EX32(c_value, RTC_CNTL_RTC_OPTIONS0, SW_PROCPU_RST)) {
                esp32c3_reset_request(opaque, ESP32C3_RTC_SW_CPU_RESET, 1);
            }
            break;

        case A_RTC_CNTL_DIG_PWC:
            s->dig_pwc = value;
            break;
        case A_RTC_CNTL_RTC_WAKEUP_STATE:
            s->wakeup_state = value;
            break;
        case A_RTC_CNTL_RTC_STATE0:
            if (FIELD_EX32(c_value, RTC_CNTL_RTC_STATE0, SLEEP_EN) &&
                FIELD_EX32(s->dig_pwc, RTC_CNTL_DIG_PWC, DG_WRAP_PD_EN)) {
                esp32c3_rtc_cntl_deep_sleep(s);
            }
            break;

        case A_RTC_CNTL_RTC_STORE0:
        case A_RTC_CNTL_RTC_STORE1:
        case A_RTC_CNTL_RTC_STORE2:
        case A_RTC_CNTL_RTC_STORE3:
            s->scratch_reg[(addr - A_RTC_CNTL_RTC_STORE0) / 4] = value;
            break;

        case A_RTC_CNTL_RTC_STORE4:
        case A_RTC_CNTL_RTC_STORE5:
        case A_RTC_CNTL_RTC_STORE6:
        case A_RTC_CNTL_RTC_STORE7:
            s->scratch_reg[(addr - A_RTC_CNTL_RTC_STORE4) / 4 + 4] = value;
            break;

        default:
#if RTCCNTL_WARNING
            /* Other registers are not supported yet */
            warn_report("[RTCCNTL] Unsupported write to %08lx (%08lx)", addr, value);
#endif
            break;
    }
}


static const MemoryRegionOps esp_rtc_cntl_ops = {
    .read =  esp32c3_rtc_cntl_read,
    .write = esp32c3_rtc_cntl_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
};


static void esp32c3_rtc_cntl_reset_hold(Object *obj, ResetType type)
{
    static bool first_boot = true;
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(obj);
    s->options0 = 0;
    /* wakeup_cause is what the reset that follows a deep sleep reads back */
    s->dig_pwc = 0;
    s->wakeup_state = 0;

    if (first_boot) {
        s->reason = ESP32C3_POWERON_RESET;
        first_boot = false;
    }

    qemu_irq_lower(s->cpu_reset);
}


static void esp32c3_rtc_cntl_realize(DeviceState *dev, Error **errp)
{
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(dev);
    esp32c3_rtc_cntl_reset_hold(OBJECT(dev), RESET_TYPE_COLD);

    s->wakeup.notify = esp32c3_rtc_cntl_wakeup;
    qemu_register_wakeup_notifier(&s->wakeup);
    qemu_register_wakeup_support();
}


static void esp32c3_rtc_cntl_init(Object *obj)
{
    ESP32C3RtcCntlState *s = ESP32C3_RTC_CNTL(obj);
    SysBusDevice *sbd = SYS_BUS_DEVICE(obj);

    memory_region_init_io(&s->iomem, obj, &esp_rtc_cntl_ops, s,
                          TYPE_ESP32C3_RTC_CNTL, ESP32C3_RTC_CNTL_IO_SIZE);
    sysbus_init_mmio(sbd, &s->iomem);

    /* Initialize ESP32C3_COUNT_RESET input lines, each representing a reset source (reason) */
    qdev_init_gpio_in(DEVICE(s), esp32c3_reset_request, ESP32C3_COUNT_RESET);
    /* Initialize the GPIO that will notify the CPU to reset itself */
    qdev_init_gpio_out_named(DEVICE(s), &s->cpu_reset, ESP32C3_RTC_CPU_RESET_GPIO, 1);
}


static void esp32c3_rtc_cntl_class_init(ObjectClass *klass, const void *data)
{
    DeviceClass *dc = DEVICE_CLASS(klass);
    ResettableClass *rc = RESETTABLE_CLASS(klass);

    rc->phases.hold = esp32c3_rtc_cntl_reset_hold;
    dc->realize = esp32c3_rtc_cntl_realize;
}


static const TypeInfo esp32c3_rtc_cntl_info = {
    .name = TYPE_ESP32C3_RTC_CNTL,
    .parent = TYPE_SYS_BUS_DEVICE,
    .instance_size = sizeof(ESP32C3RtcCntlState),
    .instance_init = esp32c3_rtc_cntl_init,
    .class_init = esp32c3_rtc_cntl_class_init
};


static void esp32c3_rtc_cntl_register_types(void)
{
    type_register_static(&esp32c3_rtc_cntl_info);
}


type_init(esp32c3_rtc_cntl_register_types)
