#!/usr/bin/env python3
"""Exercise the real desktop through QEMU PS/2 mouse and keyboard input.

Captures terminal, Files, file preview, About, dragged terminal, and TTY screens.
Pixel assertions check application state; no guest test hooks are required.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib

from smoke import Failure, Guest, Monitor, ROOT, connect


class Mouse:
    def __init__(self, monitor: Monitor):
        self.monitor = monitor
        # Initial position set by the kernel's PS/2 driver.
        self.x, self.y = 800, 640

    def move(self, x: int, y: int) -> None:
        while (self.x, self.y) != (x, y):
            dx = max(-80, min(80, x - self.x))
            dy = max(-80, min(80, y - self.y))
            events = []
            if dx:
                events.append({"type": "rel", "data": {"axis": "x", "value": dx}})
            if dy:
                events.append({"type": "rel", "data": {"axis": "y", "value": dy}})
            self.monitor.execute("input-send-event", {"events": events})
            self.x += dx
            self.y += dy
            # Keep each relative delta inside a PS/2 packet and let the kernel
            # drain its controller while rendering software graphics.
            time.sleep(0.05)

    def button(self, down: bool) -> None:
        self.monitor.execute("input-send-event", {"events": [{"type": "btn", "data": {"button": "left", "down": down}}]})
        time.sleep(0.1)

    def click(self, x: int, y: int) -> None:
        self.move(x, y)
        self.button(True)
        self.button(False)


def save_png(path: Path, width: int, height: int, pixels: bytes) -> None:
    """Save a QEMU RGB framebuffer without an image-library dependency."""
    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    scanlines = b"".join(b"\x00" + pixels[y * width * 3:(y + 1) * width * 3] for y in range(height))
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(scanlines))
        + chunk(b"IEND", b"")
    )


def capture(monitor: Monitor, artifacts: Path, name: str) -> bytes:
    time.sleep(0.2)
    width, height, pixels = monitor.screenshot(artifacts / f"{name}.ppm")
    if (width, height) != (1024, 768):
        raise Failure(f"{name}: expected 1024x768, got {width}x{height}")
    save_png(artifacts / f"{name}.png", width, height, pixels)
    return pixels


def pixel(pixels: bytes, x: int, y: int) -> int:
    offset = (y * 1024 + x) * 3
    return int.from_bytes(pixels[offset:offset + 3], "big")


def expect_color(pixels: bytes, x: int, y: int, color: int, description: str) -> None:
    actual = pixel(pixels, x, y)
    if actual != color:
        raise Failure(f"{description}: pixel ({x},{y}) expected #{color:06x}, got #{actual:06x}")


def exercise(guest: Guest, monitor: Monitor, artifacts: Path) -> None:
    guest.until_prompt("/home/guest")
    # Twelve entries exercise both directory pages through the real filesystem.
    guest.command("touch " + " ".join(f"/tmp/page-{i:02d}.txt" for i in range(12)), "")
    guest.command("clear")
    guest.command("echo Welcome to your ZigguratOS workspace.", "Welcome to your ZigguratOS workspace.")
    guest.command("startx")
    mouse = Mouse(monitor)
    pixels = capture(monitor, artifacts, "desktop")
    expect_color(pixels, 62, 170, 0x101722, "initial terminal")

    mouse.click(471, 724)
    pixels = capture(monitor, artifacts, "files")
    expect_color(pixels, 265, 189, 0x111E2B, "Files launcher opens window")
    mouse.click(502, 274)
    pixels = capture(monitor, artifacts, "file-preview")
    expect_color(pixels, 421, 300, 0x101722, "file click opens preview")
    expect_color(pixels, 429, 270, 0xE3EAF5, "preview renders actual welcome text")
    mouse.click(435, 202)
    pixels = capture(monitor, artifacts, "files-home")
    expect_color(pixels, 421, 300, 0x152331, "preview back button returns to listing")
    print("  PASS Files launcher, file contents, and back navigation", flush=True)

    mouse.click(332, 342)
    pixels = capture(monitor, artifacts, "files-page-1")
    expect_color(pixels, 429, 327, 0x91A7B7, "first page includes third entry")
    mouse.click(919, 603)
    pixels = capture(monitor, artifacts, "files-page-2")
    expect_color(pixels, 429, 265, 0x91A7B7, "next directory page includes eleventh entry")
    expect_color(pixels, 429, 327, 0x152331, "next directory page has only remaining entries")
    mouse.click(854, 603)
    pixels = capture(monitor, artifacts, "files-page-1-restored")
    expect_color(pixels, 429, 327, 0x91A7B7, "previous directory page restores earlier entries")
    print("  PASS Files places navigation and directory pagination", flush=True)

    mouse.click(598, 724)
    pixels = capture(monitor, artifacts, "about")
    expect_color(pixels, 350, 267, 0x65DDC2, "About launcher opens window")
    mouse.click(719, 216)
    pixels = capture(monitor, artifacts, "about-closed")
    if pixel(pixels, 350, 267) == 0x65DDC2:
        raise Failure("About close button left the About window visible")
    mouse.click(927, 158)
    capture(monitor, artifacts, "files-closed")
    mouse.click(709, 132)
    pixels = capture(monitor, artifacts, "terminal-closed")
    expect_color(pixels, 62, 170, 0x0B1420, "terminal close button")
    mouse.click(321, 724)
    pixels = capture(monitor, artifacts, "terminal-restored")
    expect_color(pixels, 62, 170, 0x101722, "Terminal launcher restores closed window")
    print("  PASS About, window close buttons, and terminal restore", flush=True)

    mouse.move(300, 132)
    mouse.button(True)
    mouse.move(430, 174)
    mouse.button(False)
    pixels = capture(monitor, artifacts, "terminal-dragged")
    expect_color(pixels, 62, 170, 0x0B1420, "drag clears terminal's original position")
    expect_color(pixels, 192, 212, 0x101722, "drag moves terminal contents")
    print("  PASS terminal titlebar drag", flush=True)

    mouse.click(720, 724)
    output = guest.until_prompt("/home/guest")
    if "TTY ready" not in output:
        raise Failure(f"TTY dock button did not switch modes: {output!r}")
    pixels = capture(monitor, artifacts, "framebuffer-tty")
    expect_color(pixels, 5, 5, 0x101722, "TTY dock button removes desktop chrome")
    monitor.key("f2")
    guest.until_prompt("/home/guest")
    capture(monitor, artifacts, "desktop-f2")
    monitor.key("f1")
    guest.until_prompt("/home/guest")
    capture(monitor, artifacts, "tty-f1")
    guest.command("echo desktop-input-ok", "desktop-input-ok")
    print("  PASS TTY dock action and F1/F2 mode switches", flush=True)
    guest.send("shutdown")
    guest.wait_for_shutdown()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--qemu", default="qemu-system-x86_64")
    parser.add_argument("--timeout", type=float, default=15)
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".artifacts" / "desktop-test")
    options = parser.parse_args()
    if options.timeout <= 0:
        parser.error("--timeout must be positive")
    if not shutil.which(options.qemu):
        parser.error(f"QEMU executable not found: {options.qemu}")
    if not options.no_build:
        subprocess.run([str(ROOT / "scripts" / "build.sh")], cwd=ROOT, check=True)
    kernel = ROOT / "zig-out" / "bin" / "ziggurat.elf"
    if not kernel.is_file():
        parser.error(f"Kernel not found: {kernel}; run scripts/build.sh first")
    artifacts = options.artifacts.resolve()
    artifacts.mkdir(parents=True, exist_ok=True)
    for extension in ("*.ppm", "*.png"):
        for old_capture in artifacts.glob(extension):
            old_capture.unlink()
    process: subprocess.Popen | None = None
    sockets: list[socket.socket] = []
    try:
        with tempfile.TemporaryDirectory(prefix="ziggurat-desktop-") as temporary, (artifacts / "qemu.log").open("wb") as qemu_log, (artifacts / "serial.log").open("wb") as serial_log:
            temp = Path(temporary)
            serial_path, qmp_path = temp / "serial.sock", temp / "qmp.sock"
            command = [options.qemu, "-machine", "pc,accel=tcg", "-cpu", "qemu64", "-m", "128M", "-vga", "std",
                       "-kernel", str(kernel), "-display", "none", "-serial", f"unix:{serial_path},server=on,wait=off",
                       "-qmp", f"unix:{qmp_path},server=on,wait=off", "-no-reboot", "-S",
                       "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04"]
            process = subprocess.Popen(command, cwd=ROOT, stdout=qemu_log, stderr=subprocess.STDOUT)
            serial_sock = connect(serial_path, process, options.timeout)
            sockets.append(serial_sock)
            qmp_sock = connect(qmp_path, process, options.timeout)
            sockets.append(qmp_sock)
            monitor = Monitor(qmp_sock, options.timeout)
            guest = Guest(serial_sock, process, serial_log, options.timeout)
            monitor.execute("cont")
            print("Running QEMU desktop interaction tests...", flush=True)
            exercise(guest, monitor, artifacts)
        print(f"PASS: desktop interaction tests; artifacts: {artifacts}", flush=True)
        return 0
    except (Failure, OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"FAIL: {exc}\nLogs and screenshots: {artifacts}", file=sys.stderr, flush=True)
        return 1
    except KeyboardInterrupt:
        print("Interrupted; stopping this test's QEMU process.", file=sys.stderr)
        return 130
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


if __name__ == "__main__":
    raise SystemExit(main())
