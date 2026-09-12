#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/build.sh
mkdir -p .artifacts
python3 scripts/mkdisk.py .artifacts/ziggurat.img
args=(-machine pc -accel tcg -cpu qemu64 -m 128M -vga std
  -kernel zig-out/bin/ziggurat.elf
  -drive file=.artifacts/ziggurat.img,format=raw,if=ide,index=0
  -device isa-debug-exit,iobase=0xf4,iosize=0x04
  -rtc base=utc -no-reboot)
case "${1:-}" in
  --headless) shift; args+=(-display none -serial mon:stdio) ;;
  --debug) shift; args+=(-s -S -serial file:.artifacts/serial.log) ;;
  *) args+=(-serial file:.artifacts/serial.log) ;;
esac
exec qemu-system-x86_64 "${args[@]}" "$@"
