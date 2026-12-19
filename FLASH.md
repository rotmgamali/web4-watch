# Flashing the Web4 watch (for the pen, on the Mac)

Files beside this one:

- `web4-watch-v0-merged-0x0.bin`: the Web4 v0 image, merged, written at address 0x0. Its sha256 is in `web4-watch-v0-merged-0x0.bin.sha256`.
- `twatchs3-sx1262-factory-20260919-0x0.bin`: the maker's factory image for this watch, with its sha256 and source URL in `twatchs3-sx1262-factory-20260919-0x0.bin.sha256` and `FACTORY-SOURCE.txt`.

The watch: Micro-USB (a DATA cable, not charge-only), native USB, shows up as `/dev/tty.usbmodem*` with no driver. It has no reset button.

## 0. Tools (once)

```sh
python3 -m venv ~/Documents/web4-program/wearable/esptool-venv
~/Documents/web4-program/wearable/esptool-venv/bin/pip install esptool
alias esptool=~/Documents/web4-program/wearable/esptool-venv/bin/esptool
cd ~/Documents/web4-program/wearable/firmware-out/v0-<sha8>
shasum -a 256 -c web4-watch-v0-merged-0x0.bin.sha256
shasum -a 256 -c twatchs3-sx1262-factory-20260919-0x0.bin.sha256
```

Both checks must say `OK`. (esptool 5 spells the commands `read-flash` / `write-flash`; older esptool 4 spells them `read_flash` / `write_flash`.)

## 1. Find the port

Turn the watch on (press the crown about 2 s; the first time, the battery switch inside must be on). Plug it in.

```sh
ls /dev/tty.usbmodem*
PORT=/dev/tty.usbmodemXXXX
```

## 2. Back up the whole flash first (16 MB)

```sh
esptool --chip esp32s3 --port $PORT --baud 921600 read-flash 0 0x1000000 watch-backup-$(date -u +%Y%m%dT%H%M%SZ).bin
ls -l watch-backup-*.bin    # must be exactly 16777216 bytes
```

Keep this file: it is the watch exactly as it came.

## 3. Write the Web4 image at 0x0

```sh
esptool --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 web4-watch-v0-merged-0x0.bin
```

The address must be 0x0 (not 0x1000). Writing a new image also forgets the saved Wi-Fi network.

## 4. Power off and on

The watch has no reset button: after flashing it stays in download mode until power-cycled. Hold the crown until the screen goes dark (about 6 s), let go, then press it about 2 s to turn it on. The screen should show "Web4".

## 5. Read the self-test (no one needs to look at the watch)

```sh
~/Documents/web4-program/wearable/esptool-venv/bin/python - "$PORT" <<'EOF'
import sys, time, serial
p = serial.Serial(sys.argv[1], 115200, timeout=1)
time.sleep(1); p.reset_input_buffer(); p.write(b"t")
end = time.time() + 8
while time.time() < end:
    line = p.readline().decode(errors="replace").strip()
    if line: print(line)
    if line.startswith("SELFTEST done"): break
EOF
```

(pyserial comes with esptool.) Expect one `SELFTEST <part> <ok|fail|absent> ...` line for pmu, charge_limit, display, touch, haptic, accel, rtc, mic, amp, wifi, psram, flash, then `SELFTEST done fw=0.1.0 build=<sha8>`. `charge_limit` must read `read_ma=125` or less. `wifi absent` is right until a network is saved.

## 6. Wi-Fi, first time

On a phone, join the open network `Web4-Watch-XXXX` shown on the watch's Wi-Fi page. The setup page opens by itself (or go to 192.168.4.1). Pick the network, type the password, Save. For an iPhone Personal Hotspot: turn on Maximize Compatibility, save the hotspot from the page, leave the watch's network, turn the hotspot on; the watch joins within 30 s and shows "Web4 reached".

## Rescue (from the maker's quick start)

If the port keeps connecting and disconnecting, or the upload will not start:

1. Open the back cover and lift the battery out (do not pull its wires).
2. Connect the USB.
3. Press and hold the crown until the serial port disappears.
4. Hold BOOT (under the back cover, near the battery). While holding BOOT, press the crown for one second.
5. The port reappears (`ls /dev/tty.usbmodem*`). Release BOOT. Run the write again.
6. After writing, hold the crown to turn the watch off, then on again, to leave download mode.

## Back to the factory image, or to the backup

```sh
esptool --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 twatchs3-sx1262-factory-20260919-0x0.bin
# or, exactly as it came:
esptool --chip esp32s3 --port $PORT --baud 921600 write-flash 0x0 watch-backup-<stamp>.bin
```

Then power off and on. The maker also says: if flashing succeeds but the watch will not start, flash the factory image to test the hardware. The maker's web flasher (desktop Chrome or Edge, writes at 0x0) is the other road: https://xinyuan-lilygo.github.io/LilyGoLib/web-flasher/
