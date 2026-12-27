// What src/web4_ble.cpp asks of the chip, Arduino and NimBLE 2.5.1, made up just far enough for host/ble_test.cpp to be the phone:
// the pairing store, the flash, the clock and the radio are plain variables here. host/ble_test.sh puts it in place of every
// header the file includes. It proves how the watch's own code joins up, nothing about the radio or the real library.
#pragma once
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <deque>
#include <functional>
#include <map>
#include <string>
#include <vector>

// ---------- Arduino ----------
struct String : std::string {
    String(const char *s = "") : std::string(s) {}
    String(const std::string &s) : std::string(s) {}
    template <class T> String operator+(T v) const { return add(v); }
    String &operator+=(const String &o) { append(o); return *this; }
private:
    String add(const char *s) const { return String((const std::string &)*this + s); }
    String add(const String &s) const { return String((const std::string &)*this + s.c_str()); }
    String add(long long n) const { return String((const std::string &)*this + std::to_string(n)); }
};
inline uint32_t fakeMs = 1000;
inline uint32_t millis() { return fakeMs; }
inline void delay(uint32_t ms) { fakeMs += ms; }
struct FakeSerial {
    std::string out, all;  // out: since the test last looked
    void add(const std::string &s) { out += s, all += s; }
    void println(const char *s) { add(std::string(s) + "\n"); }
    void printf(const char *f, ...)
    {
        char b[512];
        va_list a;
        va_start(a, f);
        vsnprintf(b, sizeof(b), f, a);
        va_end(a);
        add(b);
    }
    void flush() {}
};
inline FakeSerial Serial;

// ---------- the chip: random bytes (the test's own first), flash ----------
inline std::string rngNext;
inline void esp_fill_random(void *p, size_t n)
{
    static uint8_t k = 1;
    for (size_t i = 0; i < n; i++) ((uint8_t *)p)[i] = i < rngNext.size() ? (uint8_t)rngNext[i] : k++;
    rngNext.erase(0, n);
}
inline uint32_t esp_random() { uint32_t r; esp_fill_random(&r, 4); return r; }
inline std::map<std::string, std::string> nvs;  // "namespace/key"
inline bool nvsBroken;                          // a write that does not land
struct Preferences {
    std::string ns;
    bool begin(const char *n, bool readOnly)
    {
        ns = std::string(n) + "/";
        auto it = nvs.lower_bound(ns);
        return !readOnly || (it != nvs.end() && !it->first.compare(0, ns.size(), ns));
    }
    void end() {}
    bool isKey(const char *k) { return nvs.count(ns + k); }
    void remove(const char *k) { nvs.erase(ns + k); }
    size_t getBytesLength(const char *k) { return isKey(k) ? nvs[ns + k].size() : 0; }
    size_t getBytes(const char *k, void *p, size_t n) { memcpy(p, nvs[ns + k].data(), n); return n; }
    size_t putBytes(const char *k, const void *p, size_t n) { if (!nvsBroken) nvs[ns + k] = std::string((const char *)p, n); return n; }
    bool getBool(const char *k, bool d) { return isKey(k) ? nvs[ns + k] == "1" : d; }
    void putBool(const char *k, bool v) { nvs[ns + k] = v ? "1" : "0"; }
};

// ---------- FreeRTOS: one thread, so a queue is a list and a task runs at once ----------
struct FakeQueue { size_t room, size; std::deque<std::string> q; };
typedef FakeQueue *QueueHandle_t;
enum { pdFALSE, pdTRUE, pdPASS = pdTRUE };
#define MALLOC_CAP_SPIRAM 0
inline QueueHandle_t xQueueCreate(size_t n, size_t size) { return new FakeQueue{n, size, {}}; }
inline QueueHandle_t xQueueCreateWithCaps(size_t n, size_t size, int) { return xQueueCreate(n, size); }
inline int xQueueSend(QueueHandle_t q, const void *p, int)
{
    if (q->q.size() >= q->room) return pdFALSE;
    q->q.push_back(std::string((const char *)p, q->size));
    return pdTRUE;
}
inline int xQueueReceive(QueueHandle_t q, void *p, int)
{
    if (q->q.empty()) return pdFALSE;
    memcpy(p, q->q.front().data(), q->size);
    q->q.pop_front();
    return pdTRUE;
}
inline void xQueueReset(QueueHandle_t q) { q->q.clear(); }
inline int xTaskCreate(void (*f)(void *), const char *, int, void *arg, int, void *) { f(arg); return pdPASS; }
inline void vTaskDelete(void *) {}

// ---------- NimBLE ----------
enum { BLE_HS_CONN_HANDLE_NONE = 0xFFFF, BLE_GAP_LE_PHY_2M_MASK = 2, BLE_HS_ADV_F_DISC_GEN = 2, BLE_HS_ADV_F_BREDR_UNSUP = 4,
       GENERIC_HID = 0x3C0, BLE_HS_IO_DISPLAY_YESNO = 1 };
namespace NIMBLE_PROPERTY { enum { WRITE_NR = 1, WRITE_ENC = 2, WRITE_AUTHEN = 4, NOTIFY = 8 }; }
struct ble_addr_t { uint8_t type, val[6]; };
struct NimBLEAddress {
    ble_addr_t a{};
    NimBLEAddress(uint8_t who = 0) { a.val[0] = who; }
    const ble_addr_t *getBase() const { return &a; }
    std::string toString() const { return "phone" + std::to_string(a.val[0]); }
};
struct NimBLEConnInfo {
    uint16_t h = BLE_HS_CONN_HANDLE_NONE;
    NimBLEAddress who;
    bool enc = false, auth = false, bond = false;
    uint16_t getConnHandle() const { return h; }
    NimBLEAddress getIdAddress() const { return who; }
    bool isBonded() const { return bond; }
    bool isEncrypted() const { return enc; }
    bool isAuthenticated() const { return auth; }
    uint16_t getConnInterval() const { return 24; }
    uint16_t getConnLatency() const { return 0; }
    uint16_t getConnTimeout() const { return 600; }
};
inline NimBLEConnInfo phone;                           // the one link
inline std::vector<uint8_t> bonds;                     // the pairing store
inline std::vector<std::string> up;                    // every frame the watch sent on UP
struct Report { uint16_t chr; std::string b; };
inline std::vector<Report> played;                     // every HID report sent
inline bool subscribedAll = true;                      // the phone listens to every characteristic

struct NimBLEAttValue {
    std::string s;
    const uint8_t *data() const { return (const uint8_t *)s.data(); }
    size_t length() const { return s.size(); }
};
struct NimBLECharacteristic;
struct NimBLECharacteristicCallbacks {
    virtual void onWrite(NimBLECharacteristic *, NimBLEConnInfo &) {}
    virtual void onSubscribe(NimBLECharacteristic *, NimBLEConnInfo &, uint16_t) {}
};
struct NimBLECharacteristic {
    uint16_t handle;
    NimBLECharacteristicCallbacks *cb = nullptr;
    NimBLEAttValue v;
    void setCallbacks(NimBLECharacteristicCallbacks *c) { cb = c; }
    NimBLEAttValue getValue() { return v; }
    uint16_t getHandle() const { return handle; }
    bool notify(const uint8_t *p, size_t n, uint16_t)
    {
        if (handle < 100) up.push_back(std::string((const char *)p, n));
        else played.push_back({handle, std::string((const char *)p, n)});
        return true;
    }
};
inline NimBLECharacteristic *downFake, *upFake;
struct NimBLEUUID { NimBLEUUID(const char *) {} NimBLEUUID(uint16_t) {} };
struct NimBLEService {
    NimBLECharacteristic *createCharacteristic(const char *, uint32_t props)
    {
        auto *c = new NimBLECharacteristic{(uint16_t)props};
        return (props & NIMBLE_PROPERTY::NOTIFY ? upFake : downFake) = c;
    }
};
struct NimBLERemoteCharacteristic {
    template <class F> bool subscribe(bool, F) { return true; }
    uint16_t getHandle() const { return 0; }
};
struct NimBLERemoteService { NimBLERemoteCharacteristic *getCharacteristic(const char *) { return nullptr; } };
struct NimBLEClient { NimBLERemoteService *getService(const char *) { return nullptr; } };
struct NimBLEServer;
struct NimBLEServerCallbacks {
    virtual void onConnect(NimBLEServer *, NimBLEConnInfo &) {}
    virtual void onDisconnect(NimBLEServer *, NimBLEConnInfo &, int) {}
    virtual void onMTUChange(uint16_t, NimBLEConnInfo &) {}
    virtual uint32_t onPassKeyDisplay() { return 0; }
    virtual void onConfirmPassKey(NimBLEConnInfo &, uint32_t) {}
    virtual void onAuthenticationComplete(NimBLEConnInfo &) {}
};
struct NimBLEServer {
    NimBLEServerCallbacks *cb = nullptr;
    void setCallbacks(NimBLEServerCallbacks *c, bool) { cb = c; }
    void advertiseOnDisconnect(bool) {}
    NimBLEService *createService(const char *) { return new NimBLEService; }
    void start() {}
    void sendServiceChangedIndication() {}
    void setDataLen(uint16_t, uint16_t) {}
    void updatePhy(uint16_t, int, int, int) {}
    void updateConnParams(uint16_t, uint16_t, uint16_t, uint16_t, uint16_t) {}
    NimBLEConnInfo getPeerInfoByHandle(uint16_t) { return phone; }
    NimBLEClient *getClient(uint16_t) { return nullptr; }
    void disconnect(uint16_t) { gone(); }
    void gone()  // the link ends, whoever ended it
    {
        NimBLEConnInfo was = phone;
        phone = NimBLEConnInfo();
        if (was.h != BLE_HS_CONN_HANDLE_NONE) cb->onDisconnect(this, was, 0x13);
    }
};
inline NimBLEServer *serverFake;
struct NimBLEAdvertisementData {
    void setFlags(int) {}
    void addServiceUUID(NimBLEUUID) {}
    void setAppearance(int) {}
    void addData(const uint8_t *, size_t) {}
    void setName(const char *) {}
};
struct NimBLEAdvertising {
    bool on = false;
    void stop() { on = false; }
    bool start() { return on = true; }
    bool isAdvertising() { return on; }
    void setMinInterval(uint16_t) {}
    void setMaxInterval(uint16_t) {}
    void setAdvertisementData(NimBLEAdvertisementData &) {}
    void setScanResponseData(NimBLEAdvertisementData &) {}
    void enableScanResponse(bool) {}
};
struct NimBLEDevice {
    static bool init(const char *) { return true; }
    static bool deinit(bool) { return true; }
    static void setMTU(int) {}
    static void setSecurityAuth(bool, bool, bool) {}
    static void setSecurityIOCap(int) {}
    static NimBLEServer *createServer() { return serverFake = new NimBLEServer; }
    static NimBLEAdvertising *getAdvertising() { static NimBLEAdvertising a; return &a; }
    static void stopAdvertising() { getAdvertising()->stop(); }
    static NimBLEAddress getAddress() { return NimBLEAddress(); }
    static void startSecurity(uint16_t) {}
    static void injectConfirmPasskey(const NimBLEConnInfo &, bool) {}
    static int getNumBonds() { return (int)bonds.size(); }
    static bool isBonded(const NimBLEAddress &a)
    {
        for (uint8_t b : bonds) if (b == a.a.val[0]) return true;
        return false;
    }
    static bool deleteBond(const NimBLEAddress &a)
    {
        for (size_t i = 0; i < bonds.size(); i++) if (bonds[i] == a.a.val[0]) return bonds.erase(bonds.begin() + i), true;
        return false;
    }
    static bool deleteAllBonds() { bonds.clear(); return true; }
};
struct NimBLEHIDDevice {
    NimBLEHIDDevice(NimBLEServer *) {}
    void setManufacturer(const char *) {}
    void setPnp(int, int, int, int) {}
    void setHidInfo(int, int) {}
    void setReportMap(uint8_t *, size_t) {}
    void setBatteryLevel(uint8_t) {}
    NimBLECharacteristic *getInputReport(uint8_t id) { return new NimBLECharacteristic{(uint16_t)(100 + id)}; }  // 101 to 103
    NimBLECharacteristic *getOutputReport(uint8_t) { return nullptr; }
};
struct ble_store_key_cccd { ble_addr_t peer_addr; uint16_t chr_val_handle; };
struct ble_store_value_cccd { uint16_t flags; };
inline int ble_store_read_cccd(const ble_store_key_cccd *, ble_store_value_cccd *v) { v->flags = subscribedAll; return 0; }
inline int ble_gattc_exchange_mtu(uint16_t, void *, void *) { return 0; }
inline int ble_gattc_write_flat(uint16_t, uint16_t, const void *, size_t, void *, void *) { return 0; }
inline int ble_gap_read_le_phy(uint16_t, uint8_t *t, uint8_t *r) { *t = *r = 2; return 0; }
