# Build watch update 23 and its way back

First act, before reading anything:
`git checkout -b cloud/watch-u23 && git commit --allow-empty -m "watch-u23: started" && git push -u origin cloud/watch-u23`

You build firmware for an ESP32-S3 watch in this repo. Nothing here can reach a real watch: never claim it works on one.
The code on `watch/fw-update-23-battery` has never been compiled. Make it compile, make every test pass, and bring back
the images. Read first: `platformio.ini`, `scripts/box_build.sh`, `src/web4_batt.h`, `test/u23_test.cpp`, and
`git diff eb07e8c9 origin/watch/fw-update-23-battery`.

## The job, in this order

1. **The host tests first** (no firmware needed): `test/u23_test.cpp` with g++ (its first lines say how). `logic_test`,
   `u20_test` and `u21_test` need ArduinoJson, which the firmware build fetches; `scripts/box_build.sh` runs all four.
2. **The way back:** in a second clone, branch `watch/fw-back-24`, with its own `WEB4_BOX_DIR` (a folder of its own: its
   framework libraries must be the stock ones, never the rebuilt ones):
   `WEB4_BOX_DIR=/tmp/w-back WEB4_GIT_SHA=<its sha, 8 characters> sh scripts/box_build.sh`. Change nothing on that branch.
3. **Update 23:** from `watch/fw-update-23-battery`:
   `WEB4_BOX_DIR=/tmp/w-u23 WEB4_GIT_SHA=<sha of the commit built, 8 characters> sh scripts/box_build.sh`.
   `custom_sdkconfig` in `platformio.ini` makes the platform (pioarduino 55.03.311) build the Arduino framework libraries again from
   ESP-IDF 5.5, so this build needs more downloads and time than usual. If a download is blocked, write down the exact
   host and URL that was refused and stop there: do not swap the platform, and do not remove `custom_sdkconfig` or the
   `#error` in `src/main.cpp`, because an image without them is the old battery life under a new number.
4. **Compile errors:** the smallest fix that keeps the meaning of the comment beside the code. Commit each on
   `cloud/watch-u23`, the message saying what was wrong. The image must be built from a commit that is pushed.
5. **Check the settings really landed:** in the sdkconfig the build used, every line of `custom_sdkconfig` is set, and
   `CONFIG_BT_CTRL_SLEEP_MODE_EFF=1`, `CONFIG_BT_CTRL_SLEEP_CLOCK_EFF=1`. Compare that file with the stock one from
   the way back's framework libraries and list every other line that differs.
6. **The pictures:** `WEB4_BOX_DIR=/tmp/w-u23 sh host/render.sh /tmp/shots`. Look at `batt-*`, `sync-home-overdue`,
   `sync-home-longest` and `demo-home`: the link text on the left and the battery text on the right must not touch.

## Bring back, on `cloud/watch-u23`

- `out/u23/` and `out/back24/`: `web4-watch-<name>-app.bin` (firmware.bin), `web4-watch-<name>-merged-0x0.bin`
  (firmware.factory.bin), the `.elf` gzipped, `build-log.txt`, and one `SHA256SUMS` over them, made after the copy.
- `out/u23/shots/`: the pictures named in step 6. `out/u23/sdkconfig` and `out/u23/sdkconfig.diff`.
- `out/RESULT.md`: the commit each image was built from, each test's own output line, free flash and RAM as the build
  prints them for both images, what you had to change, and what you could not do. Say what you ran and what you did not.

Commit on a branch named cloud/watch-u23, push it to origin, and open a pull request. Never push to the main branch, never
merge. Never push to `watch/*`.
