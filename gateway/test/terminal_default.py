import os
import pty
import signal
import sys

pid, fd = pty.fork()
if not pid:
    os.execv(sys.argv[1], [sys.argv[1], "prepare", "--config", "conf"])
signal.alarm(15)
seen = b""
for prompt, value in [("NAS 帳號 [owner]".encode(), ""), ("密碼".encode(), "pw+xyz"), ("驗證碼".encode(), "123456")]:
    while prompt not in seen:
        seen += os.read(fd, 1024)
    os.write(fd, value.encode() + b"\n")
try:
    while True:
        chunk = os.read(fd, 1024)
        if not chunk:
            break
        seen += chunk
except OSError:
    pass
code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
if b"pw+xyz" in seen or b"123456" not in seen:
    sys.exit(9)
sys.exit(code)
