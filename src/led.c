/*
 * This file is part of DeskHop (https://github.com/hrvach/deskhop).
 * Copyright (c) 2025 Hrvoje Cavrak
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, version 3.
 *
 * See the file LICENSE for the full license text.
 */

#include "main.h"

static const uint64_t short_idle_timeout_us = 1000000;
static const uint64_t long_idle_timeout_us = 120 * short_idle_timeout_us;

/* ==================================================== *
 * ========== Update pico and keyboard LEDs  ========== *
 * ==================================================== */

void set_keyboard_leds(uint8_t requested_led_state, device_t *state) {
    static uint8_t new_led_value;

    new_led_value = requested_led_state;
    if (state->keyboard_connected) {
        if(tuh_hid_set_report(state->kbd_dev_addr,
                              state->kbd_instance,
                              0,
                              HID_REPORT_TYPE_OUTPUT,
                              &new_led_value,
                              sizeof(uint8_t)))

            state->keyboard_leds_actual[BOARD_ROLE] = requested_led_state;
    }
}

static bool onboard_led_should_be_on(device_t *state) {
    if (state->active_output != BOARD_ROLE)
        return false;

    uint64_t inactivity = time_us_64() - state->last_activity[BOARD_ROLE];

    switch (state->config.led_mode) {
        case LED_SHORT_IDLE:
            return inactivity < short_idle_timeout_us;

        case LED_LONG_IDLE:
            return inactivity < long_idle_timeout_us;

        case LED_STATUS_ONLY:
        case LED_DISABLED:
            return false;

        case LED_ACTIVE_OUTPUT:
        default:
            return true;
    }
}

static void update_onboard_led(device_t *state) {
    bool desired_led_state = onboard_led_should_be_on(state);

    if (state->onboard_led_state != desired_led_state) {
        state->onboard_led_state = desired_led_state;
        gpio_put(GPIO_LED_PIN, state->onboard_led_state);
    }
}

void restore_leds(device_t *state) {
    state->onboard_led_state = onboard_led_should_be_on(state);
    gpio_put(GPIO_LED_PIN, state->onboard_led_state);

    /* Light up appropriate keyboard leds (if it's connected locally) */
    if (state->keyboard_connected) {
        uint8_t leds = state->keyboard_leds_desired[state->active_output];
        set_keyboard_leds(leds, state);
    }
}

uint8_t toggle_led(void) {
    uint8_t new_led_state = gpio_get(GPIO_LED_PIN) ^ 1;

    if (global_state.config.led_mode != LED_DISABLED)
        gpio_put(GPIO_LED_PIN, new_led_state);

    return new_led_state;
}

void blink_led(device_t *state) {
    /* Since LEDs might be ON previously, we go OFF, ON, OFF, ON, OFF */
    state->blinks_left     = 5;
    state->last_led_change = time_us_32();
}

void led_sync_task(device_t *state) {
    update_onboard_led(state);

    /* Check if keyboard LEDs need to be updated */
    if (state->keyboard_connected) {
        uint8_t desired_leds = state->keyboard_leds_desired[state->active_output];

        if (state->keyboard_leds_actual[BOARD_ROLE] != desired_leds)
            set_keyboard_leds(desired_leds, state);
    }
}

void led_blinking_task(device_t *state) {
    const int blink_interval_us = 80000; /* 80 ms off, 80 ms on */
    static uint8_t leds;

    /* If there is no more blinking to be done, exit immediately */
    if (state->blinks_left == 0)
        return;

    /* We have some blinks left to do, check if they are due, exit if not */
    if ((time_us_32()) - state->last_led_change < blink_interval_us)
        return;

    /* Toggle the LED state */
    uint8_t new_led_state = toggle_led();

    /* Also keyboard leds (if it's connected locally) since on-board leds are not visible */
    leds = new_led_state * 0x07; /* Numlock, capslock, scrollock */

    if (state->keyboard_connected)
        set_keyboard_leds(leds, state);

    /* Decrement the counter and update the last-changed timestamp */
    state->blinks_left--;
    state->last_led_change = time_us_32();

    /* Restore LEDs in the last pass */
    if (state->blinks_left == 0)
        restore_leds(state);
}

#ifdef DH_RP2040_ZERO
/* RP2040-Zero has a WS2812 RGB LED on GPIO16. Bit-banged (code runs from RAM at 120 MHz),
   so no PIO block is taken from PIO-USB. Colours are chosen to look the same whether the
   LED uses GRB or RGB order: blue = board A, yellow = board B. */
#define WS2812_PIN 16
#define WS2812_T0H 48  /* ~0.4 us */
#define WS2812_T1H 96  /* ~0.8 us */
#define WS2812_BIT 150 /* ~1.25 us */

static void ws2812_put(uint8_t g, uint8_t r, uint8_t b) {
    uint32_t grb  = ((uint32_t)g << 16) | ((uint32_t)r << 8) | b;
    uint32_t mask = 1u << WS2812_PIN;
    uint32_t irq  = save_and_disable_interrupts();

    for (int i = 23; i >= 0; i--) {
        uint32_t high = (grb >> i) & 1 ? WS2812_T1H : WS2812_T0H;
        sio_hw->gpio_set = mask;
        busy_wait_at_least_cycles(high);
        sio_hw->gpio_clr = mask;
        busy_wait_at_least_cycles(WS2812_BIT - high);
    }

    restore_interrupts(irq);
    busy_wait_us_32(80); /* latch */
}

void show_role_led(device_t *state) {
    gpio_init(WS2812_PIN);
    gpio_set_dir(WS2812_PIN, GPIO_OUT);
    gpio_put(WS2812_PIN, 0);
    busy_wait_us_32(80);

    if (state->board_role == OUTPUT_A)
        ws2812_put(0, 0, 40);   /* blue */
    else
        ws2812_put(30, 30, 0);  /* yellow */
}
#else
void show_role_led(device_t *state) {}
#endif
