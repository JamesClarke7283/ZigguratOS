#!/usr/bin/env python3
"""Boot the real x86_64 kernel in QEMU and exercise its shell and desktop.

Only Python's standard library is required. All QEMU processes and sockets belong
to this invocation. Serial output and framebuffer captures survive test failures.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from typing import BinaryIO


ROOT = Path(__file__).resolve().parents[1]
PROMPT = re.compile(rb"guest@ziggurat:([^\r\n]*)\$ ")
ANSI = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
PANIC = re.compile(r"\b(?:KERNEL PANIC|panic:|triple fault|KERNEL EXCEPTION|EXCEPTION:)", re.I)


class Failure(RuntimeError):
    pass


def connect(path: Path, process: subprocess.Popen, timeout: float) -> socket.socket:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise Failure(f"QEMU exited before opening {path.name}: {process.returncode}")
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.connect(str(path))
            sock.settimeout(0.1)
            return sock
        except (FileNotFoundError, ConnectionRefusedError):
            sock.close()
            time.sleep(0.05)
    raise Failure(f"QEMU did not open {path.name} within {timeout:g}s")


class Monitor:
    def __init__(self, sock: socket.socket, timeout: float):
        self.sock = sock
        self.timeout = timeout
        self.pending = b""
        self.sequence = 0
        greeting = self.receive(time.monotonic() + timeout)
        if "QMP" not in greeting:
            raise Failure(f"Unexpected QMP greeting: {greeting!r}")
        self.execute("qmp_capabilities")

    def receive(self, deadline: float) -> dict:
        while time.monotonic() < deadline:
            if b"\n" in self.pending:
                line, self.pending = self.pending.split(b"\n", 1)
                if line.strip():
                    return json.loads(line)
                continue
            try:
                data = self.sock.recv(65536)
            except socket.timeout:
                continue
            if not data:
                raise Failure("QMP disconnected")
            self.pending += data
        raise Failure("Timed out waiting for QMP")

    def execute(self, command: str, arguments: dict | None = None) -> object:
        self.sequence += 1
        request: dict = {"execute": command, "id": self.sequence}
        if arguments is not None:
            request["arguments"] = arguments
        self.sock.sendall(json.dumps(request).encode() + b"\n")
        deadline = time.monotonic() + self.timeout
        while True:
            response = self.receive(deadline)
            if response.get("id") != self.sequence:
                continue  # Asynchronous QMP events are not command replies.
            if "error" in response:
                raise Failure(f"QMP {command}: {response['error']}")
            return response.get("return")

    def type_text(self, text: str) -> None:
        qcodes = {" ": "spc", "-": "minus", "\n": "ret", "/": "slash"}
        for character in text:
            key = qcodes.get(character, character)
            if not (character.isascii() and (character.islower() or character.isdigit())) and character not in qcodes:
                raise Failure(f"Unsupported test keyboard character: {character!r}")
            self.key(key)

    def key(self, *keys: str) -> None:
        self.execute("send-key", {"keys": [{"type": "qcode", "data": key} for key in keys], "hold-time": 25})
        # send-key returns before key-up; preserve separate PS/2 presses.
        time.sleep(0.05)

    def screenshot(self, path: Path) -> tuple[int, int, bytes]:
        self.execute("screendump", {"filename": str(path)})
        with path.open("rb") as capture:
            if capture.readline().strip() != b"P6":
                raise Failure(f"Unexpected screenshot format in {path}")
            line = capture.readline()
            while line.startswith(b"#"):
                line = capture.readline()
            width, height = map(int, line.split())
            if capture.readline().strip() != b"255":
                raise Failure(f"Unexpected screenshot color depth in {path}")
            pixels = capture.read()
        if len(pixels) != width * height * 3:
            raise Failure(f"Incomplete QEMU screenshot: {path}")
        return width, height, pixels


class Guest:
    def __init__(self, sock: socket.socket, process: subprocess.Popen, log: BinaryIO, timeout: float):
        self.sock = sock
        self.process = process
        self.log = log
        self.timeout = timeout
        self.pending = b""

    def until_prompt(self, expected_cwd: str | None = None) -> str:
        deadline = time.monotonic() + self.timeout
        while time.monotonic() < deadline:
            decoded = ANSI.sub("", self.pending.decode("utf-8", "replace"))
            if PANIC.search(decoded):
                raise Failure(f"Kernel panic or exception:\n{decoded[-2000:]}")
            match = PROMPT.search(self.pending)
            if match:
                before = self.pending[:match.start()]
                cwd = match.group(1).decode("utf-8", "replace")
                self.pending = self.pending[match.end():]
                if expected_cwd is not None and cwd != expected_cwd:
                    raise Failure(f"Expected cwd {expected_cwd!r}, got {cwd!r}")
                return ANSI.sub("", before.decode("utf-8", "replace")).replace("\r", "")
            if self.process.poll() is not None:
                raise Failure(f"QEMU exited unexpectedly ({self.process.returncode}):\n{decoded[-2000:]}")
            try:
                data = self.sock.recv(65536)
            except socket.timeout:
                continue
            if not data:
                raise Failure(f"Serial disconnected:\n{decoded[-2000:]}")
            self.log.write(data)
            self.log.flush()
            self.pending += data
        raise Failure(f"Timed out waiting for the shell prompt:\n{self.pending.decode('utf-8', 'replace')[-2000:]}")

    def send(self, command: str) -> None:
        self.sock.sendall(command.encode("utf-8") + b"\n")

    def wait_for_shutdown(self) -> str:
        deadline = time.monotonic() + self.timeout
        output = b""
        while time.monotonic() < deadline:
            try:
                data = self.sock.recv(65536)
            except socket.timeout:
                if self.process.poll() is not None:
                    break
                continue
            if not data:
                break
            self.log.write(data)
            self.log.flush()
            output += data
        if PANIC.search(output.decode("utf-8", "replace")):
            raise Failure(f"Kernel panicked during shutdown: {output!r}")
        try:
            code = self.process.wait(timeout=max(0.1, deadline - time.monotonic()))
        except subprocess.TimeoutExpired as exc:
            raise Failure("shutdown did not stop QEMU") from exc
        # isa-debug-exit writes 0 or 0x10 become host status 1 or 33.
        if code not in (0, 1, 33):
            raise Failure(f"shutdown ended QEMU with unexpected status {code}")
        return ANSI.sub("", output.decode("utf-8", "replace")).replace("\r", "")

    def command(self, command: str, expected: str | None = None, cwd: str | None = None) -> str:
        self.send(command)
        output = self.until_prompt(cwd)
        # Remove the terminal's echoed input so tests require actual command
        # output: `echo alpha` alone must not satisfy an expectation of alpha.
        lines = output.splitlines()
        if lines and lines[0] == command:
            lines.pop(0)
        result = "\n".join(lines).strip("\n")
        if expected is not None and result != expected:
            raise Failure(f"Command {command!r}: expected {expected!r}, got {result!r}")
        print(f"  PASS {command}", flush=True)
        return result


def require_error(output: str, command: str) -> None:
    if not output.strip():
        raise Failure(f"{command!r} silently accepted an invalid operation")
    if not re.search(r"error|not\s*found|no\s*such|cannot|can't|missing|invalid|exist|directory|unknown|denied", output, re.I):
        raise Failure(f"{command!r} did not report a recognizable diagnostic: {output!r}")


def exercise(guest: Guest, monitor: Monitor, artifacts: Path) -> None:
    banner = guest.until_prompt("/home/guest")
    if not banner.strip():
        raise Failure("Boot reached a prompt without identifying the kernel")
    print("  PASS x86_64 boot and serial TTY", flush=True)

    guest.command("pwd", "/home/guest")
    guest.command("echo terminal-ready", "terminal-ready")
    guest.command("mkdir smoke")
    guest.command("cd smoke", "", "/home/guest/smoke")
    guest.command("pwd", "/home/guest/smoke")
    guest.command('echo "alpha beta" > "quoted name.txt"', "")
    guest.command('cat "quoted name.txt"', "alpha beta")
    guest.command('echo gamma >> "quoted name.txt"', "")
    guest.command('cat "quoted name.txt"', "alpha beta\ngamma")
    guest.command("echo alpha | grep alpha", "alpha")
    guest.command("echo alpha | grep absent", "")
    guest.command('cp "quoted name.txt" copied.txt', "")
    guest.command("cat copied.txt", "alpha beta\ngamma")
    guest.command("mv copied.txt moved.txt", "")
    guest.command("cat moved.txt", "alpha beta\ngamma")
    require_error(guest.command("cat copied.txt"), "cat copied.txt")
    guest.command("rm moved.txt", "")
    require_error(guest.command("cat moved.txt"), "cat moved.txt")
    require_error(guest.command("cd /does-not-exist", cwd="/home/guest/smoke"), "cd /does-not-exist")
    guest.command("pwd", "/home/guest/smoke")
    guest.command("cd ..", "", "/home/guest")

    monitor.type_text("echo keyboard-ok\n")
    output = guest.until_prompt("/home/guest")
    if "keyboard-ok" not in output.replace("echo keyboard-ok", ""):
        raise Failure(f"PS/2 keyboard did not execute the shell command: {output!r}")
    print("  PASS PS/2 keyboard input", flush=True)

    monitor.key("up")
    monitor.key("ret")
    output = guest.until_prompt("/home/guest")
    if "keyboard-ok" not in output.replace("echo keyboard-ok", ""):
        raise Failure(f"Up-arrow did not recall the previous command: {output!r}")
    monitor.type_text("echo ac")
    monitor.key("left")
    monitor.type_text("b\n")
    output = guest.until_prompt("/home/guest")
    if not re.search(r"(?:^|\n)abc\n", output):
        raise Failure(f"Left-arrow insertion did not edit the command: {output!r}")
    monitor.type_text("echo interrupted")
    monitor.key("ctrl", "c")
    guest.until_prompt("/home/guest")
    guest.command("echo after-interrupt", "after-interrupt")
    print("  PASS command history, cursor editing, and Ctrl+C", flush=True)
    monitor.screenshot(artifacts / "tty.ppm")

    guest.command("startx")
    # The prompt is emitted after a command, but a framebuffer refresh may be
    # performed on the next kernel event loop iteration.
    time.sleep(0.2)
    width, height, pixels = monitor.screenshot(artifacts / "desktop.ppm")
    if (width, height) != (1024, 768):
        raise Failure(f"Expected a 1024x768 graphical desktop, got {width}x{height}")
    colors = {pixels[offset:offset + 3] for offset in range(0, len(pixels), 3 * 17)}
    if len(colors) < 4:
        raise Failure(f"Graphical framebuffer has only {len(colors)} sampled colors")
    print("  PASS graphical desktop framebuffer", flush=True)
    guest.command("echo gui-terminal-ok", "gui-terminal-ok")
    monitor.type_text("echo gui-keyboard-ok\n")
    output = guest.until_prompt("/home/guest")
    if "gui-keyboard-ok" not in output.replace("echo gui-keyboard-ok", ""):
        raise Failure(f"GUI terminal did not accept PS/2 input: {output!r}")
    monitor.screenshot(artifacts / "desktop.ppm")
    guest.command("tty")
    guest.command("echo back-to-tty", "back-to-tty")
    print("  PASS desktop terminal and return to TTY", flush=True)

    guest.send("shutdown")
    guest.wait_for_shutdown()
    print("  PASS guest shutdown", flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--no-build", action="store_true", help="test the existing kernel ELF")
    parser.add_argument("--qemu", default="qemu-system-x86_64", help="QEMU executable")
    parser.add_argument("--timeout", type=float, default=15, help="timeout for each guest/QMP operation in seconds")
    parser.add_argument("--artifacts", type=Path, default=ROOT / ".artifacts", help="directory for serial log and PPM screenshots")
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
    # Avoid mistaking a previous run's screenshots for this run's result.
    for name in ("tty.ppm", "desktop.ppm"):
        (artifacts / name).unlink(missing_ok=True)

    process: subprocess.Popen | None = None
    sockets: list[socket.socket] = []
    try:
        with tempfile.TemporaryDirectory(prefix="ziggurat-smoke-") as temporary, (artifacts / "qemu.log").open("wb") as qemu_log, (artifacts / "serial.log").open("wb") as serial_log:
            temp = Path(temporary)
            serial_path, monitor_path = temp / "serial.sock", temp / "qmp.sock"
            command = [options.qemu, "-machine", "pc,accel=tcg", "-cpu", "qemu64", "-m", "128M", "-vga", "std",
                       "-kernel", str(kernel), "-display", "none", "-serial", f"unix:{serial_path},server=on,wait=off",
                       "-qmp", f"unix:{monitor_path},server=on,wait=off", "-no-reboot", "-S",
                       "-device", "isa-debug-exit,iobase=0xf4,iosize=0x04"]
            # Pause at reset until serial is connected; no boot output is lost.
            process = subprocess.Popen(command, cwd=ROOT, stdout=qemu_log, stderr=subprocess.STDOUT)
            serial_sock = connect(serial_path, process, options.timeout)
            sockets.append(serial_sock)
            qmp_sock = connect(monitor_path, process, options.timeout)
            sockets.append(qmp_sock)
            monitor = Monitor(qmp_sock, options.timeout)
            guest = Guest(serial_sock, process, serial_log, options.timeout)
            monitor.execute("cont")
            print("Running QEMU x86_64 smoke tests...", flush=True)
            exercise(guest, monitor, artifacts)
        print(f"PASS: all kernel smoke tests; artifacts: {artifacts}", flush=True)
        return 0
    except (Failure, OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"FAIL: {exc}", file=sys.stderr, flush=True)
        qemu_log_path = artifacts / "qemu.log"
        if qemu_log_path.exists():
            tail = qemu_log_path.read_text(errors="replace")[-2000:].strip()
            if tail:
                print(f"QEMU log:\n{tail}", file=sys.stderr)
        print(f"Logs and available screenshots: {artifacts}", file=sys.stderr)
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
