"""Disposable PTY. Publish consumption independently of echo and screen redraw."""
import os
import signal
import sys
import tty

signal.alarm(60)
mode, path = sys.argv[1:]
tty.setraw(0)
body = b""
attempt = 0
with open(path, "x", buffering=1) as log:
    print("ready", file=log)
    while True:
        byte = os.read(0, 1)
        if not byte:
            break
        if byte != b"\r":
            body += byte
            os.write(1, byte)
            continue
        attempt += 1
        assert body == b"probe42" and attempt <= 2
        state = "accepted"
        if mode == "ignored" or (mode == "missed" and attempt == 1):
            state = "composer"
        if mode == "approval":
            state = "approval"
        print(state, file=log)
        if state != "composer":
            body = b""
