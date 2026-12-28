// What the framework's HWCDC.cpp asks of the chip, FreeRTOS and ESP-IDF, made up just far enough for host/usb_test.cpp: the USB
// port with its 64-byte packet, a Mac that takes packets only while somebody reads, and a clock that moves only while the code waits.
#pragma once
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <algorithm>
#include <string>

#define SOC_USB_SERIAL_JTAG_SUPPORTED 1
#define ARDUINO_USB_MODE 1
#define ARDUINO_USB_CDC_ON_BOOT 1
#define ARDUINO_ISR_ATTR
#define ARDUINO_SERIAL_EVENT_TASK_PRIORITY 1
#define ARDUINO_SERIAL_EVENT_TASK_STACK_SIZE 1
#define log_e(...)
#define log_w(...)
#define isr_log_e(...)

// ---------- the clock, the port and the Mac ----------
enum { USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY = 1, USB_SERIAL_JTAG_INTR_SERIAL_OUT_RECV_PKT = 2, USB_SERIAL_JTAG_INTR_BUS_RESET = 4,
       USB_SERIAL_JTAG_LL_INTR_MASK = 7 };
inline uint32_t fakeMs, intRaw = USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY, intEna;
inline bool plugged = true, reading = true, packetWaits, inIsr;
inline std::string fifo, mac;  // the packet in the port; everything the Mac's log got
inline void (*isr)(void *);
inline void (*onMs)();         // the test's look at every millisecond (the watchdog)
inline void irq()
{
    while (isr && !inIsr && (intRaw & intEna)) {
        inIsr = true;
        isr(nullptr);
        inIsr = false;
    }
}
inline void waitMs(uint32_t ms)
{
    while (ms--) {
        fakeMs++;
        for (int i = 0; i < 8 && plugged && reading && packetWaits; i++) {  // the Mac asks many times a millisecond
            mac += fifo;
            fifo.clear();
            packetWaits = false;
            intRaw |= USB_SERIAL_JTAG_INTR_SERIAL_IN_EMPTY;
            irq();
        }
        if (onMs) onMs();
    }
}
inline void delay(uint32_t ms) { waitMs(ms); }
inline bool usb_serial_jtag_is_connected() { return plugged; }  // start-of-frame ticks: they come whether or not anybody reads
inline void usb_serial_jtag_ll_ena_intr_mask(uint32_t m) { intEna |= m; }
inline void usb_serial_jtag_ll_disable_intr_mask(uint32_t m) { intEna &= ~m; }
inline uint32_t usb_serial_jtag_ll_get_intsts_mask() { return intRaw & intEna; }
inline void usb_serial_jtag_ll_clr_intsts_mask(uint32_t m) { intRaw &= ~m; }
inline int usb_serial_jtag_ll_txfifo_writable() { return !packetWaits; }
inline void usb_serial_jtag_ll_txfifo_flush() { packetWaits = true; }  // with nothing in it: an empty packet, which the Mac takes too
inline uint32_t usb_serial_jtag_ll_write_txfifo(const uint8_t *p, uint32_t n)
{
    if (packetWaits) return 0;
    n = std::min<uint32_t>(n, 64 - fifo.size());
    fifo.append((const char *)p, n);
    return n;
}
inline uint32_t usb_serial_jtag_ll_read_rxfifo(uint8_t *, uint32_t) { return 0; }

// ---------- FreeRTOS: one task and the interrupt ----------
typedef int BaseType_t;
typedef unsigned UBaseType_t;
typedef int portMUX_TYPE;
#define portBASE_TYPE int
#define portMUX_INITIALIZER_UNLOCKED 0
enum { pdFALSE, pdTRUE, pdPASS = pdTRUE, portTICK_PERIOD_MS = 1, tskNO_AFFINITY = -1 };
#define portENTER_CRITICAL_SAFE(m)
#define portEXIT_CRITICAL_SAFE(m) irq()  // an interrupt just allowed is taken as the critical section ends
#define portENTER_CRITICAL_ISR(m)
#define portEXIT_CRITICAL_ISR(m)
#define portYIELD_FROM_ISR()
inline bool xPortInIsrContext() { return inIsr; }
typedef bool *SemaphoreHandle_t;
inline SemaphoreHandle_t xSemaphoreCreateMutex() { return new bool(true); }
inline int xSemaphoreTake(SemaphoreHandle_t, uint32_t) { return pdPASS; }
inline void xSemaphoreGive(SemaphoreHandle_t) {}
inline void vSemaphoreDelete(SemaphoreHandle_t s) { delete s; }
typedef void *QueueHandle_t;
inline QueueHandle_t xQueueCreate(size_t, size_t) { static int q; return &q; }
inline void vQueueDelete(QueueHandle_t) {}
inline int xQueueSendFromISR(QueueHandle_t, const void *, int *) { return pdTRUE; }
inline int uxQueueMessagesWaiting(QueueHandle_t) { return 0; }
inline int xQueuePeek(QueueHandle_t, void *, int) { return pdFALSE; }
inline int xQueueReceive(QueueHandle_t, void *, int) { return pdFALSE; }

struct Ring { size_t cap; std::string q, out; bool taken; };
typedef Ring *RingbufHandle_t;
enum { RINGBUF_TYPE_BYTEBUF };
inline RingbufHandle_t xRingbufferCreate(size_t n, int) { return new Ring{n, "", "", false}; }
inline void vRingbufferDelete(RingbufHandle_t r) { delete r; }
inline size_t xRingbufferGetCurFreeSize(RingbufHandle_t r) { return r->cap - r->q.size(); }
inline size_t xRingbufferGetMaxItemSize(RingbufHandle_t r) { return r->cap; }
inline void vRingbufferGetInfo(RingbufHandle_t r, void *, void *, void *, void *, UBaseType_t *n) { *n = r->q.size(); }
inline int xRingbufferSend(RingbufHandle_t r, void *p, size_t n, uint32_t ticks)
{
    for (;; ticks--) {
        if (r->cap - r->q.size() >= n) return r->q.append((const char *)p, n), pdTRUE;
        if (!ticks) return pdFALSE;
        waitMs(1);
    }
}
inline int xRingbufferSendFromISR(RingbufHandle_t r, void *p, size_t n, void *) { return xRingbufferSend(r, p, n, 0); }
inline void *xRingbufferReceiveUpTo(RingbufHandle_t r, size_t *n, uint32_t, size_t max)
{
    *n = 0;
    if (r->taken || r->q.empty()) return nullptr;
    *n = std::min(max, r->q.size());
    r->out = r->q.substr(0, *n);
    r->q.erase(0, *n);
    r->taken = true;
    return &r->out[0];
}
inline void *xRingbufferReceiveUpToFromISR(RingbufHandle_t r, size_t *n, size_t max) { return xRingbufferReceiveUpTo(r, n, 0, max); }
inline void vRingbufferReturnItem(RingbufHandle_t r, void *) { r->taken = false; }
inline void vRingbufferReturnItemFromISR(RingbufHandle_t r, void *, int *) { r->taken = false; }

// ---------- ESP-IDF and Arduino, unused here ----------
typedef int esp_err_t;
enum { ESP_OK, ESP_FAIL = -1, ESP_EVENT_ANY_ID = -1 };
typedef const char *esp_event_base_t;
typedef void *esp_event_loop_handle_t;
typedef void (*esp_event_handler_t)(void *, esp_event_base_t, int32_t, void *);
#define ESP_EVENT_DECLARE_BASE(b) extern esp_event_base_t const b
#define ESP_EVENT_DEFINE_BASE(b) esp_event_base_t const b = #b
struct esp_event_loop_args_t { int queue_size; const char *task_name; int task_priority, task_stack_size, task_core_id; };
inline int esp_event_isr_post_to(void *, esp_event_base_t, int, void *, size_t, int *) { return ESP_OK; }
inline int esp_event_loop_create(const esp_event_loop_args_t *, esp_event_loop_handle_t *) { return ESP_FAIL; }
inline int esp_event_handler_register_with(void *, esp_event_base_t, int, esp_event_handler_t, void *) { return ESP_OK; }
inline void esp_event_loop_delete(void *) {}
typedef void *intr_handle_t;
enum { ETS_USB_SERIAL_JTAG_INTR_SOURCE };
inline int esp_intr_alloc(int, int, void (*f)(void *), void *, intr_handle_t *h) { isr = f; *h = &isr; irq(); return ESP_OK; }
inline void esp_intr_free(intr_handle_t) { isr = nullptr; }
enum { USB_INT_PHY0_DM_GPIO_NUM = 19, USB_INT_PHY0_DP_GPIO_NUM, OUTPUT_OPEN_DRAIN = 0, LOW = 0, ESP32_BUS_TYPE_USB_DM = 0, ESP32_BUS_TYPE_USB_DP };
inline bool perimanClearPinBus(int) { return true; }
inline void *perimanGetBusDeinit(int) { return nullptr; }
inline void perimanSetBusDeinit(int, bool (*)(void *)) {}
inline bool perimanSetPinBus(int, int, void *, int, int) { return true; }
inline void pinMode(int, int) {}
inline void digitalWrite(int, int) {}
struct FakeUsbReg { struct { int phy_sel, pad_pull_override, dp_pullup, usb_pad_enable; } conf0; };
inline FakeUsbReg USB_SERIAL_JTAG;
inline void uartSetDebug(void *) {}
inline void ets_install_putc1(void *) {}
inline void ets_install_putc2(void (*)(char)) {}

struct Stream {  // Arduino's Print, as far as the watch uses it: println is two writes, printf is one
    virtual ~Stream() {}
    virtual size_t write(const uint8_t *, size_t) = 0;
    void println(const char *s)
    {
        write((const uint8_t *)s, strlen(s));
        write((const uint8_t *)"\r\n", 2);
    }
    void printf(const char *f, ...)
    {
        char b[512];
        va_list a;
        va_start(a, f);
        int n = vsnprintf(b, sizeof(b), f, a);
        va_end(a);
        write((const uint8_t *)b, n);
    }
};
