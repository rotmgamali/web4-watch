#!/bin/sh
# The framework's own pin file (esp32-hal-gpio.c) after a crash restart, with the pins made up (host/gpio_test.c):
#   sh host/gpio_test.sh <folder with esp32-hal-gpio.c> [work folder]
set -eu
F=${1:?folder with esp32-hal-gpio.c}; W=${2:-/tmp/gpio}
rm -rf "$W"; mkdir -p "$W/driver"
cp "$F/esp32-hal-gpio.c" "$W/core_gpio.c"
for h in $(sed -n 's/^ *#include [<"]\([^>"]*\)[>"].*/\1/p' "$W/core_gpio.c" | sort -u) driver/gpio.h; do
    mkdir -p "$W/$(dirname "$h")"; echo '#include "gpio_fakes.h"' > "$W/$h"
done
${CC:-cc} -std=gnu11 -O1 -w -I "$W" -I host -I src -DGPIO_C="\"$W/core_gpio.c\"" host/gpio_test.c -o "$W/gpio_test"
"$W/gpio_test"
# and setup() does it first
awk '/^void setup\(\)/{s=1} s&&/web4PinsQuiet\(/{q=NR} s&&/instance.begin\(/{b=NR; exit} END{if(!q||!b||q>b){print "WRONG setup() does not quiet the wake pins before the maker starts them"; exit 1}}' src/main.cpp
