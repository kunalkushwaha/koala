#!/usr/bin/env python3
"""L04B2/L04B3: writes a learned syscall list (one name per line) into the
`static let syscalls: [String] = [ ... ]` literal of a Swift profile file.

  write_syscall_list.py SWIFT_FILE NAMES_FILE
"""
import re
import sys

names = [line.strip() for line in open(sys.argv[2]) if line.strip()]
listing = "[\n" + "".join(f'        "{name}",\n' for name in names) + "    ]"
text = open(sys.argv[1]).read()
new, count = re.subn(r"static let syscalls: \[String\] = \[.*?\n    \]", "static let syscalls: [String] = " + listing,
                     text, count=1, flags=re.S)
if count != 1:
    sys.exit("no `static let syscalls: [String] = [ ... ]` literal found")
open(sys.argv[1], "w").write(new)
print(f"{len(names)} syscalls written to {sys.argv[1]}")
