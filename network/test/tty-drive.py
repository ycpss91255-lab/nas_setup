import os
import pty
import select
import signal
import sys
import time


def main():
    pairs, i = [], 1
    while sys.argv[i] != "--":
        pairs.append((sys.argv[i].encode(), sys.argv[i + 1].encode().decode("unicode_escape").encode()))
        i += 2
    cmd = sys.argv[i + 1:]
    pid, fd = pty.fork()
    if pid == 0:
        os.execvp(cmd[0], cmd)
    out, pos, sent, deadline = b"", 0, 0, time.time() + 20
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
        if sent < len(pairs):
            at = out.find(pairs[sent][0], pos)
            if at >= 0:
                pos = at + len(pairs[sent][0])
                time.sleep(0.1)
                os.write(fd, pairs[sent][1])
                sent += 1
    if time.time() >= deadline:
        os.kill(pid, signal.SIGKILL)
        out += b"\n[tty-drive] timeout\n"
    _, st = os.waitpid(pid, 0)
    sys.stdout.write(out.decode(errors="replace"))
    sys.exit(os.waitstatus_to_exitcode(st))


main()
