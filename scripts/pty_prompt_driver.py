#!/usr/bin/env python3
"""Drives a command that prompts on its controlling terminal (W09A3).

Usage: pty_prompt_driver.py RESULT_JSON INPUT_FILE PROMPT_TEXT -- ARGV...

Runs ARGV on a fresh pseudo-terminal. Once PROMPT_TEXT appears it records
the child's argv and environment (`ps`), types INPUT_FILE's bytes followed
by a newline, and collects everything shown on the terminal until the
child exits. The result holds the terminal output, the exit status and the
ps captures; the typed bytes themselves are never written to it.
"""
import json
import os
import pty
import select
import subprocess
import sys
import time


def main():
    result_path, input_path, prompt = sys.argv[1:4]
    argv = sys.argv[sys.argv.index("--") + 1:]
    secret = open(input_path, "rb").read()
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(argv[0], argv)
    shown, typed, captures = b"", False, {}
    deadline = time.time() + 60
    status = None
    while time.time() < deadline:
        ready, _, _ = select.select([fd], [], [], 0.1)
        if ready:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                chunk = b""
            if not chunk:
                break
            shown += chunk
        if not typed and prompt.encode() in shown:
            # The environment: BSD ps's -E; procps spells it "e" (-E is refused).
            env_flag = "e -o args= -ww" if sys.platform.startswith("linux") else "-E -o args= -ww"
            for key, flag in (("args", "-o args= -ww"), ("env", env_flag)):
                captures[key] = subprocess.run(["/bin/ps", *flag.split(), "-p", str(pid)],
                                               capture_output=True, text=True).stdout
            os.write(fd, secret + b"\n")
            typed = True
        done, code = os.waitpid(pid, os.WNOHANG)
        if done:
            status = code
            try:
                while True:
                    ready, _, _ = select.select([fd], [], [], 0.2)
                    if not ready:
                        break
                    chunk = os.read(fd, 4096)
                    if not chunk:
                        break
                    shown += chunk
            except OSError:
                pass
            break
    if status is None:
        os.kill(pid, 9)
        _, status = os.waitpid(pid, 0)
    json.dump({"typed": typed, "exit": os.waitstatus_to_exitcode(status),
               "terminal": shown.decode(errors="replace"), "ps": captures},
              open(result_path, "w"), indent=2)


if __name__ == "__main__":
    main()
