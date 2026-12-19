#!/bin/sh
# Build the off-device pictures on a build box, never on the Mac. Run from the repo root after a firmware
# build (it reuses the LVGL that PlatformIO fetched):  sh host/render.sh <out dir>
# The C compiler is zig's (pip "ziglang"), kept under /tmp/web4-watch-v1b like the rest of the toolchain.
set -eu
OUT=${1:?out dir}
W=/tmp/web4-watch-v1b
LV=.pio/libdeps/twatchs3_sx1262/lvgl
[ -f "$LV/lvgl.h" ] || { echo "no LVGL at $LV: run the firmware build first"; exit 1; }
"$W/venv/bin/python" -c "import ziglang, PIL" 2>/dev/null || python3 -m pip --python "$W/venv/bin/python" install -q ziglang pillow
ZIG="$W/venv/bin/python -m ziglang"
FLAGS="-O2 -DLV_CONF_INCLUDE_SIMPLE -Ihost -I$LV"
OBJ=$W/host-obj
mkdir -p "$OBJ" "$OUT"
export ZIG FLAGS OBJ
find "$LV/src" -name '*.c' | xargs -P 16 -I{} sh -c 'o="$OBJ/$(echo "{}" | tr / _).o"; [ -f "$o" ] || $ZIG cc -std=gnu99 $FLAGS -w -c "{}" -o "$o"'
for f in src/web4_art_data.c; do $ZIG cc -std=gnu99 $FLAGS -c "$f" -o "$OBJ/w_$(basename $f).o"; done
for f in src/web4_ui.cpp src/web4_art.cpp src/web4_fake.cpp host/render.cpp; do
    $ZIG c++ -std=c++17 $FLAGS -Wall -Wno-unused-function -c "$f" -o "$OBJ/w_$(basename $f).o"
done
$ZIG c++ "$OBJ"/*.o -o "$W/render" -lm
rm -f "$OUT"/*.rgb565
"$W/render" "$OUT"
"$W/venv/bin/python" host/pictures.py "$OUT"
