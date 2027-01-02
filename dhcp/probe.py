import secrets
import signal
import socket
import struct
import sys
import time

ETH_P_IP = 0x0800
COOKIE = b"\x63\x82\x53\x63"


def checksum(header):
    total = sum(word for word, in struct.iter_unpack("!H", header))
    while total >> 16:
        total = (total & 0xffff) + (total >> 16)
    return total ^ 0xffff


def discover(xid, mac):
    ethernet = struct.pack("!6s6sH", b"\xff" * 6, mac, ETH_P_IP)
    bootp = struct.pack("!BBBBIHH16x16s192x", 1, 1, 6, 0, xid, 0, 0x8000, mac)
    payload = (bootp + COOKIE + b"\x35\x01\x01\xff").ljust(300, b"\0")
    udp = struct.pack("!HHHH", 68, 67, 8 + len(payload), 0)
    ip = struct.pack("!BBHHHBBHII", 0x45, 0, 28 + len(payload), 0, 0, 64, 17, 0, 0, 0xffffffff)
    ip = ip[:10] + struct.pack("!H", checksum(ip)) + ip[12:]
    return ethernet + ip + udp + payload


def offer(frame, xid, mac):
    if len(frame) < 34 or frame[12:14] != b"\x08\x00":
        return None
    ip = frame[14:]
    size = (ip[0] & 15) * 4
    length, _, fragment = struct.unpack_from("!HHH", ip, 2)
    if ip[0] >> 4 != 4 or size < 20 or ip[9] != 17 or fragment & 0xbfff:
        return None
    if not size + 8 + 240 <= length <= len(ip) or checksum(ip[:size]):
        return None
    if struct.unpack_from("!HHH", ip, size) != (67, 68, length - size):
        return None
    data = ip[size + 8:length]
    if data[:3] != b"\x02\x01\x06" or struct.unpack_from("!I", data, 4)[0] != xid:
        return None
    if data[28:34] != mac or data[236:240] != COOKIE:
        return None
    pos = 240
    is_offer = False
    server = None
    while pos < len(data):
        code = data[pos]
        pos += 1
        if code == 0:
            continue
        if code == 255:
            if not is_offer:
                return None
            source = socket.inet_ntoa(ip[12:16])
            return source, socket.inet_ntoa(server) if server else source
        if pos == len(data):
            return None
        end = pos + 1 + data[pos]
        if end > len(data):
            return None
        value = data[pos + 1:end]
        if code == 53:
            if is_offer or value != b"\x02":
                return None
            is_offer = True
        elif code == 54:
            if server is not None or len(value) != 4:
                return None
            server = value
        pos = end
    return None


def probe(interface):
    with open(f"/sys/class/net/{interface}/carrier") as carrier:
        if carrier.read().strip() != "1":
            sys.exit(1)
    xid = secrets.randbits(32)
    mac = b"\x02" + secrets.token_bytes(5)
    frame = discover(xid, mac)
    servers = set()
    with socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(ETH_P_IP)) as sock:
        sock.bind((interface, ETH_P_IP))
        start = time.monotonic()
        for seconds in (2, 6):
            sock.settimeout(2)
            sock.send(frame)
            while True:
                remaining = start + seconds - time.monotonic()
                if remaining <= 0:
                    break
                sock.settimeout(remaining)
                try:
                    packet = sock.recv(65535)
                except TimeoutError:
                    break
                server = offer(packet, xid, mac)
                if server:
                    servers.add(server)
    for server in sorted(servers):
        print(*server)
    print("DONE")


if __name__ == "__main__":
    signal.signal(signal.SIGALRM, lambda *_: sys.exit(1))
    signal.alarm(15)
    probe(sys.argv[1])
