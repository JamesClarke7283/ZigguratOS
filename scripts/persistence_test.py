#!/usr/bin/env python3
"""Verify disk snapshots across real boots and recover from a corrupted slot."""

from __future__ import annotations

import argparse
import binascii
from contextlib import contextmanager
import json
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import uuid

from smoke import Failure, Guest, Monitor, ROOT, connect, require_error


SECTOR_SIZE = 512
SLOTS = (16, 2064)
BOOT_LABELS = ("01-first-save", "02-restore-and-update", "03-latest-generation", "04-header-recovery", "05-payload-recovery")


@contextmanager
def boot(disk: Path, artifacts: Path, label: str, qemu: str, timeout: float):
    artifacts.mkdir(parents=True, exist_ok=True)
    process = None
    sockets: list[socket.socket] = []
    with tempfile.TemporaryDirectory(prefix="ziggurat-persist-boot-") as temporary, (artifacts / f"{label}-serial.log").open("wb") as serial_log, (artifacts / f"{label}-qemu.log").open("wb") as qemu_log:
        try:
            temp = Path(temporary)
            serial_path, qmp_path = temp / "serial.sock", temp / "qmp.sock"
            command = [qemu, "-machine", "pc,accel=tcg", "-cpu", "qemu64", "-m", "128M", "-vga", "std",
                       "-kernel", str(ROOT / "zig-out" / "bin" / "ziggurat.elf"), "-display", "none",
                       "-serial", f"unix:{serial_path},server=on,wait=off", "-qmp", f"unix:{qmp_path},server=on,wait=off",
                       "-drive", f"file={disk},format=raw,if=ide,index=0", "-no-reboot", "-S",
                       "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04"]
            process = subprocess.Popen(command, cwd=ROOT, stdout=qemu_log, stderr=subprocess.STDOUT)
            serial = connect(serial_path, process, timeout)
            sockets.append(serial)
            qmp = connect(qmp_path, process, timeout)
            sockets.append(qmp)
            monitor = Monitor(qmp, timeout)
            guest = Guest(serial, process, serial_log, timeout)
            monitor.execute("cont")
            banner = guest.until_prompt("/home/guest")
            yield guest, banner
            if process.poll() is None:
                guest.send("shutdown")
                guest.wait_for_shutdown()
        finally:
            for sock in sockets:
                sock.close()
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=3)


def snapshots(path: Path) -> list[dict]:
    records = []
    with path.open("rb") as disk:
        for slot, lba in enumerate(SLOTS):
            disk.seek(lba * SECTOR_SIZE)
            header = disk.read(SECTOR_SIZE)
            if header[:8] != b"ZIGSNAP1":
                continue
            generation, length, data_crc, header_crc = struct.unpack_from("<IIII", header, 8)
            if binascii.crc32(header[:20]) != header_crc:
                raise Failure(f"Saved slot {slot} has an invalid header checksum")
            if not 0 < length <= (SLOTS[1] - SLOTS[0] - 1) * SECTOR_SIZE:
                raise Failure(f"Saved slot {slot} has an invalid payload length: {length}")
            data = disk.read(length)
            if len(data) != length or binascii.crc32(data) != data_crc:
                raise Failure(f"Saved slot {slot} has an invalid data checksum")
            records.append({"slot": slot, "lba": lba, "generation": generation, "length": length,
                            "data_crc32": data_crc, "header_crc32": header_crc})
    return records


def corrupt_byte(path: Path, offset: int) -> None:
    with path.open("r+b") as disk:
        disk.seek(offset)
        original = disk.read(1)
        if len(original) != 1:
            raise Failure(f"Corruption offset {offset} lies outside the temporary disk")
        disk.seek(offset)
        disk.write(bytes([original[0] ^ 0x80]))


def require_restored(banner: str) -> None:
    if "Filesystem restored from data disk" not in banner:
        raise Failure(f"Boot did not report restoring its filesystem: {banner!r}")


def exercise(options: argparse.Namespace, artifacts: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="ziggurat-persistence-") as temporary:
        temp = Path(temporary)
        disk = temp / "test-disk.raw"
        subprocess.run([sys.executable, str(ROOT / "scripts" / "mkdisk.py"), str(disk)], check=True, cwd=ROOT)
        name = f"persist-{uuid.uuid4().hex[:12]}.txt"
        with boot(disk, artifacts, "01-first-save", options.qemu, options.timeout) as (guest, _):
            require_error(guest.command(f"cat {name}"), f"cat {name}")
            guest.send(f"echo snapshot-one > {name}; sync; shutdown")
            output = guest.wait_for_shutdown()
            if "Filesystem synced to disk." not in output:
                raise Failure(f"A semicolon command list did not sync before shutdown: {output!r}")
        first = snapshots(disk)
        if len(first) != 1 or first[0]["generation"] != 1:
            raise Failure(f"First sync did not create exactly one generation-1 snapshot: {first!r}")
        print("  PASS write; sync; shutdown executes in order and commits a valid snapshot", flush=True)

        with boot(disk, artifacts, "02-restore-and-update", options.qemu, options.timeout) as (guest, banner):
            require_restored(banner)
            guest.command(f"cat {name}", "snapshot-one")
            guest.command(f"echo snapshot-two > {name}", "")
            guest.command("sync", "Filesystem synced to disk.")
        records = snapshots(disk)
        if len(records) != 2 or sorted(record["generation"] for record in records) != [1, 2]:
            raise Failure(f"Second sync did not preserve generation 1 while committing generation 2: {records!r}")
        newest = max(records, key=lambda record: record["generation"])
        (artifacts / "snapshots.json").write_text(json.dumps({"test_file": name, "slots": records}, indent=2) + "\n")
        print("  PASS files survive a fresh QEMU boot and sync alternates slots", flush=True)

        with boot(disk, artifacts, "03-latest-generation", options.qemu, options.timeout) as (guest, banner):
            require_restored(banner)
            guest.command(f"cat {name}", "snapshot-two")
        print("  PASS normal restore selects the newest valid snapshot", flush=True)

        corrupt_header = temp / "bad-header.raw"
        shutil.copyfile(disk, corrupt_header)
        corrupt_byte(corrupt_header, newest["lba"] * SECTOR_SIZE + 20)
        with boot(corrupt_header, artifacts, "04-header-recovery", options.qemu, options.timeout) as (guest, banner):
            require_restored(banner)
            guest.command(f"cat {name}", "snapshot-one")
        print("  PASS a corrupt latest header falls back to the earlier snapshot", flush=True)

        corrupt_data = temp / "bad-data.raw"
        shutil.copyfile(disk, corrupt_data)
        corrupt_byte(corrupt_data, (newest["lba"] + 1) * SECTOR_SIZE + newest["length"] // 2)
        with boot(corrupt_data, artifacts, "05-payload-recovery", options.qemu, options.timeout) as (guest, banner):
            require_restored(banner)
            guest.command(f"cat {name}", "snapshot-one")
        print("  PASS a corrupt latest payload falls back to the earlier snapshot", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-build", action="store_true", help="test the existing kernel ELF")
    parser.add_argument("--qemu", default="qemu-system-x86_64", help="QEMU executable")
    parser.add_argument("--timeout", type=float, default=15, help="guest/QMP operation timeout in seconds")
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".artifacts" / "persistence", help="directory for boot logs and slot metadata")
    options = parser.parse_args()
    if options.timeout <= 0:
        parser.error("--timeout must be positive")
    if not shutil.which(options.qemu):
        parser.error(f"QEMU executable not found: {options.qemu}")
    artifacts = options.artifacts.resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    try:
        if not options.no_build:
            subprocess.run([str(ROOT / "scripts" / "build.sh")], cwd=ROOT, check=True)
        if not (ROOT / "zig-out" / "bin" / "ziggurat.elf").is_file():
            raise Failure("Kernel not found; run scripts/build.sh first")
        (artifacts / "snapshots.json").unlink(missing_ok=True)
        for label in BOOT_LABELS:
            for stream in ("serial", "qemu"):
                (artifacts / f"{label}-{stream}.log").unlink(missing_ok=True)
        print("Running QEMU disk persistence and corruption recovery tests...", flush=True)
        exercise(options, artifacts)
        print(f"PASS: all persistence tests; artifacts: {artifacts}", flush=True)
        return 0
    except (Failure, OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"FAIL: {exc}\nBoot logs and slot metadata: {artifacts}", file=sys.stderr, flush=True)
        return 1
    except KeyboardInterrupt:
        print("Interrupted; stopping this test's QEMU process.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
