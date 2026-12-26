#!/usr/bin/env python3
"""Give every tracked file under a directory a modification time derived from its content.

A checkout stamps files with the current time, so a restored `.build` looks out of date and everything recompiles.
With the time taken from the Git blob, an unchanged file keeps the time the cached build recorded, and any change
to its content changes the time. Usage: stable-mtimes.py [directory]   (run inside a fresh checkout)
"""

import os
import subprocess
import sys

EPOCH = 1_000_000_000  # 2001; the added offset stays below 2010, so no file is ever newer than the build.

directory = sys.argv[1] if len(sys.argv) > 1 else "."
listing = subprocess.run(
    ["git", "ls-files", "-s", "-z", "--", directory], check=True, capture_output=True, text=True
).stdout
for entry in filter(None, listing.split("\0")):
    details, path = entry.split("\t", 1)
    stamp = EPOCH + int(details.split()[1][:7], 16)
    os.utime(path, (stamp, stamp), follow_symlinks=False)
