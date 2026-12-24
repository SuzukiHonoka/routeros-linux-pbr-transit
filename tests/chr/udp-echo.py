"""UDP echo server and probe for the CHR lab: `serve`, or `probe` -> "5 5" (IPv4 IPv6 replies)."""
import socket
import sys

PORT = 9999
if sys.argv[1] == "serve":
    server = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    server.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    server.bind(("::", PORT))
    while True:
        data, peer = server.recvfrom(99)
        server.sendto(data, peer)

replies = []
for family, host in ((socket.AF_INET, "198.51.100.2"), (socket.AF_INET6, "2001:db8:ffff::2")):
    received = 0
    for _ in range(5):
        with socket.socket(family, socket.SOCK_DGRAM) as client:
            client.settimeout(0.5)
            client.sendto(b"x", (host, PORT))
            try:
                client.recv(9)
                received += 1
            except OSError:
                pass
    replies.append(str(received))
print(" ".join(replies))
