// A crash restart and esp_restart() reset the processors, not the pins: each keeps the interrupt type it had. The wake
// pins are LEVEL interrupts (sleepBegin), and the framework's pinMode() switches a pin's interrupt back on if it finds a
// type there, before anyone has given it a handler. With the line held (a finger, a tilt not yet read) nothing switches
// it off again: it fires without end, the tick starves, and the interrupt watchdog restarts the watch, for ever.
// So: called first in setup(), before any pin has a handler. C as well as C++, for host/gpio_test.c.
#pragma once
#include <driver/gpio.h>

static inline void web4PinsQuiet(const uint8_t *pins, int n)
{
    for (int i = 0; i < n; i++) {
        gpio_intr_disable((gpio_num_t)pins[i]);
        gpio_set_intr_type((gpio_num_t)pins[i], GPIO_INTR_DISABLE);
        gpio_wakeup_disable((gpio_num_t)pins[i]);
    }
}
