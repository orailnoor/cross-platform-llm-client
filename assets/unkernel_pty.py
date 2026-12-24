#!/usr/bin/env python3
"""PTY bridge for the unkernel CLI.

stdin/stdout are length-prefixed frames, not a terminal. The command after
`--` runs on a new PTY, so Node sees a TTY (raw mode, SIGWINCH).

Frame: uint8 type, uint32be length, payload.
  1 data (both ways) — raw terminal bytes
  2 resize (host → guest) — uint16be cols, uint16be rows
  3 exit (guest → host) — ascii exit code
"""

import fcntl
import os
import pty
import select
import signal
import struct
import sys
import termios

TYPE_DATA = 1
TYPE_RESIZE = 2
TYPE_EXIT = 3
MAX_FRAME = 8 * 1024 * 1024

child = 0


def write_frame(kind: int, payload: bytes) -> None:
    sys.stdout.buffer.write(bytes([kind]) + len(payload).to_bytes(4, "big") + payload)
    sys.stdout.buffer.flush()


def read_exact(n: int):
    buf = bytearray()
    while len(buf) < n:
        chunk = sys.stdin.buffer.read(n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return bytes(buf)


def stop_child(sig: int) -> None:
    if child <= 0:
        return
    try:
        os.killpg(child, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        try:
            os.kill(child, sig)
        except ProcessLookupError:
            pass


def host_input(fd: int) -> None:
    try:
        while True:
            header = read_exact(5)
            if header is None:
                stop_child(signal.SIGHUP)
                return
            kind = header[0]
            length = int.from_bytes(header[1:5], "big")
            if length > MAX_FRAME:
                stop_child(signal.SIGTERM)
                return
            payload = read_exact(length) if length else b""
            if payload is None:
                stop_child(signal.SIGHUP)
                return
            if kind == TYPE_DATA and payload:
                os.write(fd, payload)
            elif kind == TYPE_RESIZE and len(payload) == 4:
                cols, rows = struct.unpack("!HH", payload)
                if cols < 1 or rows < 1:
                    continue
                packed = struct.pack("HHHH", rows, cols, 0, 0)
                fcntl.ioctl(fd, termios.TIOCSWINSZ, packed)
                try:
                    os.killpg(child, signal.SIGWINCH)
                except ProcessLookupError:
                    pass
    except OSError:
        stop_child(signal.SIGHUP)


def main() -> None:
    global child
    if "--" not in sys.argv:
        sys.stderr.write("usage: unkernel_pty.py -- command [args...]\n")
        sys.exit(2)
    cmd = sys.argv[sys.argv.index("--") + 1 :]
    if not cmd:
        sys.stderr.write("unkernel_pty.py: missing command\n")
        sys.exit(2)

    pid, fd = pty.fork()
    if pid == 0:
        try:
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
            os.execvp(cmd[0], cmd)
        except OSError as err:
            try:
                os.write(2, f"exec failed: {err}\n".encode())
            except OSError:
                pass
            os._exit(127)

    child = pid

    def on_term(signum, _frame):
        stop_child(signal.SIGTERM)
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, signal.SIG_IGN)

    import threading

    threading.Thread(target=host_input, args=(fd,), daemon=True).start()

    try:
        while True:
            try:
                ready, _, _ = select.select([fd], [], [], None)
            except InterruptedError:
                continue
            if fd not in ready:
                continue
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            write_frame(TYPE_DATA, data)
    finally:
        try:
            _, status = os.waitpid(pid, 0)
        except ChildProcessError:
            status = 0
        code = os.waitstatus_to_exitcode(status)
        try:
            write_frame(TYPE_EXIT, str(code).encode())
        except BrokenPipeError:
            pass


if __name__ == "__main__":
    main()
