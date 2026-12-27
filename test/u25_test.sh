#!/bin/sh
# Update 25's host test, against a real Mbed TLS:  sh test/u25_test.sh <Mbed TLS source folder> [work folder] [-DBASE]
# On the build machine the folder is ESP-IDF's own copy, the one that goes into the watch (scripts/box_build.sh).
set -eu
MB=${1:?Mbed TLS source folder}; W=${2:-/tmp/u25}; shift; [ $# -eq 0 ] || shift
mkdir -p "$W/mbedtls"
[ -f "$W/mbedtls/done" ] || {
    ls "$MB"/library/*.c | (cd "$W/mbedtls" && xargs -P 4 -n 8 cc -O1 -w -I "$MB/include" -I "$MB/library" -c)
    touch "$W/mbedtls/done"
}
c++ -std=c++17 "$@" -I src -I "$MB/include" test/u25_test.cpp "$W"/mbedtls/*.o -o "$W/u25_test"
"$W/u25_test"
