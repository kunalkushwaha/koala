#!/usr/bin/env python3
"""S02A1: fuzz koala-transfer's `receive` mode (C) under ASan and UBSan.

  fuzz_c_transfer.py --out DIR [--inputs N] [--seconds S] [--seed X]
  fuzz_c_transfer.py --out DIR --replay FILE

Each input is a stream of frames on the helper's stdin, run in its own process
and scratch directory. A signal, a sanitizer report, a timeout, or any file
outside the destination and state directories is a finding; the input is kept
in DIR/findings. Not coverage-guided (S02A's toolchain decision).
"""
import argparse
import hashlib
import json
import os
import random
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "Experiments/F08/Guest/koala-transfer.c"
CORPUS = ROOT / "fuzz/corpus/c-transfer-receive"
CODEC_SEEDS = ROOT / "fuzz/corpus/transfer-agent-codec"
SANITIZER_EXIT = 99  # both sanitizers; the report text says which one fired
TOKENS = [b"\x00", b"\xff", b"/", b"../", b"\x00\x00\x00\x00", b"\xff\xff\xff\xff",
          b"\x00\x01\x11\x70", b"\x00\x01\x11\x71", b"\x10\x00", b"\xff\xff", b"\x01\x02"]


def frame(body):
    return struct.pack(">I", len(body)) + body


def seeds():
    bodies = [p.read_bytes() for p in sorted(CODEC_SEEDS.iterdir())] if CODEC_SEEDS.exists() else []
    host = [b for b in bodies if b and b[0] in (1, 2, 3, 4, 5)]
    found = [p.read_bytes() for p in sorted(CORPUS.iterdir())] if CORPUS.exists() else []
    return found + [b"".join(frame(b) for b in host)] + [frame(b) for b in host] + [frame(b"\x04")]


def mutate(rng, data, other):
    data = bytearray(data)
    for _ in range(rng.randint(1, 4)):
        choice = rng.randrange(8)
        at = rng.randrange(len(data) + 1)
        if choice == 0 and data:
            data[rng.randrange(len(data))] ^= 1 << rng.randrange(8)
        elif choice == 1 and data:
            data[rng.randrange(len(data))] = rng.randrange(256)
        elif choice == 2:
            data[at:at] = rng.choice(TOKENS)
        elif choice == 3 and data:
            del data[at:at + rng.randint(1, 16)]
        elif choice == 4 and data:
            data[at:at] = data[at:at + rng.randint(1, 8)] * rng.choice([2, 16, 256])
        elif choice == 5 and other:
            start = rng.randrange(len(other))
            data[at:at] = other[start:start + rng.randint(1, 64)]
        elif choice == 6 and len(data) >= 4:
            at = rng.randrange(len(data) - 3)
            data[at:at + 4] = struct.pack(">I", rng.choice([0, 1, 70000, 70001, 0xFFFFFFFF, len(data)]))
        elif data:
            del data[rng.randrange(len(data)):]
    return bytes(data[:1 << 20])


def build(out, source=SOURCE, name="koala-transfer-asan"):
    binary = out / name
    subprocess.run(["clang", "-std=c11", "-g", "-O1", "-fno-omit-frame-pointer",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=undefined",
                    str(source), "-o", str(binary)], check=True)
    return binary


def selftest(out, deadline):
    """Each oracle class must be reported for the deliberately broken helper."""
    binary = build(out, ROOT / "fuzz/c/selftest.c", "selftest-asan")
    expected = {b"!overflow": "address sanitizer", b"?overflow": "undefined behaviour",
                b"~hang": "hang", b"^escape": "wrote outside", b"plain": None}
    results = {}
    for data, want in expected.items():
        finding = run(binary, data, min(deadline, 3))
        results[data.decode()] = finding[:80] if finding else None
        if (want is None) != (finding is None) or (want and want not in finding):
            sys.exit(f"C oracle self-test failed for {data!r}: expected {want}, got {finding}")
    print(json.dumps({"cOracleSelfTest": results}))


def run(binary, data, deadline):
    """Returns None, or a finding description."""
    scratch = Path(tempfile.mkdtemp(prefix="kt-", dir="/tmp"))
    try:
        (scratch / "parent").mkdir()
        (scratch / "state").mkdir()
        env = dict(os.environ, ASAN_OPTIONS=f"exitcode={SANITIZER_EXIT}:detect_leaks=0:abort_on_error=0",
                   UBSAN_OPTIONS=f"halt_on_error=1:exitcode={SANITIZER_EXIT}:print_stacktrace=1")
        try:
            result = subprocess.run([str(binary), "receive", str(scratch / "parent/out"), "fail-if-exists",
                                     "t1", "16", "1048576", "65536", str(scratch / "state")],
                                    input=data, capture_output=True, timeout=deadline, env=env)
        except subprocess.TimeoutExpired:
            return "hang: passed the deadline"
        if result.returncode < 0:
            return f"signal {-result.returncode}: {result.stderr[-400:].decode(errors='replace')}"
        report = result.stderr.decode(errors="replace")
        if "ERROR: AddressSanitizer" in report:
            return "address sanitizer: " + report[report.index("ERROR: AddressSanitizer"):][:1200]
        if "runtime error:" in report or "UndefinedBehaviorSanitizer" in report:
            start = report.find("runtime error:")
            return "undefined behaviour: " + report[max(start, 0):][:1200]
        if result.returncode == SANITIZER_EXIT:
            return f"sanitizer exit without a report: {report[-400:]}"
        outside = [str(p.relative_to(scratch)) for p in scratch.rglob("*")
                   if p.parts[len(scratch.parts)] not in ("parent", "state")]
        if outside:
            return f"wrote outside the destination: {outside[:5]}"
        return None
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--inputs", type=int, default=500)
    parser.add_argument("--seconds", type=float, default=0)
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--deadline", type=float, default=10)
    parser.add_argument("--replay", type=Path)
    parser.add_argument("--write-seeds", action="store_true", help="store the generated seeds in fuzz/corpus")
    parser.add_argument("--selftest", action="store_true", help="check every oracle against fuzz/c/selftest.c")
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.write_seeds:
        CORPUS.mkdir(parents=True, exist_ok=True)
        for data in seeds():
            (CORPUS / hashlib.sha256(data).hexdigest()).write_bytes(data)
        return
    if args.selftest:
        return selftest(args.out, args.deadline)
    binary = build(args.out)
    if args.replay:
        finding = run(binary, args.replay.read_bytes(), args.deadline)
        print(f"FUZZ-REPLAY c-transfer-receive: {finding or 'no finding'}")
        sys.exit(1 if finding else 0)
    rng = random.Random(args.seed)
    pool = seeds()
    for data in pool:  # every seed must be clean before mutation starts
        if (finding := run(binary, data, args.deadline)):
            sys.exit(f"FUZZ-FINDING c-transfer-receive seed {hashlib.sha256(data).hexdigest()}: {finding}")
    started, inputs, findings = time.monotonic(), 0, []
    while inputs < args.inputs or time.monotonic() - started < args.seconds:
        data = mutate(rng, rng.choice(pool), rng.choice(pool))
        inputs += 1
        if (finding := run(binary, data, args.deadline)):
            digest = hashlib.sha256(data).hexdigest()
            (args.out / "findings").mkdir(exist_ok=True)
            (args.out / "findings" / digest).write_bytes(data)
            findings.append({"input": digest, "finding": finding[:2000]})
            if len(findings) >= 5:
                break
    summary = {"target": "c-transfer-receive", "seed": args.seed, "inputs": inputs,
               "seconds": time.monotonic() - started, "sanitizers": ["address", "undefined"],
               "coverageGuided": False, "findings": findings}
    (args.out / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True))
    print(json.dumps({k: summary[k] for k in ("inputs", "seconds")} | {"findings": len(findings)}))
    sys.exit(1 if findings else 0)


if __name__ == "__main__":
    main()
