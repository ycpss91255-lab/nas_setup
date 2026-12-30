import os
import pty
import select
import signal
import sys
import termios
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
    out, pos, sent, deadline = b"", 0, 0, time.monotonic() + 120
    while time.monotonic() < deadline:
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
            prompt, reply = pairs[sent]
            at = out.find(prompt, pos)
            if at >= 0:
                if "密碼".encode() in prompt and termios.tcgetattr(fd)[3] & termios.ECHO:
                    continue
                pos = at + len(prompt)
                os.write(fd, reply)
                sent += 1
    if time.monotonic() >= deadline:
        os.kill(pid, signal.SIGKILL)
        out += b"\n[tty-drive] timeout\n"
    _, st = os.waitpid(pid, 0)
    sys.stdout.write(out.decode(errors="replace"))
    sys.exit(os.waitstatus_to_exitcode(st))


main()
