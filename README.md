# Web4 watch firmware

The software for Web4's watch, a LILYGO T-Watch S3 (ESP32-S3, 16 MB flash, 8 MB PSRAM, SX1262 radio variant).

## v0: bring-up

v0 proves every part of the watch works, with Web4's name on it. It does not talk to Web4OS yet.

What it does:

- **Screen:** "Web4" and a status line (battery percent, voltage, a bolt while charging, a Wi-Fi mark when joined) above six pages: Home, Tone, Microphone, Wi-Fi, Motion, Power. Swipe, or tap the screen, to go to the next page.
- **Side button (the crown):** a short press is the "action" for the page you are on, with one short buzz. Never hold it: a long hold turns the watch off (the maker says 6 seconds; the maker's library sets the power chip to 4).
  - Tone: plays a 1 kHz tone. If you hear it, a speaker is fitted.
  - Microphone: shows "Listening", buzzes, records 5 seconds (16 kHz, mono, 16-bit) with a level meter, buzzes, then plays it back.
  - Wi-Fi: tries the saved network again.
  - Power: runs the self-test and shows a summary.
- **Charge limit:** at start the battery charge current is set to 125 mA (the maker says under 130 mA, or the 470 mAh battery can be damaged), read back, and printed on the serial port.
- **Wi-Fi with no password in the image:** with no saved network, the watch opens its own open network `Web4-Watch-XXXX` (the last four characters of its own id). Join it from a phone; the setup page opens by itself (or go to `192.168.4.1`). Pick your network, type its password, save. The network is kept in the watch's own storage (NVS) and nowhere else. The watch then joins, shows the signal strength and its address, fetches the time (and sets its clock chip), and does one HTTPS GET of `https://api.web4guru.com/healthz`, showing "Web4 reached" or the error. The certificate is checked against the public ISRG roots in `src/web4_roots.h`. If the saved network cannot be joined within 20 seconds, the setup network opens again; the watch keeps retrying the saved network every 30 seconds while no phone is on the setup network.
  - **iPhone Personal Hotspot:** works (it is 2.4 GHz), but turn on **Maximize Compatibility** in Settings > Personal Hotspot first. Save the hotspot's name and password from the setup page, leave the watch's network, and turn the hotspot on: the watch joins within 30 seconds.
- **Motion:** says which accelerometer is fitted (BMA423 or BMA456, it depends on the production batch), counts steps, and shows the last tilt or double-tap.
- **Sleep:** after 30 seconds untouched the screen goes off and the watch light-sleeps; a tap or the side button wakes it. While USB power is connected, or while the setup network is open, only the screen goes off: the chip stays awake so the serial self-test still answers and a phone can still reach the setup page.
- **Self-test, for a machine to read:** over the USB serial port at 115200, at start and whenever the single character `t` arrives, one line per part:

  ```
  SELFTEST <part> <ok|fail|absent> <key=value ...>
  ```

  for `pmu`, `charge_limit`, `display`, `touch`, `haptic`, `accel`, `rtc`, `mic`, `amp`, `wifi`, `psram`, `flash`, then `SELFTEST done fw=<version> build=<git sha>`. It also prints `EVENT button`, `EVENT touch`, `EVENT wake source=<button|touch>` and a few others (`EVENT sleep`, `EVENT wifi_joined ...`, `EVENT web4 code=...`). It never prints a Wi-Fi password.
  - `display ok` means the screen was set up: its read line is not wired, so it cannot be read back.
  - `amp ok` means the amplifier took the audio; whether a speaker is fitted needs an ear (the Tone page).
  - `wifi` is `absent` with no saved network, `fail` when saved but not joined, `ok` when joined.

Not in v0: Web4OS, pairing, cards, Bluetooth, LoRa (the radio is set up by the maker's library and put to sleep with the watch), the IR emitter (its pin is held low: a shop review reports heat when it is driven), any always-on listening.

## Versions (all pinned)

- Platform: pioarduino `platform-espressif32` release 55.03.311 (Arduino-ESP32 3.3.11), the maker's own choice.
- Board: `boards/lilygo-t-watch-s3.json` and `variants/lilygo_twatch_s3/pins_arduino.h`, copied unchanged from the maker.
- LilyGoLib: commit `7d81fa3690783fb5f97ae11e1c11b052af63c486` (library 0.4.0, 14 Dec 2026). `src/lv_conf.h` and `scripts/platformio_build.py` are copied unchanged from that commit (MIT, `scripts/LICENSE.LilyGoLib`).
- Libraries, at the exact versions in the maker's `platformio.ini`: LVGL 9.6.0, RadioLib 7.7.1, SensorLib 0.5.2, Button2 2.7.0, Adafruit PN532 1.3.4, Adafruit BusIO 1.17.4, Adafruit TCA8418 1.0.2, ST25R3916-NFC-RFAL 1.0.1, PU2CLR SI4735 2.1.8 (the dependencies LilyGoLib's own `library.json` declares).
- Partition table: the board's default, `app3M_fat9M_16MB.csv`.

## How it is built

Never on Andrew's Mac. On a build box (`paperclip-build-01` or `-02`), from a `git archive` of this repo:

```sh
WEB4_GIT_SHA=<sha8> sh scripts/box_build.sh
```

The script makes a Python venv, installs PlatformIO and esptool into it, keeps every toolchain inside `/tmp/web4-watch`, runs `pio run -e twatchs3_sx1262`, runs the small host test of `src/web4_logic.h`, and checks the merged image (size, the ESP image byte 0xE9 at 0x0 and at 0x10000, `esptool image-info`). `scripts/web4_build.py` stamps the git sha into the firmware. The platform itself writes the one merged image (bootloader, partition table, boot_app0, app) for address 0x0 on every build: `.pio/build/twatchs3_sx1262/firmware.factory.bin`, handed over as `web4-watch-v0-merged-0x0.bin`.

## How the pen flashes it

From the Mac, with esptool: see `FLASH.md`, which goes beside every handed-over image. In short: back up the whole 16 MB flash first, write the merged image at 0x0, then turn the watch off and on (it has no reset button).

## Back to the maker's factory image

The maker's factory image for this watch, `twatchs3-sx1262-factory-20260919-0x0.bin`, is in LilyGoLib's `firmware/` folder and is handed over beside every image with its sha256 and source URL. Write it at 0x0 the same way, or use the maker's web flasher (desktop Chrome or Edge): https://xinyuan-lilygo.github.io/LilyGoLib/web-flasher/ . The full backup taken before the first flash is the other way back.
