"""One IPv6 download with a small receive window: `serve`, or `fetch SECONDS`.

45 kB/s stays below the free CHR limit of 1 Mbps, but moves more than one receive
window within the second in which RouterOS switches the loop.
"""
import socket
import sys
import threading
import time

HOST, PORT = "2001:db8:ffff::2", 8090
if sys.argv[1] == "serve":
    def send(conn):
        with conn:
            try:
                while True:
                    conn.sendall(b"z" * 4500)
                    time.sleep(0.1)
            except OSError:
                pass
    server = socket.create_server(("::", PORT), family=socket.AF_INET6)
    while True:
        threading.Thread(target=send, args=(server.accept()[0],), daemon=True).start()

stop = time.monotonic() + float(sys.argv[2])
size, pause, last = 0, 0.0, time.monotonic()
with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as client:
    client.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 16384)
    client.connect((HOST, PORT))
    client.settimeout(0.5)
    while time.monotonic() < stop:
        try:
            size += len(client.recv(65536))
        except TimeoutError:
            continue
        now = time.monotonic()
        pause, last = max(pause, now - last), now
idle = time.monotonic() - last
print(f"{'stuck' if idle > 8 else 'alive'}, {size // 1000} kB, longest pause {pause:.1f} s, idle for {idle:.0f} s")
