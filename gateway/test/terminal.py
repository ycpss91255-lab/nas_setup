import os
import pty
import signal
import sys

pid, fd = pty.fork()
if not pid:
    os.execv(sys.argv[1], [sys.argv[1], "prepare", "--config", "conf"])
signal.alarm(15)
for prompt, value in [("帳號", "owner"), ("密碼", "pw+xyz"), ("驗證碼", "123456")]:
    data = b""
    while prompt.encode() not in data:
        data += os.read(fd, 1024)
    os.write(fd, value.encode() + b"\n")
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]))
