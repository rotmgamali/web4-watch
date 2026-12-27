# Beside the Simulator's tests, on the hosted Mac itself: says when the machine stood still, not only the test program (HandTests.swift, Clocks).
import os, socket, time
from datetime import datetime
door = socket.create_server(("127.0.0.1", 0))
one = socket.create_connection(door.getsockname())
two = door.accept()[0]
said = 0
while True:
    t = time.monotonic()
    time.sleep(0.01)
    slept = time.monotonic()
    one.send(b"1"); two.recv(1); two.send(b"1"); one.recv(1)
    now = time.monotonic()
    if now - t > 0.25 or now - said > 10:
        said = now
        print(f"HOST {datetime.utcnow():%H:%M:%S.%f} a plain wait of 10 ms took {(slept - t) * 1000:.0f} ms, bare sockets {(now - slept) * 1000:.0f} ms, load {os.getloadavg()[0]:.0f} on {os.cpu_count()} cores", flush=True)
