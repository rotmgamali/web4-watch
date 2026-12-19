# Web4 watch firmware

The software for Web4's watch, a LILYGO T-Watch S3 (ESP32-S3, 16 MB flash, 8 MB PSRAM, SX1262 radio variant).

## v1a: Bluetooth pipe, phone notifications, battery log, updates over Wi-Fi

Everything in v0 below, plus:

- **The Bluetooth pipe** to the phone app, exactly as `PIPE.md` (the contract with the app) gives it: one private service, `DOWN` (write without response, encryption required) and `UP` (notify, sent only on an encrypted link); frames `stream(1) type(1) seq(2, big-endian)` plus up to MTU-7 bytes; credits per stream, granted by the phone, one per `DATA`; `PING` on stream 0xFF answered by `PONG` with the same seq and payload. Pairing is numeric comparison: six digits on the watch and the phone; tap Pair on the phone and press the side button on the watch. Bonds are kept in NVS; a link that fails encryption deletes that phone's bond and advertises again. Advertising: 20 ms for 30 s after a drop, then 1022.5 ms. Connection: 300-315 ms idle, 15-30 ms while frames flow.
  - **Test mode (v1a):** `DATA` the phone sends is echoed on the same stream (it needs credit); `DATA` on stream 0 carrying `BURST` and one count byte makes the watch send that many 240-byte frames whose byte i is `(seq + i) & 0xFF`. Build piece 4 replaces the echo with the TLS relay.
- **The iPhone's notifications (ANCS)** on the same link: each new notification's app, title and first line on the Phone page, with a buzz (none for silent ones; none for old ones replayed on connect). Serial shows the app id and the lengths only, never the text.
- **Battery log:** one sample a minute (voltage, percent, USB, link held, screen) in memory that survives a reset; `p` on the serial port prints it with the average current over the latest stretch on battery with the link held and the screen off. The power chip has no current sensor, so the current comes from the gauge's percent drop: it needs a few hours. On battery with the screen off, Wi-Fi goes off and the processor drops to 80 MHz; the chip does not light-sleep, because that would drop the Bluetooth link and the prebuilt Arduino core has no automatic light sleep.
- **Updates over Wi-Fi, with rollback.** The flash has two app slots (the board's default table: `app0`/`app1`, 3 MB each, plus `otadata`). On a known Wi-Fi and on the charger, after the clock is set, the watch asks one HTTPS address for a manifest `{"seq","version","size","sha256","url"}` (30 s after joining, then every 6 hours). It takes an image only if `seq` is higher than its own and is not one that already failed, downloads it into the other slot, checks its sha256 before switching, and restarts. The new image boots "pending" (the maker's bootloader is built with rollback on) and is kept only when it is healthy: the screen is up and Bluetooth advertises. If it restarts first, the bootloader boots the old one; if it hangs for 90 s, it rolls itself back. The screen says "Updating, keep on charger" while it runs; the running version and update number are on the Home page and the Power page.
  - The manifest address, an optional token and an optional pinned certificate live in NVS (namespace `web4ota`), set only over the USB serial port (`ota url <https address>`, `ota token <t>`, `ota ca <base64 of one PEM>`, `ota show`, `ota check`; `-` clears). They are never in the source, the image or a log (lengths only).
  - `scripts/ota_serve.py` is the smallest server: the Mac serves the manifest and image over HTTPS on its own network with a self-signed certificate the watch pins.
- **Several Wi-Fi networks:** up to four, entered on a phone through the watch's own setup network, kept in NVS only; the watch joins the strongest one it sees. The setup network closes itself after 5 minutes with no phone on it.
- **Serial:** `t` self-test (now also `ble`, `ota` and `heap` lines; `amp ok` now means only that the sound channel opened), `p` battery log, `f` forget every Bluetooth bond.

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

Never on the Mac that flashes the watch. On a build box (`paperclip-build-01` or `-02`), from a `git archive` of this repo:

```sh
WEB4_GIT_SHA=<sha8> sh scripts/box_build.sh
```

The script makes a Python venv, installs PlatformIO and esptool into it, keeps every toolchain inside `/tmp/web4-watch`, runs `pio run -e twatchs3_sx1262`, runs the small host test of `src/web4_logic.h`, and checks the merged image (size, the ESP image byte 0xE9 at 0x0 and at 0x10000, `esptool image-info`). `scripts/web4_build.py` stamps the git sha into the firmware. The platform itself writes the one merged image (bootloader, partition table, boot_app0, app) for address 0x0 on every build: `.pio/build/twatchs3_sx1262/firmware.factory.bin`, handed over as `web4-watch-v0-merged-0x0.bin`.

## How the pen flashes it

From the Mac, with esptool: see `FLASH.md`, which goes beside every handed-over image. In short: back up the whole 16 MB flash first, write the merged image at 0x0, then turn the watch off and on (it has no reset button).

## Back to the maker's factory image

The maker's factory image for this watch, `twatchs3-sx1262-factory-20260919-0x0.bin`, is in LilyGoLib's `firmware/` folder and is handed over beside every image with its sha256 and source URL. Write it at 0x0 the same way, or use the maker's web flasher (desktop Chrome or Edge): https://xinyuan-lilygo.github.io/LilyGoLib/web-flasher/ . The full backup taken before the first flash is the other way back.
