#!/usr/bin/env python3
"""Tonight's update server for the Web4 watch: one HTTPS address on the Mac's own network.

    python3 ota_serve.py --image web4-watch-app.bin --seq 2 --version 1.0.0-a-otatest2 --ip 192.168.1.20

Writes manifest.json and a copy of the image into --dir, makes a self-signed certificate for that IP once
(kept in --dir/keys, which is not served; the watch pins the certificate), prints the two serial lines that point the watch here, then serves --dir
over HTTPS until stopped. Later the watch door on bb-api serves the same manifest under the public ISRG roots.
"""
import argparse, base64, hashlib, http.server, json, os, shutil, ssl, subprocess, sys
sys.stdout.reconfigure(line_buffering=True)  # every printed line reaches a log file at once

ap = argparse.ArgumentParser()
ap.add_argument("--image", required=True, help="the app image (web4-watch-*-app.bin), not the merged 0x0 image")
ap.add_argument("--seq", type=int, required=True, help="update number; the watch takes it only if higher than its own")
ap.add_argument("--version", required=True)
ap.add_argument("--ip", required=True, help="this Mac's address on the watch's Wi-Fi (ipconfig getifaddr en0)")
ap.add_argument("--port", type=int, default=8443)
ap.add_argument("--dir", default=os.path.expanduser("~/Documents/web4-program/wearable/ota"))
ap.add_argument("--no-serve", action="store_true", help="write the files and print the lines, then stop")
a = ap.parse_args()

www, keys = os.path.join(a.dir, "www"), os.path.join(a.dir, "keys")  # only www is served: the key must never be
os.makedirs(www, exist_ok=True)
os.makedirs(keys, mode=0o700, exist_ok=True)
img = open(a.image, "rb").read()
assert img[0] == 0xE9, "not an ESP app image (first byte is not 0xE9)"
assert len(img) <= 0x300000, "larger than the watch's 3 MB app slot"
shutil.copyfile(a.image, os.path.join(www, "app.bin"))
base = "https://%s:%d" % (a.ip, a.port)
manifest = {"seq": a.seq, "version": a.version, "size": len(img), "sha256": hashlib.sha256(img).hexdigest(), "url": base + "/app.bin"}
with open(os.path.join(www, "manifest.json"), "w") as f:
    json.dump(manifest, f)

cert, key = os.path.join(keys, "cert-%s.pem" % a.ip), os.path.join(keys, "key-%s.pem" % a.ip)
if not os.path.exists(cert):
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "3650",
                    "-subj", "/CN=%s" % a.ip, "-addext", "subjectAltName=IP:%s" % a.ip, "-keyout", key, "-out", cert],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    os.chmod(key, 0o600)

print("manifest:", json.dumps(manifest))
print("On the watch's serial port, once (the certificate is public; the key never leaves this Mac):")
print("  ota url %s/manifest.json" % base)
print("  ota ca %s" % base64.b64encode(open(cert, "rb").read()).decode())
if a.no_serve:
    sys.exit(0)

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
os.chdir(www)
srv = http.server.ThreadingHTTPServer((a.ip, a.port), http.server.SimpleHTTPRequestHandler)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print("serving", www, "at", base, "(Ctrl-C stops)")
srv.serve_forever()
