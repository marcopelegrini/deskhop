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

/* Lets the keyboard and trackpad of the computer this board is plugged into (e.g. a laptop) work on the other
 * computer. A helper on that computer (misc/macos-bridge) captures them while the other output is active
 * and sends them here over the USB serial (CDC) interface.
 *
 * Computer -> board frame: 0x02 <type> <8-byte payload> <XOR of type and payload>
 *   'K' keyboard: 8-byte boot keyboard report
 *   'M' trackpad: buttons, x and y movement (int16 little endian, already in screen coordinates), wheel, pan (int8)
 *   'S' switch to the other output, as if the mouse crossed the border: y position (int16 little endian, screen
 *       coordinates); ignored unless this board's output is active
 * Board -> computer line:  "DESKHOP-KBD role=A active=B\r\n", sent on every output change and
 *                          every 500 ms, so the helper knows when to capture input.
 */

#include "main.h"

#ifdef DH_CDC_KEYBOARD

#define CDC_KBD_START       0x02
#define CDC_PAYLOAD_LEN     8
#define CDC_KBD_FRAME_LEN   (2 + CDC_PAYLOAD_LEN + 1)
#define CDC_KBD_QUEUE_LEN   64
#define CDC_KBD_GAP_US      50000  /* A frame split by a longer pause is stale, start over */
#define CDC_STATUS_EVERY_US 500000

typedef struct {
    uint8_t type;
    uint8_t payload[CDC_PAYLOAD_LEN];
} cdc_frame_t;

static bool is_frame_type(uint8_t byte) {
    return byte == 'K' || byte == 'M' || byte == 'S';
}

/* Frame parser, only used on core0 (from tud_cdc_rx_cb) */
static uint8_t frame[CDC_KBD_FRAME_LEN];
static uint8_t frame_pos;
static uint32_t last_byte_time;

void cdc_keyboard_init(device_t *state) {
    queue_init(&state->cdc_kbd_queue, sizeof(cdc_frame_t), CDC_KBD_QUEUE_LEN);
}

bool cdc_keyboard_rx_idle(void) {
    return frame_pos == 0 || (uint32_t)(time_us_32() - last_byte_time) > CDC_KBD_GAP_US;
}

void cdc_keyboard_rx_byte(uint8_t byte, device_t *state) {
    if (cdc_keyboard_rx_idle())
        frame_pos = 0;

    last_byte_time = time_us_32();

    if (frame_pos == 0 && byte != CDC_KBD_START)
        return;

    /* Resynchronize if the second byte isn't the expected type */
    if (frame_pos == 1 && !is_frame_type(byte)) {
        frame_pos = (byte == CDC_KBD_START) ? 1 : 0;
        return;
    }

    frame[frame_pos++] = byte;

    if (frame_pos < CDC_KBD_FRAME_LEN)
        return;

    frame_pos = 0;

    if (calc_checksum(&frame[1], 1 + CDC_PAYLOAD_LEN) != frame[CDC_KBD_FRAME_LEN - 1])
        return;

    /* Keyboard, mouse and output state live on core1, hand the frame over */
    queue_try_add(&state->cdc_kbd_queue, &frame[1]);
}

static void process_cdc_kbd_report(hid_keyboard_report_t *report, device_t *state) {
    hid_keyboard_report_t combined;
    hotkey_combo_t *hotkey;

    /* No more keys accepted if we're about to reboot */
    if (state->reboot_requested)
        return;

    memcpy(&state->cdc_kbd_state, report, sizeof(hid_keyboard_report_t));

    combine_kbd_states(state, &combined);
    hotkey = check_all_hotkeys(&combined, state);

    if (hotkey != NULL) {
        if (hotkey->acknowledge)
            blink_led(state);

        hotkey->action_handler(state, report);

        if (!hotkey->pass_to_os)
            return;
    }

    /* The computer we're plugged into already gets its own keyboard, never type the keys twice. */
    if (CURRENT_BOARD_IS_ACTIVE_OUTPUT) {
        memset(&state->cdc_kbd_state, 0, sizeof(hid_keyboard_report_t));
        return;
    }

    send_key(report, state);
}

static int16_t read_int16(const uint8_t *data) {
    return (int16_t)(data[0] | (data[1] << 8));
}

/* Trackpad of the computer we're plugged into. That computer handles it itself while its own output is active. */
static void process_cdc_mouse(const uint8_t *payload, device_t *state) {
    if (state->reboot_requested || CURRENT_BOARD_IS_ACTIVE_OUTPUT)
        return;

    mouse_values_t values = {
        .buttons = payload[0],
        .move_x  = read_int16(&payload[1]),
        .move_y  = read_int16(&payload[3]),
        .wheel   = (int8_t)payload[5],
        .pan     = (int8_t)payload[6],
    };

    process_scaled_mouse_values(state, &values);
}

/* The trackpad pushed past the edge towards the other computer: switch like a mouse crossing the border there. */
static void process_cdc_switch(const uint8_t *payload, device_t *state) {
    output_t *output = &state->config.output[state->active_output];

    /* Already switched, e.g. by the board's own mouse */
    if (state->reboot_requested || !CURRENT_BOARD_IS_ACTIVE_OUTPUT)
        return;

    if (output->pos != LEFT && output->pos != RIGHT)
        return;

    state->pointer_y = move_and_keep_on_screen(read_int16(payload), 0);
    state->pointer_x = (output->pos == LEFT) ? MAX_SCREEN_COORD : MIN_SCREEN_COORD;

    do_screen_switch(state, (output->pos == LEFT) ? RIGHT : LEFT);
}

/* Core1: apply the frames received over CDC */
void process_cdc_kbd_task(device_t *state) {
    cdc_frame_t frame;

    while (queue_try_remove(&state->cdc_kbd_queue, &frame)) {
        switch (frame.type) {
            case 'K':
                process_cdc_kbd_report((hid_keyboard_report_t *)frame.payload, state);
                break;
            case 'M':
                process_cdc_mouse(frame.payload, state);
                break;
            case 'S':
                process_cdc_switch(frame.payload, state);
                break;
        }
    }
}

/* Core0: tell the helper which output is active, so it knows when to capture keys */
void cdc_keyboard_status_task(device_t *state) {
    static uint8_t last_output = 0xFF;
    static uint64_t last_sent  = 0;

    char line[] = "DESKHOP-KBD role=? active=?\r\n";
    uint64_t now = time_us_64();
    uint8_t active_output = state->active_output;

    /* Nobody is listening (DTR not set), start fresh when the helper opens the port */
    if (!tud_cdc_connected()) {
        last_output = 0xFF;
        return;
    }

    if (active_output == last_output && now - last_sent < CDC_STATUS_EVERY_US)
        return;

    line[17] = BOARD_ROLE == OUTPUT_A ? 'A' : 'B';
    line[26] = active_output == OUTPUT_A ? 'A' : 'B';

    /* If the helper stopped reading, don't block, try again later */
    if (tud_cdc_write_available() < sizeof(line) - 1)
        return;

    tud_cdc_write(line, sizeof(line) - 1);
    tud_cdc_write_flush();

    last_output = active_output;
    last_sent   = now;
}

#endif
