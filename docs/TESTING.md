# Testing ZigguratOS

The integration suite boots the x86_64 kernel in a fresh QEMU virtual machine,
drives its real serial shell, injects PS/2 keyboard events, and captures the VGA
framebuffer through QMP. It requires Python 3.10 or later and
`qemu-system-x86_64`. No Python packages are required.

From the repository root:

```sh
make test                       # Unit tests and all QEMU suites
python3 scripts/smoke.py
```

This first runs `scripts/build.sh`. To test an existing
`zig-out/bin/ziggurat.elf`:

```sh
python3 scripts/smoke.py --no-build
```

The checks cover:

- Kernel boot, serial TTY prompt, and current working directory.
- Shell output, directories, relative navigation, quoted filenames, redirection,
  append, pipelines, `grep`, and file copying, moving, and removal.
- Diagnostics for missing files and failed directory changes.
- Real PS/2 keyboard input through QEMU, in addition to serial input; command
  history, cursor editing, and Ctrl+C cancellation.
- `startx`, a populated 1024×768 framebuffer, graphical terminal commands and
  keyboard input, and
  `tty` to return to the text console.
- Guest-initiated shutdown.

Each command must produce its expected output; echoed input does not count as a
successful command. Missing prompts, observed kernel panic/exception messages,
unexpected QEMU exits, and failed assertions fail the suite. Each guest or QMP
operation has a 15-second timeout; a slower machine can use `--timeout 30`.

Artifacts are written to `.artifacts/` even when a test fails:

| File | Contents |
| --- | --- |
| `serial.log` | Raw kernel serial output during the shell and graphics tests |
| `qemu.log` | QEMU diagnostics |
| `tty.ppm` | Text console framebuffer after shell and keyboard tests |
| `desktop.ppm` | Graphical desktop framebuffer after `startx` |

Screenshots appear only after the relevant checkpoint is reached. PPM is QEMU's
native lossless screenshot format and can be opened with common image viewers.
Use `--artifacts /some/path` to keep independent runs separately.

The harness uses temporary Unix sockets and starts QEMU paused until serial is
connected, so initial kernel output cannot race the test. It always cleans up
its own QEMU process and temporary sockets, including after failures or Ctrl-C.
It does not require a display server or hardware virtualization: QEMU uses TCG.

This is an integration suite for the implemented kernel features, not a claim
of POSIX conformance, hardware portability, or process isolation. A screenshot's
dimensions and colors establish that a graphical
framebuffer was produced; visual design should also be inspected by opening the
capture or the interactive QEMU window.

## Disk persistence and recovery

```sh
python3 scripts/persistence_test.py
# Or, after building:
python3 scripts/persistence_test.py --no-build
```

This suite creates a temporary dedicated 16 MiB IDE disk using `scripts/mkdisk.py`
and boots five fresh QEMU processes. Its first boot writes a uniquely named file
and runs `sync; shutdown` in the same semicolon command list, verifying that saving
happens before poweroff and that the file survives a fresh boot. A second write and sync must
commit a newer snapshot while preserving the previous slot. The suite validates
the saved header and payload checksums directly, then verifies that another boot
restores the newer file contents.

Two copies of the temporary disk test recovery independently: one has a corrupted
latest header checksum, and the other has a corrupted byte in the latest payload.
Both must restore the previous valid snapshot and its original file contents.
The original disk is never modified by those corruption tests. All test disks
and QEMU processes are removed when the suite ends; no user's data disk is used.

Logs for all five boots and `snapshots.json` with the committed slot metadata are
saved to `.artifacts/persistence/`. The same `--timeout`, `--qemu`, and `--artifacts`
options as the smoke suite are supported. These tests verify alternating snapshot
recovery for the simulated corruption cases; they do not emulate every possible
hardware failure or establish general filesystem crash consistency.

## Desktop interaction

```sh
python3 scripts/desktop_test.py --no-build
```

This suite injects real relative PS/2 mouse events through QMP to open Files,
preview `welcome.txt`, navigate folders and paginated listings, open and close
About, close and restore Terminal, and drag its title bar. It checks rendered
pixel states at each step and captures PNG/PPM screenshots. The TTY dock button
and F1/F2 mode switches are also exercised. Artifacts go in
`.artifacts/desktop-test/`.

The parser and filesystem host tests run with `./scripts/test-unit.sh`. They
cover parsing/status, ordered kernel actions, invalid pipeline contexts,
capacity limits, snapshot validation, and preservation of live data after
errors. The same filesystem and shell modules are linked into the kernel.
