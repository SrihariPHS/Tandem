"""Local-only, synthetic screens for the production scrcpy and MiniCast clients."""
import os
import socket
import struct
import time
from pathlib import Path

root = Path(os.environ["TANDEM_FIXTURE"])
frame = (root / "frame").read_bytes()

def listen(port=0):
    server = socket.create_server(("127.0.0.1", port))
    server.settimeout(90)
    return server

phone = listen()
for attempt in range(20):
    commands = listen()
    port = commands.getsockname()[1]
    try:
        video = listen(port + 1)
        break
    except OSError:
        commands.close()
else:
    raise RuntimeError("No adjacent loopback ports")
(root / "phone").write_text(str(phone.getsockname()[1]))
(root / "mac").write_text(str(port))
with phone.accept()[0] as stream:
    stream.sendall(b"\0")
    with phone.accept()[0] as control:
        stream.sendall(b"h264" + struct.pack(">III", 1 << 31, 320, 240))
        control.settimeout(0.04)
        for i in range(200):
            stream.sendall(struct.pack(">QI", (1 << 61) + i * 40000, len(frame)) + frame)
            try:
                event = control.recv(1024)
                if not event:
                    break
                if struct.pack(">BBI", 0, 0, 3) in event:
                    (root / "home").touch()
                    break
            except socket.timeout:
                pass

def packet(kind, data):
    return struct.pack(">BI", kind, len(data)) + data

def accept(server, payload):
    client = server.accept()[0]
    auth = packet(16, b"test-session")
    assert client.recv(len(auth), socket.MSG_WAITALL) == auth
    client.sendall(packet(17, payload))
    return client

with accept(commands, struct.pack(">HHB", 320, 240, 30)) as channel:
    with accept(video, b"") as stream:
        for i in range(60):
            try:
                stream.sendall(packet(1, struct.pack(">Q", i * 40000) + frame))
                time.sleep(0.04)
            except OSError:
                break
