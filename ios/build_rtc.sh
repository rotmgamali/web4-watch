#!/bin/bash
# The data channel for the broadcast extension: libdatachannel (MPL-2.0) with Mbed TLS (Apache-2.0), both unmodified,
# built from pinned commits into Vendor/<sdk>/libweb4rtc.a. Runs on the hosted Mac only; Vendor/ is never committed.
set -euo pipefail
cd "$(dirname "$0")"
LDC=af4d275e6a61ba3da7ed83dec8d2edb63f51a2bc   # v0.25.0
MBED=80f401715ae67e45961973e01cc087ea3765f38b  # mbedtls-3.6.8 (tag or commit)
SRC=${RUNNER_TEMP:-/tmp}/rtc-src
fetch() { # url sha dir
  git init -q "$3"; git -C "$3" fetch -q --depth 1 "$1" "$2"; git -C "$3" checkout -q FETCH_HEAD
  git -C "$3" submodule update -q --init --depth 1 "${@:4}"
}
rm -rf "$SRC" Vendor; mkdir -p "$SRC" Vendor/include
fetch https://github.com/paullouisageneau/libdatachannel "$LDC" "$SRC/ldc" deps/plog deps/usrsctp deps/libjuice
fetch https://github.com/Mbed-TLS/mbedtls "$MBED" "$SRC/mbed"
for f in MBEDTLS_SSL_DTLS_SRTP MBEDTLS_THREADING_C MBEDTLS_THREADING_PTHREAD; do python3 "$SRC/mbed/scripts/config.py" -f "$SRC/mbed/include/mbedtls/mbedtls_config.h" set $f; done
for SDK in iphoneos iphonesimulator; do
  B=$SRC/$SDK; P=$B/prefix
  IOS="-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$SDK -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=17.0 -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_POLICY_VERSION_MINIMUM=3.5"
  cmake -S "$SRC/mbed" -B "$B/mbed" $IOS -DCMAKE_INSTALL_PREFIX="$P" -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF -DMBEDTLS_FATAL_WARNINGS=OFF > "$B-mbed.log" 2>&1 || { tail -40 "$B-mbed.log"; exit 1; }
  cmake --build "$B/mbed" -j4 --target install > "$B-mbed.log" 2>&1 || { tail -40 "$B-mbed.log"; exit 1; }
  cmake -S "$SRC/ldc" -B "$B/ldc" $IOS -DUSE_MBEDTLS=ON -DNO_MEDIA=ON -DNO_WEBSOCKET=ON -DNO_EXAMPLES=ON -DNO_TESTS=ON -DBUILD_SHARED_LIBS=OFF \
    -DCMAKE_PREFIX_PATH="$P" -DCMAKE_FIND_ROOT_PATH="$P" -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=BOTH \
    -DMbedTLS_DIR="$P/lib/cmake/MbedTLS" > "$B-ldc.log" 2>&1 || { tail -40 "$B-ldc.log"; exit 1; }
  cmake --build "$B/ldc" -j4 --target datachannel-static > "$B-ldc.log" 2>&1 || { grep -m20 -i 'error' "$B-ldc.log"; tail -20 "$B-ldc.log"; exit 1; }
  mkdir -p "Vendor/$SDK"
  # only the archives this build made, whatever each project calls its folder
  find "$B/ldc" "$P/lib" -name '*.a' | sort | tee "$B.list"
  xargs libtool -static -no_warning_for_no_symbols -o "Vendor/$SDK/libweb4rtc.a" < "$B.list"
  ls -l "Vendor/$SDK"
done
cp "$SRC/ldc/include/rtc/rtc.h" "$SRC/ldc/include/rtc/version.h" Vendor/include/
printf 'module CRtc {\n  header "rtc.h"\n  export *\n}\n' > Vendor/include/module.modulemap
