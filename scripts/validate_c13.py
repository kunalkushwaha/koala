#!/usr/bin/env python3
"""Independent checks over scripts/test-c13.sh evidence (C13)."""
import sys
from pathlib import Path


def main():
    cases = Path(sys.argv[1]) / "cases"; count = 0
    runs = {}
    for cmd in sorted(cases.glob("*.cmd")):
        base = cmd.with_suffix("")
        runs[cmd.read_text().strip()] = (int(base.with_suffix(".exit").read_text()),
                                         base.with_suffix(".out").read_text(), base.with_suffix(".err").read_text())

    def require(value, message):
        nonlocal count
        count += 1
        if not value:
            raise SystemExit(f"C13 validation failed: {message}")

    def page(args, first, *contains):
        status, out, err = runs[args]
        require(status == 0 and err == "", f"'koala {args}': exit {status}, stderr {err!r}")
        require(out.startswith(first), f"'koala {args}' starts with {first!r}: {out[:120]!r}")
        for text in contains:
            require(text in out, f"'koala {args}' shows {text!r}")

    def error(args, *lines, starts=None):
        status, out, err = runs[args]
        require(status == 2 and out == "", f"'koala {args}': exit {status} (want 2), stdout {out[:80]!r}")
        if starts:
            require(err.startswith(starts), f"'koala {args}' stderr starts with {starts!r}: {err[:120]!r}")
        else:
            require(err.rstrip("\n").split("\n") == list(lines), f"'koala {args}' stderr: {err!r}")

    require(len(runs) == 23, f"23 cases ran: {len(runs)}")
    overview = ("Usage:  koala [OPTIONS] COMMAND", "Common commands:", "Management commands:", "Global options:",
                "Run 'koala COMMAND --help'")
    for args in ("--help", "-h", "help"):
        page(args, *overview)
    require(runs["--help"][1] == runs["-h"][1] == runs["help"][1], "the three overview forms agree")
    page("help volume create", "Usage:  koala volume create NAME --size SIZE", "Options:", "--size SIZE",
         "Examples:")
    page("volume --help", "Usage:  koala volume COMMAND", "Commands:", "create", "list", "rm")
    for name in ("create", "run", "exec", "cp", "system install"):
        page(f"{name} --help", f"Usage:  koala {name} ", "Options:", "Examples:")
    # C13A: the aliases show their command's page.
    page("ps --help", "Usage:  koala list ", "Aliases:\n  koala ls, koala ps")
    page("images --help", "Usage:  koala image list", "koala image ls, koala images")
    page("volume ls --help", "Usage:  koala volume list", "koala volume ls")
    error("", starts=overview[0])
    error("volume", starts="Usage:  koala volume COMMAND")
    error("foo", "koala: 'foo' is not a koala command.", "Run 'koala --help' for a list of commands.")
    error("volume nope", "koala: 'volume nope' is not a koala command.", "Run 'koala volume --help' for its commands.")
    error("help nope", "koala: no help for 'nope'.", "Run 'koala --help' for a list of commands.")
    error("volume create data", "koala volume create: missing or unexpected arguments.",
          "Usage:  koala volume create NAME --size SIZE", "Run 'koala volume create --help' for more information.")
    error("list extra", "koala: list takes no argument", "Run 'koala list --help' for more information.")
    error("start", "koala start: missing or unexpected arguments.", "Usage:  koala start VM [--wait]",
          "Run 'koala start --help' for more information.")
    error("run --image x", "koala run: missing or unexpected arguments.",
          "Usage:  koala run [OPTIONS] --image REF -- COMMAND [ARG...]", "Run 'koala run --help' for more information.")
    error("--bogus", "koala: unknown option --bogus", "Run 'koala --help' for more information.")
    # C13B: redirected output has no mascot (every case above); a terminal does.
    mascot = "    ,-\"\"-.           ,-\"\"-."
    for name in ("tty-help", "tty-bare"):
        out = (Path(sys.argv[1]) / f"{name}.out").read_text()
        require(out.startswith(mascot) and "\n\nUsage:  koala [OPTIONS] COMMAND" in out,
                f"{name} starts with the mascot, then the overview: {out[:160]!r}")
    require(not any(mascot in out + err for _, out, err in runs.values()), "redirected output has no mascot")
    widest = max(len(line) for _, out, err in runs.values() for line in (out + err).split("\n"))
    require(widest <= 80, f"every line fits 80 columns: {widest}")
    print(f"C13 validation passed: {count} checks ({len(runs)} cases, widest line {widest})")


if __name__ == "__main__":
    main()
