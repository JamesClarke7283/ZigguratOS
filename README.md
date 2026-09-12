# ZigguratOS

A bootable **x86-64 operating system written in Zig**, with a small assembly boot
trampoline and interrupt entry stubs. It starts at an 80×25 text console and opens
a software-rendered graphical desktop with `startx`. The kernel runs directly on
QEMU's virtual hardware; there is no host OS or browser underneath the desktop.

![ZigguratOS desktop](docs/screenshots/desktop.png)

## Boot it

Requires Zig **0.15.2**, QEMU's `qemu-system-x86_64`, GNU `objcopy`, Python 3.10+, and
Make. The setup script downloads the pinned official Linux x86-64 Zig compiler
into `.tools/` and verifies its SHA-256 digest. Install QEMU and binutils using
your system's package manager if they are missing.

```sh
./scripts/setup.sh
make run
```

The QEMU window starts at the TTY. Type:

```sh
help
startx
```

Use the mouse to launch Terminal, Files, and About from the dock. Drag Terminal
by its title bar. Files browses the live filesystem and previews text files.
`F1` switches to the TTY; `F2` opens the desktop. The shell command `tty` and the
dock's TTY button also return to the text console. After graphics has been
initialized, the TTY is drawn into the framebuffer; the initial boot uses real
VGA text mode.

For a terminal-only QEMU session:

```sh
make headless
```

Use an 80-column VT100-compatible terminal for serial cursor editing. QEMU's
`Ctrl+A`, then `X` exits the headless emulator; `Ctrl+C` is sent to the guest.
`shutdown` powers off the guest. `reboot` requests a machine reset; the default
runner uses `-no-reboot`, so QEMU exits instead of immediately booting again.
Remove that flag in `scripts/run.sh` to keep QEMU running through a reset.

## Use the shell

```sh
pwd
ls -la
mkdir -p projects/demo
cd projects/demo
echo 'Hello from a Zig kernel' > notes.txt
echo 'Files survive a saved reboot' >> notes.txt
cat notes.txt | grep Zig
cat < notes.txt | wc -l
export PROJECT=ZigguratOS
echo "$PROJECT: $PWD"
false; echo $?
sync
startx
```

| Area | Commands and syntax |
| --- | --- |
| Files | `pwd`, `ls`, `cd`, `cat`, `mkdir`, `touch`, `rm`, `rmdir`, `cp`, `mv`, `stat`, `tree` |
| Text | `echo`, `grep`, `wc`, `head`, `tail` |
| Shell | Single/double quotes, escapes, variables, `$?`, `\|`, `>`, `>>`, `<`, `;`, comments, `env`, `export`, `history`, `true`, `false`, `clear` |
| System | `uname`, `whoami`, `date`, `uptime`, `free`, `df`, `sync` |
| Desktop/power | `startx`, `tty`, `exit`, `shutdown`, `poweroff`, `reboot` |

Arrow keys move the cursor and browse recent commands. Home/End, Delete,
Backspace, Ctrl+A/E, Ctrl+U, Ctrl+L, and Ctrl+C support line editing. Tab completes
an unambiguous command or unquoted path. Command lines hold up to 511 bytes.

Mode, power, and storage actions run in order in command lists, so
`echo saved > note.txt; sync; shutdown` saves before shutting down. They are
rejected inside pipelines. Pipelines run built-in commands sequentially through
bounded buffers; they do not create processes.

## Save files

`make run` creates `.artifacts/ziggurat.img`, a dedicated 16 MiB IDE data disk, if
it does not already exist. **Run `sync` to save changes before shutdown.** On boot,
the kernel restores the newest valid filesystem snapshot. Unsynced changes are
lost when QEMU exits.

Two alternating snapshot slots retain the previous generation. Each has header
and payload checksums. A save writes and flushes the inactive slot's data before
committing its header. If the newest snapshot is damaged, the loader attempts
the previous valid one. Only disks with the ZigguratOS image signature are
accepted for writes. This is a custom snapshot format, not FAT/ext2.

The filesystem contains up to 128 nodes, with 63-byte names, paths up to 512
bytes, and files up to 4,096 bytes. Shell streams hold 16,384 bytes. Limits report
errors. Initial files include `/home/guest/welcome.txt`, `/etc/os-release`, and
`/docs/guide.txt`.

## Build, test, and debug

```sh
make                         # ReleaseSafe kernel and Multiboot wrapper
make test                    # Unit tests plus all three QEMU suites
make debug                   # QEMU paused, GDB server on localhost:1234
gdb zig-out/bin/kernel64.elf
# In GDB: target remote :1234
#         break kernel_main
#         continue
```

Set `ZIG=/absolute/path/to/zig` to choose your Zig 0.15.2 compiler. The build can
also run with `./scripts/build.sh -Doptimize=ReleaseFast`; ReleaseSafe is the
tested default. `zig build` alone produces the native ELF64 kernel. The build
script additionally creates an ELF32 **loader wrapper** because QEMU's Multiboot
v1 direct loader expects ELF32 metadata. The assembly switches to long mode
before calling Zig; all kernel Zig code is compiled for x86-64. Keep
`kernel64.elf` for correct 64-bit debugging symbols.

The tests boot real QEMU guests and verify shell behavior, PS/2 input, desktop
mouse controls, framebuffer output, and disk persistence across fresh boots.
They also corrupt copies of snapshot headers and data to check fallback
recovery. Logs and screenshots go in `.artifacts/`. See [testing details](docs/TESTING.md).

## Implementation

| Source | Responsibility |
| --- | --- |
| `src/arch/x86_64/boot.S` | Multiboot entry, initial page tables, GDT, long-mode transition, stack |
| `src/arch/x86_64/interrupts.*` | Exception entry/diagnostics, IDT, PIC, PIT timer |
| `src/kernel.zig` | Boot sequence, input/event loop, TTY/GUI transitions |
| `src/drivers/` | COM1, PS/2, PCI/BGA framebuffer, ATA PIO |
| `src/console.zig`, `src/editor.zig` | Console cells, VGA output, serial output, line editing/history |
| `src/fs.zig`, `src/storage.zig` | Hierarchical RAM filesystem, validated snapshots, disk commits |
| `src/shell.zig` | Parsing, variables, built-in commands, pipes, redirection |
| `src/desktop.zig`, `src/font.zig` | Desktop windows, file viewer, software drawing, original bitmap font |

Runtime code is Zig and assembly. Shell and Python scripts are host build/test
tools. The kernel uses static memory, a 128 KiB boot stack, and an initial 4 GiB
identity map using 2 MiB pages. Timer interrupts wake a single event loop; input
devices are polled. QEMU TCG, `qemu64`, 128 MiB RAM, the `pc` machine, standard
VGA, PS/2 input, and primary-master IDE are the tested configuration.

This is a working early-stage OS with a **POSIX-like kernel shell**, not a
POSIX-conforming general-purpose operating system. It does not yet provide
userspace/ring-3 isolation, a syscall ABI, executable loading, processes,
preemptive scheduling, networking, USB, audio, or hardware portability. File
permission strings are descriptive; there is no access-control enforcement.

The next kernel stages are a physical-page allocator and protected address
spaces, userspace with an ELF loader/syscalls, then scheduling and process-backed
pipes. Those foundations come before running external Unix software.

## References and license

- [Zig 0.15.2 language documentation](https://ziglang.org/documentation/0.15.2/)
- [Zig compiler downloads](https://ziglang.org/download/)
- [GNU Multiboot specification](https://www.gnu.org/software/grub/manual/multiboot/multiboot.html)
- [QEMU invocation documentation](https://www.qemu.org/docs/master/system/invocation.html)

See [LICENSE](LICENSE) for the repository's GNU GPL v3 license. The bitmap font
is original data included with this project.
