#!/bin/sh
# Build the watch firmware on a build box, never on the Mac.
# Run from the unpacked repo:  WEB4_GIT_SHA=<sha8> sh scripts/box_build.sh
# Everything (venv, PlatformIO, toolchains, libraries) stays under /tmp/web4-watch.
set -eu
: "${WEB4_GIT_SHA:?set WEB4_GIT_SHA to the commit being built}"
export WEB4_GIT_SHA
W=/tmp/web4-watch
export PLATFORMIO_CORE_DIR="$W/pio"

[ -x "$W/venv/bin/pio" ] || { python3 -m venv "$W/venv" && "$W/venv/bin/pip" install -q platformio esptool; }
"$W/venv/bin/pio" --version
"$W/venv/bin/python" -m esptool version | tail -1

nice -n 15 "$W/venv/bin/pio" run -e twatchs3_sx1262

# Host check of the pure logic; with no g++ on the box, the zig toolchain from pip (inside the venv) compiles it.
if command -v g++ >/dev/null; then
    CXX="g++"
else
    "$W/venv/bin/pip" install -q ziglang && CXX="$W/venv/bin/python -m ziglang c++"
fi
$CXX -std=c++17 -I src test/logic_test.cpp -o "$W/logic_test"
"$W/logic_test"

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
