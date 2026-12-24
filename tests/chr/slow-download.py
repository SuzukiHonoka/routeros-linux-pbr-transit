"""A paced 45 s download: `serve`, or `fetch` three per address family and report each."""
import socket
import sys
import threading
import time

PORT, CHUNK, COUNT = 8082, b"d" * 500, 450
if sys.argv[1] == "serve":
    def send(conn):
        with conn:
            for _ in range(COUNT):
                conn.sendall(CHUNK)
                time.sleep(0.1)
    server = socket.create_server(("::", PORT), family=socket.AF_INET6, dualstack_ipv6=True)
    while True:
        threading.Thread(target=send, args=(server.accept()[0],), daemon=True).start()


def fetch(host):
    size, gap, last = 0, 0.0, time.monotonic()
    result = "cut short"
    try:
        with socket.create_connection((host, PORT), 5) as conn:
            conn.settimeout(30)
            while data := conn.recv(9999):
                size += len(data)
                now = time.monotonic()
                gap, last = max(gap, now - last), now
        if size == len(CHUNK) * COUNT:
            result = "complete"
    except OSError as error:
        result = str(error)
    print(f"{host}: {result}, {size} bytes, longest pause {gap:.1f} s", flush=True)


threads = [threading.Thread(target=fetch, args=(host,)) for host in ("198.51.100.2", "2001:db8:ffff::2") * 3]
for thread in threads:
    thread.start()
for thread in threads:
    thread.join()
