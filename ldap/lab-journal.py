#!/usr/bin/python3 -I
import collections
import json
import os
import re
import socket
import struct
import subprocess
import sys
import threading
import time

UID_MIN = int(os.environ.get("LAB_JOURNAL_UID_MIN") or 1000000)
UID_END = 2000000000
DEFAULT_SOCKET = "/run/lab-journal.sock"
MAX_PER_UID = 4
MAX_TOTAL = 32
JOURNAL_TIMEOUT = 60
MAX_REQUEST = 4096
MAX_LINES = 10000
UNIT_SUFFIXES = (".service", ".timer", ".socket", ".scope", ".slice", ".target", ".path", ".mount")
UNIT_RE = re.compile(r"[A-Za-z0-9:_.@\\][A-Za-z0-9:_.@\\-]{0,200}")
SINCE_RE = re.compile(r"[A-Za-z0-9 :+.-]{1,64}")

TEXT = {
    "usage": (
        "Usage: lab-journal [-u SERVICE] [-n LINES] [--since TIME] [--lang en|zh]\n"
        "Shows the system log entries of your own processes on this host.",
        "用法:lab-journal [-u 服務名稱] [-n 行數] [--since 時間] [--lang en|zh]\n"
        "顯示你自己在這台的程式寫進系統的紀錄。",
    ),
    "option": ("Error: bad option or value. See lab-journal --help", "錯誤:不認得的選項或值，看 lab-journal --help"),
    "closed": (
        "Error: no answer. Viewing logs is not enabled on this host, or you are running too many at once",
        "錯誤:沒有回應。這台沒有開放用這個指令看紀錄，或你同時執行太多次",
    ),
    "uid": (
        "Error: this command is for LDAP accounts. Use journalctl --user instead",
        "錯誤:這個指令只給 LDAP 帳號用，其他帳號用 journalctl --user",
    ),
    "request": ("Error: the request was refused", "錯誤:要求被拒絕"),
}


def text(key, lang):
    return TEXT[key][1 if lang == "zh" else 0]


def system_lang():
    lang = os.environ.get("LC_ALL") or os.environ.get("LC_MESSAGES") or os.environ.get("LANG") or ""
    if lang.split(".")[0] not in ("", "C", "POSIX"):
        lang = (os.environ.get("LANGUAGE") or "").split(":")[0] or lang
    return "zh" if lang.lower().startswith("zh") else "en"


def parse_request(raw):
    req = json.loads(raw)
    if not isinstance(req, dict) or set(req) - {"lines", "since", "unit"}:
        raise ValueError
    lines = req.get("lines", 200)
    if type(lines) is not int or not 1 <= lines <= MAX_LINES:
        raise ValueError
    since = req.get("since")
    if since is not None and not (isinstance(since, str) and SINCE_RE.fullmatch(since)):
        raise ValueError
    unit = req.get("unit")
    if unit is not None:
        if not (isinstance(unit, str) and UNIT_RE.fullmatch(unit)):
            raise ValueError
        if not unit.endswith(UNIT_SUFFIXES):
            unit += ".service"
    return lines, since, unit


def journal_argv(uid, lines, since, unit):
    argv = ["/usr/bin/journalctl", "--no-pager", "-q", "-n", str(lines)]
    if since is not None:
        argv.append("--since=" + since)
    own = "_UID=%d" % uid
    if unit is None:
        return argv + [own]
    return argv + [own, "_SYSTEMD_USER_UNIT=" + unit, "+", own, "USER_UNIT=" + unit]


def read_request(conn):
    deadline = time.monotonic() + 10
    data = b""
    while b"\n" not in data:
        conn.settimeout(max(deadline - time.monotonic(), 0.01))
        chunk = conn.recv(MAX_REQUEST)
        data += chunk
        if not chunk or len(data) > MAX_REQUEST:
            raise ValueError
    return data.split(b"\n", 1)[0].decode()


def peer_uid(conn):
    size = struct.calcsize("iII")
    return struct.unpack("iII", conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, size))[1]


def answer(conn, uid):
    try:
        raw = read_request(conn)
        conn.settimeout(None)
        try:
            request = parse_request(raw)
        except (ValueError, RecursionError):
            conn.sendall(b"err request\n")
            return
        conn.sendall(b"ok\n")
        subprocess.run(
            journal_argv(uid, *request),
            stdin=subprocess.DEVNULL,
            stdout=conn.fileno(),
            stderr=conn.fileno(),
            timeout=JOURNAL_TIMEOUT,
        )
    except (OSError, ValueError, subprocess.TimeoutExpired):
        pass


def serve():
    if UID_MIN <= os.getuid() < UID_END:
        print("lab-journal: refusing to serve with the uid of an account", file=sys.stderr)
        return 1
    listener = socket.socket(fileno=os.dup(0))
    lock = threading.Lock()
    active = collections.Counter()

    def work(conn, uid):
        try:
            with conn:
                answer(conn, uid)
        finally:
            with lock:
                active[uid] -= 1
                if not active[uid]:
                    del active[uid]

    while True:
        conn, _ = listener.accept()
        uid = peer_uid(conn)
        if not UID_MIN <= uid < UID_END:
            with conn:
                try:
                    conn.setblocking(False)
                    conn.send(b"err uid\n")
                    conn.recv(MAX_REQUEST)
                except OSError:
                    pass
            continue
        with lock:
            full = active[uid] >= MAX_PER_UID or sum(active.values()) >= MAX_TOTAL
            if not full:
                active[uid] += 1
        if full:
            conn.close()
            continue
        threading.Thread(target=work, args=(conn, uid), daemon=True).start()


def parse_args(args):
    request, lang = {}, system_lang()
    names = {"-u": "unit", "--unit": "unit", "-n": "lines", "--lines": "lines", "--since": "since", "--lang": "lang"}
    it = iter(args)
    for arg in it:
        if arg in ("-h", "--help"):
            return None, lang
        name, value = names.get(arg), next(it, None)
        if name is None or value is None:
            raise ValueError
        if name == "lang":
            if value not in ("en", "zh"):
                raise ValueError
            lang = value
        else:
            request[name] = int(value) if name == "lines" else value
    parse_request(json.dumps(request))
    return request, lang


def query(args):
    try:
        request, lang = parse_args(args)
    except ValueError:
        print(text("option", system_lang()), file=sys.stderr)
        return 2
    if request is None:
        print(text("usage", lang))
        return 0
    conn = socket.socket(socket.AF_UNIX)
    try:
        conn.connect(os.environ.get("LAB_JOURNAL_SOCKET") or DEFAULT_SOCKET)
        try:
            conn.sendall(json.dumps(request).encode() + b"\n")
        except BrokenPipeError:
            pass
        reply = conn.makefile("rb")
        status = reply.readline().decode().split()
    except OSError:
        status = []
    if status != ["ok"]:
        known = len(status) == 2 and status[0] == "err" and status[1] in ("uid", "request")
        print(text(status[1] if known else "closed", lang), file=sys.stderr)
        return 2 if known else 1
    try:
        while chunk := reply.read1(65536):
            sys.stdout.buffer.write(chunk)
        sys.stdout.flush()
    except BrokenPipeError:
        os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
    except ConnectionResetError:
        print(text("closed", lang), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(serve() if sys.argv[1:] == ["serve"] else query(sys.argv[1:]))
