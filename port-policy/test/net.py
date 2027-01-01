import socket, struct, sys, threading

def sock(host, kind):
    s = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, kind)
    s.settimeout(1)
    return s

def serve(spec):
    proto, port = spec.split(":")
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("::", int(port)))
    if proto == "tcp":
        s.listen(20)
    print("ready", flush=True)
    while True:
        if proto == "udp":
            d, a = s.recvfrom(100)
            s.sendto(d, a)
        else:
            c, _ = s.accept()
            threading.Thread(target=hold, args=(c,), daemon=True).start()

def hold(c):
    while True:
        d = c.recv(100)
        if not d:
            return
        c.sendall(d)

def probe(proto, host, port, sport=0):
    s = sock(host, socket.SOCK_STREAM if proto == "tcp" else socket.SOCK_DGRAM)
    if sport:
        s.bind(("", sport))
    try:
        s.connect((host, port))
        s.send(b"x")
        return "open" if s.recv(9) else "closed"
    except ConnectionRefusedError:
        return "refused"
    except socket.timeout:
        return "timeout"

if sys.argv[1] == "serve":
    for a in sys.argv[2:]:
        threading.Thread(target=serve, args=(a,)).start()
elif sys.argv[1] == "probe":
    print(probe(sys.argv[2], sys.argv[3], int(sys.argv[4]), int(sys.argv[5]) if len(sys.argv) > 5 else 0))
elif sys.argv[1] == "multicast":
    s = sock("0", socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(sys.argv[2]))
    s.sendto(b"x", ("239.255.0.1", int(sys.argv[3])))
elif sys.argv[1] == "listen-multicast":
    s = sock("0", socket.SOCK_DGRAM)
    s.bind(("", int(sys.argv[3])))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("239.255.0.1") + socket.inet_aton(sys.argv[2]))
    print("ready", flush=True)
    s.settimeout(3)
    try:
        s.recv(9)
        print("got")
    except socket.timeout:
        print("none")
elif sys.argv[1] == "keep":
    s = sock(sys.argv[2], socket.SOCK_STREAM)
    s.connect((sys.argv[2], int(sys.argv[3])))
    print("ready", flush=True)
    sys.stdin.readline()
    s.sendall(b"y")
    print("alive" if s.recv(9) else "dead")
elif sys.argv[1] == "recv":
    port = int(sys.argv[3])
    if sys.argv[2] == "udp":
        s = sock("::", socket.SOCK_DGRAM)
        s.bind(("::", port))
    else:
        s = socket.socket(socket.AF_INET, socket.SOCK_RAW, int(sys.argv[2]))
    s.settimeout(3)
    print("ready", flush=True)
    try:
        while True:
            d = s.recv(99)
            if sys.argv[2] == "udp" or struct.unpack("!H", d[22:24])[0] == port:
                break
        print("got")
    except socket.timeout:
        print("none")
elif sys.argv[1] == "send":
    host, port = sys.argv[3], int(sys.argv[4])
    if sys.argv[2] == "udp":
        sock(host, socket.SOCK_DGRAM).sendto(b"x", (host, port))
    else:
        socket.socket(socket.AF_INET, socket.SOCK_RAW, int(sys.argv[2])).sendto(struct.pack("!HHHH", 40000, port, 8, 0), (host, 0))
elif sys.argv[1] == "discover":
    s = sock("0", socket.SOCK_DGRAM)
    s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(sys.argv[2]))
    s.sendto(b"x", ("239.255.0.1", int(sys.argv[3])))
    try:
        s.recv(9)
        print("found")
    except socket.timeout:
        print("none")
elif sys.argv[1] == "device":
    s = sock("0", socket.SOCK_DGRAM)
    s.settimeout(None)
    s.bind(("", int(sys.argv[3])))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton("239.255.0.1") + socket.inet_aton(sys.argv[2]))
    print("ready", flush=True)
    while True:
        d, a = s.recvfrom(9)
        s.sendto(d, a)
