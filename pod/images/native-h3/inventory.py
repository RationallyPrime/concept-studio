"""Inspect a compressed OCI tar layer without extracting or importing its contents."""

import csv
import gzip
import hashlib
import sys
import tarfile
from collections import Counter
from pathlib import Path


def package(path):
    for prefix in (
        "usr/local/lib/python3.12/dist-packages/",
        "opt/render-venv/lib/python3.12/site-packages/",
        "opt/native/deps/",
    ):
        if path.startswith(prefix):
            parts = path[len(prefix) :].split("/")
            return "/".join(parts[:2]) if parts[0] == "nvidia" else parts[0]
    return "/".join(path.split("/")[:3])


def inventory(path):
    payload = Counter()
    compressed = Counter()
    with path.open("rb") as raw, gzip.GzipFile(fileobj=raw) as stream:
        print(path, hashlib.file_digest(raw, "sha256").hexdigest(), file=sys.stderr)
        raw.seek(0)
        # Charge progress through the gzip stream to the previous member.
        # Read-ahead and shared compression make package estimates approximate.
        previous, offset = "(headers)", 0
        with tarfile.open(fileobj=stream, mode="r:") as archive:
            for member in archive:
                if not member.isfile():
                    continue
                compressed[previous] += raw.tell() - offset
                offset = raw.tell()
                previous = package(member.name)
                payload[previous] += member.size
        while stream.read(1024 * 1024):
            pass
        compressed[previous] += raw.tell() - offset
    assert sum(compressed.values()) == path.stat().st_size
    print(
        "file bytes", sum(payload.values()), "gzip bytes", sum(compressed.values()), file=sys.stderr
    )
    writer = csv.writer(sys.stdout)
    writer.writerow(["package", "file_bytes", "approx_gzip_bytes"])
    for name, size in compressed.most_common():
        writer.writerow([name, payload[name], size])


if __name__ == "__main__":
    inventory(Path(sys.argv[1]))
