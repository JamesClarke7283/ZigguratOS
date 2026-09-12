#!/usr/bin/env python3
"""Create a dedicated 16 MiB ZigguratOS disk; never overwrite an existing file."""
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
if not path.exists():
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("xb") as disk:
        disk.write(b"ZIGGURAT-DISK-v1\0")
        disk.truncate(16 * 1024 * 1024)
    print(f"Created {path}")
