// The S3's pins as ESP-IDF 5.5.5's gpio.c drives them, for the framework's own esp32-hal-gpio.c (host/gpio_test.sh).
// `chip` is what a processor reset leaves alone; everything else is RAM and is new in each boot (a fork).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

#define ARDUINO_ISR_ATTR
#define ARDUINO_ISR_FLAG 0
#define SOC_GPIO_PIN_COUNT 49
#define ESP_IDF_VERSION_VAL(a, b, c) (((a) << 16) | ((b) << 8) | (c))
#define ESP_IDF_VERSION ESP_IDF_VERSION_VAL(5, 5, 5)
#define log_e(...)
#define log_w(...)
#define INPUT 0x01
#define OUTPUT 0x03
#define PULLUP 0x04
#define INPUT_PULLUP 0x05
#define PULLDOWN 0x08
#define OPEN_DRAIN 0x10
#define RISING 0x01
#define FALLING 0x02
#define ONLOW_WE 0x0C
#define ONHIGH_WE 0x0D

typedef int esp_err_t;
enum { ESP_OK = 0, ESP_ERR_INVALID_STATE = 0x103 };
typedef int gpio_num_t;
typedef enum { GPIO_INTR_DISABLE, GPIO_INTR_POSEDGE, GPIO_INTR_NEGEDGE, GPIO_INTR_ANYEDGE, GPIO_INTR_LOW_LEVEL, GPIO_INTR_HIGH_LEVEL } gpio_int_type_t;
enum { GPIO_MODE_DISABLE = 0, GPIO_MODE_DEF_OD = 4, GPIO_PULLUP_DISABLE = 0, GPIO_PULLUP_ENABLE, GPIO_PULLDOWN_DISABLE = 0, GPIO_PULLDOWN_ENABLE };
typedef struct { uint64_t pin_bit_mask; int mode, pull_up_en, pull_down_en; gpio_int_type_t intr_type; } gpio_config_t;

typedef struct {
    struct { unsigned int_type; } pin[SOC_GPIO_PIN_COUNT];
    bool ena[SOC_GPIO_PIN_COUNT], high[SOC_GPIO_PIN_COUNT];
} Chip;
extern Chip *chip;
typedef struct { Chip *dev; } gpio_hal_context_t;
#define GPIO_LL_GET_HW(n) chip
#define GPIO_PORT_0 0

static struct { void (*fn)(void *); void *arg; } isr[SOC_GPIO_PIN_COUNT];
static bool isrOn, inIsr;

// The interrupt, taken as soon as anything lets it be. An enabled pin whose level is there fires again at once; a pin
// with no handler is only cleared (gpio_isr_loop). The processor serves the highest pending number first, the tick's is
// lower (allocated earlier), so while this goes round no tick comes: a million rounds are the watchdog's 300 ms.
static void take(void)
{
    if (!isrOn || inIsr) return;
    inIsr = true;
    for (long n = 0;; n++) {
        int p = 0;
        for (; p < SOC_GPIO_PIN_COUNT; p++)
            if (chip->ena[p] && (chip->pin[p].int_type == (chip->high[p] ? GPIO_INTR_HIGH_LEVEL : GPIO_INTR_LOW_LEVEL))) break;
        if (p == SOC_GPIO_PIN_COUNT) break;
        if (n > 1000000) _Exit(5);  // reason 5
        if (isr[p].fn) isr[p].fn(isr[p].arg);
    }
    inIsr = false;
}

static esp_err_t gpio_intr_enable(gpio_num_t p) { chip->ena[p] = true; take(); return ESP_OK; }
static esp_err_t gpio_intr_disable(gpio_num_t p) { chip->ena[p] = false; return ESP_OK; }
static esp_err_t gpio_set_intr_type(gpio_num_t p, gpio_int_type_t t) { chip->pin[p].int_type = t; take(); return ESP_OK; }
static esp_err_t gpio_wakeup_enable(gpio_num_t p, gpio_int_type_t t) { return gpio_set_intr_type(p, t); }
static esp_err_t gpio_wakeup_disable(gpio_num_t p) { (void)p; return ESP_OK; }
static esp_err_t gpio_install_isr_service(int flags) { (void)flags; isrOn = true; take(); return ESP_OK; }
static esp_err_t gpio_isr_handler_add(gpio_num_t p, void (*fn)(void *), void *arg)
{
    gpio_intr_disable(p);
    isr[p].fn = fn;
    isr[p].arg = arg;
    return gpio_intr_enable(p);
}
static esp_err_t gpio_isr_handler_remove(gpio_num_t p) { gpio_intr_disable(p); isr[p].fn = NULL; isr[p].arg = NULL; return ESP_OK; }
static esp_err_t gpio_config(const gpio_config_t *c)
{
    for (int p = 0; p < SOC_GPIO_PIN_COUNT; p++) {
        if (!((c->pin_bit_mask >> p) & 1)) continue;
        gpio_set_intr_type(p, c->intr_type);
        if (c->intr_type) gpio_intr_enable(p);
        else gpio_intr_disable(p);
    }
    return ESP_OK;
}
static void gpio_set_level(gpio_num_t p, int v) { (void)p; (void)v; }
static int gpio_get_level(gpio_num_t p) { return chip->high[p]; }
static void gpio_hal_input_enable(gpio_hal_context_t *h, int p) { (void)h; (void)p; }

enum { ESP32_BUS_TYPE_GPIO };
static void *perimanGetPinBus(int p, int t) { (void)p; (void)t; return NULL; }
static bool perimanSetBusDeinit(int t, bool (*f)(void *)) { (void)t; (void)f; return true; }
static bool perimanClearPinBus(int p) { (void)p; return true; }
static bool perimanSetPinBus(int p, int t, void *b, int n, int c) { (void)p; (void)t; (void)b; (void)n; (void)c; return true; }
