import errno
import os
import pty
import select
import signal
import sys
import termios
from pathlib import Path

answers = iter(sys.stdin.read().splitlines())
pid, fd = pty.fork()
if not pid:
    os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
    os.execvp(sys.argv[1], sys.argv[1:])

log = Path(os.environ["T"]) / "log"
runtime = Path(os.environ["XDG_RUNTIME_DIR"])
reply = next(answers, None)
pending = b""
signal.alarm(10)
while True:
    if select.select([fd], [], [], 0.05)[0]:
        try:
            data = os.read(fd, 4096)
        except OSError as error:
            if error.errno != errno.EIO:
                raise
            break
        if not data:
            break
        os.write(1, data)
        pending += data
        continue
    if reply is None or not pending:
        continue
    prompt, answer = reply.split("=", 1)
    if prompt == "密碼":
        if termios.tcgetattr(fd)[3] & termios.ECHO:
            continue
    elif prompt.encode() not in pending:
        continue
    assert not (log / "steps").exists()
    if prompt == "開始嗎":
        files = [p for p in runtime.rglob("*") if p.is_file()]
        with (log / "files").open("w") as record:
            for path in files:
                assert path.parent != runtime
                assert path.parent.stat().st_mode & 0o777 == 0o700
                assert path.stat().st_mode & 0o777 == 0o600
                print(path, file=record)
                for name in ("login", "admin", "bind", "nas"):
                    if path.read_text().rstrip("\n") == name + "-s3cret":
                        (log / name).with_suffix(".path").write_text(str(path))
    if answer == "中斷":
        os.kill(pid, signal.SIGINT)
    else:
        os.write(fd, (answer + "\n").encode())
    pending = b""
    reply = next(answers, None)

code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
if reply is not None:
    sys.exit(125)
sys.exit(code if code >= 0 else 128 - code)
