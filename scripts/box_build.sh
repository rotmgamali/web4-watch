#!/bin/sh
# Build the watch firmware on a build box, never on the Mac.
# Run from the unpacked repo:  WEB4_GIT_SHA=<sha8> sh scripts/box_build.sh
# Everything (venv, PlatformIO, toolchains, libraries) stays under /tmp/web4-watch.
set -eu
: "${WEB4_GIT_SHA:?set WEB4_GIT_SHA to the commit being built}"
export WEB4_GIT_SHA
W=${WEB4_BOX_DIR:-/tmp/web4-watch}
export PLATFORMIO_CORE_DIR="$W/pio"

# Some boxes have no ensurepip: then the venv is made bare and the system pip installs into it.
pipi() { if [ -x "$W/venv/bin/pip" ]; then "$W/venv/bin/pip" install -q "$@"; else python3 -m pip --python "$W/venv/bin/python" install -q "$@"; fi; }
[ -x "$W/venv/bin/python" ] || python3 -m venv "$W/venv" 2>/dev/null || python3 -m venv --clear --without-pip "$W/venv"
[ -x "$W/venv/bin/pio" ] || pipi platformio esptool
[ -x "$W/venv/bin/uv" ] || pipi uv  # pioarduino makes its own venv with the uv beside python, which needs no ensurepip (the box has none)
"$W/venv/bin/pio" --version
"$W/venv/bin/python" -m esptool version | tail -1

nice -n 15 "$W/venv/bin/pio" run -e twatchs3_sx1262

# The host check: g++ if the box has it, else zig's C++ compiler (pip "ziglang"), kept under $W.
if command -v g++ >/dev/null; then CXX=g++; else
    "$W/venv/bin/python" -c "import ziglang" 2>/dev/null || pipi ziglang
    CXX="$W/venv/bin/python -m ziglang c++"
fi
# ArduinoJson (header only) as PlatformIO fetched it, for the SYNC checks.
$CXX -std=c++17 -I src -I .pio/libdeps/twatchs3_sx1262/ArduinoJson/src test/logic_test.cpp -o "$W/logic_test" && "$W/logic_test"
# update 20's items 1 to 4 (test/u20_test.cpp says how its red run was made)
$CXX -std=c++17 -I src -I .pio/libdeps/twatchs3_sx1262/ArduinoJson/src test/u20_test.cpp -o "$W/u20_test" && "$W/u20_test"
# update 21's HID parser, wall and reports (test/u21_test.cpp says how its red run was made)
$CXX -std=c++17 -I src test/u21_test.cpp -o "$W/u21_test" && "$W/u21_test"
# update 23's battery rules and its record in flash
$CXX -std=c++17 -I src test/u23_test.cpp -o "$W/u23_test" && "$W/u23_test"
# update 30: Utah time before the first SYNC and after a restart; the framework's USB serial, as changed, with nobody reading
$CXX -std=c++17 -I src -I .pio/libdeps/twatchs3_sx1262/ArduinoJson/src test/u30_test.cpp src/web4_fake.cpp -o "$W/u30_test" && "$W/u30_test"
sh host/usb_test.sh "$W/pio/packages/framework-arduinoespressif32/cores/esp32" "$W/usb"
# and its pins after a crash restart, a wake line held
sh host/gpio_test.sh "$W/pio/packages/framework-arduinoespressif32/cores/esp32" "$W/gpio"
# update 25's key, seal and beat, against the app's vectors and the Mbed TLS that is in the image
MB=$(ls -d "$W"/pio/packages/framework-espidf*/components/mbedtls/mbedtls | head -1)
sh test/u25_test.sh "$MB" "$W/u25"
# the Bluetooth file that joins them, driven from the phone's side with the chip made up
sh host/ble_test.sh "$MB" "$W/u25"

IMG=.pio/build/twatchs3_sx1262/firmware.factory.bin  # merged 0x0 image, written by the platform
"$W/venv/bin/python" - "$IMG" <<'EOF'
import sys
d = open(sys.argv[1], "rb").read()
assert 1 << 20 < len(d) <= 16 << 20, "size %d is not plausible for a 16 MB part" % len(d)
assert d[0] == 0xE9, "no ESP image byte at 0x0 (bootloader)"
assert d[0x10000] == 0xE9, "no ESP image byte at 0x10000 (app)"
print("IMAGE CHECK ok size=%d magic@0x0=0x%02X magic@0x10000=0x%02X" % (len(d), d[0], d[0x10000]))
EOF
"$W/venv/bin/python" -m esptool --chip esp32s3 image-info "$IMG"
sha256sum "$IMG"
echo "BOX BUILD DONE"
