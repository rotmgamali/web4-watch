# Compile watch update 23, pushing after every step

First act, before reading anything:
`git checkout -b cloud/watch-u23b && git commit --allow-empty -m "watch-u23b: started" && git push -u origin cloud/watch-u23b`

This repo is firmware for an ESP32-S3 watch. The code on `watch/fw-update-23-battery` has never been compiled. After EACH step
below, write its real output (the last 150 lines at most) to `out/step-<n>.txt`, commit and push, before the next step.
Run long commands in the background with their output in a file, and look at the file every minute.

1. `g++ -std=c++17 -I src test/u23_test.cpp -o /tmp/u23 && /tmp/u23`. Fix what is wrong, smallest change.
2. Which of these answer: `curl -sSI -m 20` on https://github.com/pioarduino/platform-espressif32/releases/download/55.03.311/platform-espressif32.zip,
   https://api.registry.platformio.org, https://components.espressif.com, https://dl.espressif.com, https://pypi.org.
3. `WEB4_BOX_DIR=/tmp/w-u23 WEB4_GIT_SHA=$(git rev-parse --short=8 HEAD) sh scripts/box_build.sh > /tmp/build.log 2>&1`. `custom_sdkconfig` in
   `platformio.ini` makes it rebuild the framework libraries from ESP-IDF, so it takes long. Compile errors: the smallest
   fix that keeps the meaning of the comment beside the code, each committed and pushed, then build again. If a download is
   blocked, write the exact URL and stop. Never remove `custom_sdkconfig` or the `#error` in `src/main.cpp`.
4. Push `out/u23/`: firmware.bin as `web4-watch-u23-app.bin`, firmware.factory.bin as `web4-watch-u23-merged-0x0.bin`, the
   `.elf` gzipped, `build-log.txt`, the sdkconfig the build used, and `SHA256SUMS`. In `out/RESULT.md`: the commit built, each test's own output
   line, flash and RAM use as printed, whether every `custom_sdkconfig` line really is in that sdkconfig, what you changed.
5. `WEB4_BOX_DIR=/tmp/w-u23 sh host/render.sh /tmp/shots`; push the pictures `batt-*`, `sync-home-overdue`, `sync-home-longest` under
   `out/u23/shots/` and say whether the link text on the left and the battery text on the right touch.
6. In a second clone, branch `watch/fw-back-24`, unchanged: `WEB4_BOX_DIR=/tmp/w-back WEB4_GIT_SHA=<its sha, 8 characters> sh
   scripts/box_build.sh`; push the same files under `out/back24/`.

Commit on a branch named cloud/watch-u23b, push it to origin, and open a pull request. Never push to the main branch, never
merge. Never push to `watch/*`.
