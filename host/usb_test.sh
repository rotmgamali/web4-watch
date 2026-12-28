#!/bin/sh
# The framework's own USB serial (HWCDC.cpp) with the chip and the Mac made up (host/usb_test.cpp):
#   sh host/usb_test.sh <folder with HWCDC.cpp and HWCDC.h> [work folder]
set -eu
F=${1:?folder with HWCDC.cpp}; W=${2:-/tmp/usb}
rm -rf "$W"; mkdir -p "$W"
cp "$F/HWCDC.cpp" "$F/HWCDC.h" "$W/"
for h in $(sed -n 's/^#include [<"]\([^>"]*\)[>"].*/\1/p' "$W/HWCDC.cpp" "$W/HWCDC.h" | sort -u); do
    case $h in HWCDC.h|string.h|inttypes.h) continue;; esac
    mkdir -p "$W/$(dirname "$h")"; echo '#include "usb_fakes.h"' > "$W/$h"
done
c++ -std=c++17 -w -I "$W" -I host -DHWCDC_CPP="\"$W/HWCDC.cpp\"" host/usb_test.cpp -o "$W/usb_test"
"$W/usb_test"
