"""Run with py -3 lan_peer.py on the Windows SMB host, Ctrl+C to stop."""
import os
import socket
import struct


def receive(peer, count):
    chunks = bytearray()
    while len(chunks) < count:
        chunk = peer.recv(count - len(chunks))
        if not chunk:
            raise EOFError("Client disconnected")
        chunks.extend(chunk)
    return chunks


def benchmark(peer, payload):
    if receive(peer, 4) != b"NXL1":
        return
    size = struct.unpack("!I", receive(peer, 4))[0]
    if size not in [n << 20 for n in (16, 32, 64, 128)]:
        return
    peer.sendall(b"R")
    remaining = size
    while remaining:
        chunk = peer.recv(min(remaining, len(payload)))
        if not chunk:
            raise EOFError("Upload interrupted")
        remaining -= len(chunk)
    peer.sendall(b"A")
    if receive(peer, 1) != b"D":
        return
    for _ in range(size // len(payload)):
        peer.sendall(payload)


if __name__ == "__main__":
    payload = os.urandom(256 << 10)
    with socket.create_server(("0.0.0.0", 49729)) as server:
        print("Ready for NewExplorer LAN tests on TCP 49729. Ctrl+C stops the peer.", flush=True)
        while True:
            peer, addr = server.accept()
            with peer:
                peer.settimeout(30)
                try:
                    benchmark(peer, payload)
                except (OSError, EOFError) as error:
                    print(addr[0], error, flush=True)
