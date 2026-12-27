#!/bin/sh
# src/web4_ble.cpp itself, driven from the phone's side (host/ble_test.cpp):  sh host/ble_test.sh <Mbed TLS source folder> [work folder] [-DBASE]
# Run after test/u25_test.sh with the same folders: it uses the Mbed TLS built there.
set -eu
MB=${1:?Mbed TLS source folder}; W=${2:-/tmp/u25}; shift; [ $# -eq 0 ] || shift
rm -rf "$W/fakes"; mkdir -p "$W/fakes/freertos" "$W/fakes/nimble/nimble/host/include/host"
for h in Arduino.h NimBLEDevice.h NimBLEHIDDevice.h Preferences.h esp_heap_caps.h esp_random.h freertos/idf_additions.h \
         nimble/nimble/host/include/host/ble_store.h; do
    echo '#include "ble_fakes.h"' > "$W/fakes/$h"
done
c++ -std=c++17 "$@" -I "$W/fakes" -I host -I src -I "$MB/include" host/ble_test.cpp "$W"/mbedtls/*.o -o "$W/ble_test"
"$W/ble_test"
