import os
import signal
import socket
import struct
import time
from pathlib import Path
from unittest.mock import MagicMock

root = Path(os.environ["T"])
source = (root / "probe.py").read_text().replace("/sys/class/net/", f"{root}/nas/sys/class/net/")
sock = MagicMock()
socket.socket = MagicMock(return_value=sock)
sock.__enter__.return_value = sock
now = 0
time.monotonic = lambda: now
packets = []
alarm = signal.alarm


def arm(seconds):
    if seconds:
        (root / "alarm").write_text(str(seconds))
    return alarm(seconds)


def send(frame):
    if (root / "expire").exists():
        if signal.getitimer(signal.ITIMER_REAL)[0] > 0:
            (root / "armed").touch()
            signal.raise_signal(signal.SIGALRM)
    if (root / "trace").exists():
        print("send", f"{now:g}", sock.settimeout.called and sock.settimeout.call_args.args[0] > 0)
        reply = bytearray(frame)
        reply[26:30] = socket.inet_aton("192.0.2.9")
        reply[24:26] = b"\0\0"
        total = sum(struct.unpack("!10H", reply[14:34]))
        struct.pack_into("!H", reply, 24, 65535 - total % 65535)
        struct.pack_into("!HH", reply, 34, 67, 68)
        reply[42] = reply[284] = 2
        packets.append(bytes(reply))
        reply[285:292] = bytes.fromhex("3604c0000202ff")
        packets.append(bytes(reply))
        reply[70] ^= 1
        reply[290] = 8
        packets.append(bytes(reply))
    return len(frame)


def receive(size):
    global now
    if packets:
        return packets.pop(0)
    now += sock.settimeout.call_args.args[0]
    if (root / "trace").exists():
        print("wait", f"{now:g}")
    raise TimeoutError


signal.alarm = arm
sock.send.side_effect = send
sock.recv.side_effect = receive
exec(compile(source, "probe.py", "exec"), {"__name__": "__main__"})
