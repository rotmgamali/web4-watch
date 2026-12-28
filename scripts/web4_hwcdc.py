"""One change in the pinned framework's USB serial (arduino-esp32 3.3.11, cores/esp32/HWCDC.cpp), made before it is compiled:
    python3 scripts/web4_hwcdc.py <path of HWCDC.cpp>
When nobody on the Mac reads the port, the maker's write() waits 2 s and gives up, but goes on calling the port connected, so
EVERY later write waits 2 s again. Each held step of our loop then printed a stall line that held the next step: 14 steps,
28 s a pass, and one more line reached the 30 s loop watchdog (update 30, fault 1; host/usb_test.cpp shows it). Now the first
write that gives up marks the port not connected, as the maker does for a pulled cable: later writes wait for nothing and
keep the newest 256 bytes, and the first packet a reader takes marks it connected again. While a reader is there nothing changes."""
import sys

OLD = """          if (!isPlugged()) {
            connected = false;
            gave_up_disconnect = true;
          }
"""
NEW = """          connected = false;  // Web4: plugged or not (scripts/web4_hwcdc.py)
          gave_up_disconnect = true;
"""

path = sys.argv[1]
s = open(path).read()
if NEW not in s:  # the build reads this twice
    assert s.count(OLD) == 1, "HWCDC.cpp is not the one this change was written for: " + path
    open(path, "w").write(s.replace(OLD, NEW))
print("HWCDC: a port nobody reads holds one write, not every write")
