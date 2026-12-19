"""Web4 build step: stamp the git sha into the firmware.
The merged 0x0 image comes from the platform itself: pioarduino writes
.pio/build/<env>/firmware.factory.bin (bootloader + partitions + boot_app0 + app) on every build."""
Import("env")

import os
import subprocess
from os.path import join

proj = env.subst("$PROJECT_DIR")
# WEB4_GIT_SHA is set by scripts/box_build.sh, which builds from a git archive with no .git.
sha = os.environ.get("WEB4_GIT_SHA", "")
if not sha:
    try:
        sha = subprocess.check_output(["git", "-C", proj, "rev-parse", "--short=8", "HEAD"], text=True).strip()
        if subprocess.call(["git", "-C", proj, "diff", "--quiet", "HEAD"]) != 0:
            sha += "-dirty"
    except Exception:
        sha = "unknown"
env.Append(CPPDEFINES=[("WEB4_GIT_SHA", '\\"%s\\"' % sha)])

# The library finder does not hand the core's Network library to WiFi, WebServer and friends
# under chain+; add it everywhere, the way the maker's platformio_build.py adds SPI and Wire.
framework_dir = env.PioPlatform().get_package_dir("framework-arduinoespressif32")
env.Append(CPPPATH=[join(framework_dir, "libraries", "Network", "src")])
