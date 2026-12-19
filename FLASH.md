# Flashing the Web4 watch (for the pen, on the Mac)

Files beside this one (in `wearable/firmware-out/<version>-<sha8>/`):

- `web4-watch-<version>-merged-0x0.bin`: the Web4 image, merged, written at address 0x0, with its sha256 in the `.sha256` file beside it.
- The way back: the maker's factory image `twatchs3-sx1262-factory-20260919-0x0.bin` (in `wearable/firmware-out/v0-160484f2/`, with its sha256 and source URL) and the watch's own full backup `wearable/backup/factory-flash-20261219T042710Z.bin`.

The watch: Micro-USB (a DATA cable, not charge-only), native USB, shows up as `/dev/cu.usbmodem*` with no driver. It has no reset button.

## 0. Tools and checks

The proven esptool 5.7.0 (with pyserial 3.5) is already installed; use its full path every time (an alias does not survive between shell calls):

```sh
ESPTOOL=~/Documents/web4-program/wearable/tools/.venv/bin/esptool
PY=~/Documents/web4-program/wearable/tools/.venv/bin/python
cd ~/Documents/web4-program/wearable/firmware-out/<version>-<sha8>
shasum -a 256 -c web4-watch-*-merged-0x0.bin.sha256
```

The check must say `OK`. (esptool 5 spells the commands `read-flash` / `write-flash`.)

## 1. Find the port

Turn the watch on (press the crown about 2 s). Plug it in.

```sh
ls /dev/cu.usbmodem*
PORT=/dev/cu.usbmodemXXXX
```

## 2. Back up first, if this watch has no backup yet

```sh
$ESPTOOL --chip esp32s3 --port $PORT --baud 921600 read-flash 0 0x1000000 watch-backup-$(date -u +%Y%m%dT%H%M%SZ).bin
ls -l watch-backup-*.bin    # must be exactly 16777216 bytes
```

The first watch already has one (`wearable/backup/factory-flash-20261219T042710Z.bin`).

## 3. Write the Web4 image at 0x0

```sh
$ESPTOOL --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 web4-watch-*-merged-0x0.bin
```

The address must be 0x0 (not 0x1000). Writing a new image also forgets the saved Wi-Fi network and every Bluetooth bond (both live in NVS): on the iPhone, Settings > Bluetooth > the watch > Forget This Device before pairing again.

## 4. Power off and on

The watch has no reset button. If it does not start by itself after "Hard resetting via RTS pin", hold the crown until the screen goes dark (4 s with this library), let go, then press it about 2 s. The screen should show "Web4".

## 5. Read the serial port (no one needs to look at the watch)

DTR and RTS are kept low so opening the port does not reset the chip (a reset would also keep, but restart, the battery log's clock).

```sh
$PY - "$PORT" t <<'EOF'
import sys, time, serial
p = serial.Serial(); p.port = sys.argv[1]; p.baudrate = 115200; p.timeout = 1
p.dtr = False; p.rts = False; p.open()
time.sleep(0.5); p.reset_input_buffer(); p.write(sys.argv[2].encode())
end = time.time() + 10
while time.time() < end:
    line = p.readline().decode(errors="replace").strip()
    if line: print(line)
    if line.startswith(("SELFTEST done", "POWER done")): break
EOF
```

Send `t` for the self-test, `p` for the battery log, `f` to forget every Bluetooth bond. To watch everything live, put `x` (any other letter) as the command and raise the 10 s.

Expect one `SELFTEST <part> <ok|fail|absent> ...` line for pmu, charge_limit, display, touch, haptic, accel, rtc, mic, amp, wifi, psram, flash, ble, then `SELFTEST done fw=<version> build=<sha8>`. `charge_limit` must read `read_ma=125`.

## 6. Wi-Fi, first time

On a phone, join the open network `Web4-Watch-XXXX` shown on the watch's Wi-Fi page within 5 minutes of it opening (it closes itself after 5 minutes with no phone on it; a side-button press on the Wi-Fi page opens it again). The setup page opens by itself (or go to 192.168.4.1). Pick the network, type the password, Save. For an iPhone Personal Hotspot: turn on Maximize Compatibility.

## Rescue (from the maker's quick start)

If the port keeps connecting and disconnecting, or the upload will not start:

1. Open the back cover and lift the battery out (do not pull its wires).
2. Connect the USB.
3. Press and hold the crown until the serial port disappears.
4. Hold BOOT (under the back cover, near the battery). While holding BOOT, press the crown for one second.
5. The port reappears (`ls /dev/cu.usbmodem*`). Release BOOT. Run the write again.
6. After writing, hold the crown to turn the watch off, then on again, to leave download mode.

## Back to v0, the factory image, or the backup

```sh
$ESPTOOL --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 ~/Documents/web4-program/wearable/firmware-out/v0-160484f2/web4-watch-v0-merged-0x0.bin
$ESPTOOL --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 ~/Documents/web4-program/wearable/firmware-out/v0-160484f2/twatchs3-sx1262-factory-20260919-0x0.bin
# or, exactly as it came:
$ESPTOOL --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 ~/Documents/web4-program/wearable/backup/factory-flash-20261219T042710Z.bin
```

Then power off and on. The maker's web flasher (desktop Chrome or Edge, writes at 0x0) is the other road: https://xinyuan-lilygo.github.io/LilyGoLib/web-flasher/
