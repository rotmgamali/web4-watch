"""Web4 build step: stamp the git sha into the firmware and write one merged
image (bootloader + partitions + boot_app0 + app) to flash at 0x0."""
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


def merge_bin(source, target, env):
    images = []
    for offset, path in env.get("FLASH_EXTRA_IMAGES", []):
        images += [env.subst(offset), env.subst(path)]
    images += [env.subst("$ESP32_APP_OFFSET"), str(source[0])]
    out = join(env.subst("$BUILD_DIR"), "web4-watch-merged-0x0.bin")
    print("WEB4 merge images: " + " ".join(images))
    cmd = [env.subst("$PYTHONEXE"), "-m", "esptool", "--chip", "esp32s3", "merge-bin",
           "-o", out, "--flash-mode", "keep", "--flash-freq", "keep", "--flash-size", "keep"] + images
    if subprocess.call(cmd) != 0:
        raise SystemExit("WEB4 merge-bin failed")
    print("WEB4 merged image: " + out)


env.AddPostAction("$BUILD_DIR/${PROGNAME}.bin", merge_bin)
