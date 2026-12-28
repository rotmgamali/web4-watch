"""Web4 build step: stamp the git sha into the firmware.
The merged 0x0 image comes from the platform itself: pioarduino writes
.pio/build/<env>/firmware.factory.bin (bootloader + partitions + boot_app0 + app) on every build."""
Import("env")

import os
import subprocess
import sys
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

# Update 30: no print may hold the loop when nobody reads the USB port (the script says how and why).
subprocess.check_call([sys.executable, join(proj, "scripts", "web4_hwcdc.py"), join(framework_dir, "cores", "esp32", "HWCDC.cpp")])

# LVGL's software renderer (fills, the page art's row copies, glyphs) at -O2, not the platform's -Os: these loops run
# for every pixel of every frame of a page slide. Only src/draw/sw; the rest of the image keeps -Os (smooth slides).
def _lvgl_draw_o2(env, node):
    return env.Object(node, CFLAGS=[f for f in env.get("CFLAGS", []) if f != "-Os"],
                      CCFLAGS=[f for f in env.get("CCFLAGS", []) if f != "-Os"] + ["-O2"])

env.AddBuildMiddleware(_lvgl_draw_o2, "*/lvgl/src/draw/sw/*")
