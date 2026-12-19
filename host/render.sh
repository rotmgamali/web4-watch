#!/bin/sh
# Build the off-device pictures on a build box, never on the Mac. Run from the repo root after a firmware
# build (it reuses the LVGL that PlatformIO fetched):  sh host/render.sh <out dir>
# The C compiler is zig's (pip "ziglang"), kept under $WEB4_BOX_DIR (default /tmp/web4-watch) like the rest of the toolchain.
set -eu
OUT=${1:?out dir}
W=${WEB4_BOX_DIR:-/tmp/web4-watch}
LV=.pio/libdeps/twatchs3_sx1262/lvgl
[ -f "$LV/lvgl.h" ] || { echo "no LVGL at $LV: run the firmware build first"; exit 1; }
"$W/venv/bin/python" -c "import ziglang, PIL" 2>/dev/null || python3 -m pip --python "$W/venv/bin/python" install -q ziglang pillow
ZIG="$W/venv/bin/python -m ziglang"
# -fno-vectorize: zig's clang 23 loop vectorizer miscompiles the art's dither loop (stripes; -O1 too). -O0,
# -fno-vectorize and a UBSan build all draw it right and UBSan reports nothing. The ART CHECK in render.cpp, and
# the same line in the watch's self-test, catch it if it ever comes back.
FLAGS="-O2 -fno-vectorize -DLV_CONF_INCLUDE_SIMPLE -Ihost -I$LV -I.pio/libdeps/twatchs3_sx1262/ArduinoJson/src"
OBJ=$W/host-obj-nv
mkdir -p "$OBJ" "$OUT"
find "$LV/src" -name '*.c' > "$W/lv-sources.txt"
n=0
while read -r f; do  # LVGL itself, 16 at a time, once (objects are kept between runs)
    o="$OBJ/lv_$(echo "$f" | tr / _).o"
    [ -f "$o" ] && continue
    $ZIG cc -std=gnu99 $FLAGS -w -c "$f" -o "$o" &
    n=$((n + 1))
    [ $n -lt 16 ] || { wait; n=0; }
done < "$W/lv-sources.txt"
wait
[ "$(ls "$OBJ"/lv_*.o | wc -l)" -eq "$(wc -l < "$W/lv-sources.txt")" ] || { echo "LVGL host compile incomplete"; exit 1; }
for f in src/web4_art_data.c; do $ZIG cc -std=gnu99 $FLAGS -c "$f" -o "$OBJ/w_$(basename $f).o"; done
for f in src/web4_ui.cpp src/web4_art.cpp src/web4_fake.cpp src/web4_backend.cpp host/render.cpp; do
    $ZIG c++ -std=c++17 $FLAGS -Wall -Wno-unused-function -c "$f" -o "$OBJ/w_$(basename $f).o"
done
$ZIG c++ "$OBJ"/*.o -o "$W/render" -lm
rm -f "$OUT"/*.rgb565
"$W/render" "$OUT"
"$W/venv/bin/python" host/pictures.py "$OUT"
