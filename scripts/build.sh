#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${ZIG:-}" ]]; then
  zig_bin="$ZIG"
elif [[ -x .tools/zig-x86_64-linux-0.15.2/zig ]]; then
  zig_bin=.tools/zig-x86_64-linux-0.15.2/zig
elif command -v zig >/dev/null 2>&1; then
  zig_bin=zig
else
  zig_bin=.tools/zig-x86_64-linux-0.15.2/zig
fi
if [[ ! -x "$zig_bin" ]] && ! command -v "$zig_bin" >/dev/null 2>&1; then
  echo 'Zig 0.15.2 required. Run ./scripts/setup.sh first.' >&2
  exit 1
fi
if [[ "$("$zig_bin" version)" != 0.15.2 ]]; then
  echo 'This kernel targets Zig 0.15.2. Set ZIG to that compiler.' >&2
  exit 1
fi
"$zig_bin" build "$@"
# QEMU's Multiboot v1 loader expects ELF32 metadata. The payload enters long
# mode and runs the same x86-64 code as kernel64.elf (retained for GDB).
install_prefix=zig-out
build_args=("$@")
for ((i=0; i<${#build_args[@]}; i++)); do
  if [[ "${build_args[i]}" == --prefix && $((i+1)) -lt ${#build_args[@]} ]]; then
    install_prefix="${build_args[i+1]}"
  fi
done
objcopy -O elf32-i386 "$install_prefix/bin/kernel64.elf" "$install_prefix/bin/ziggurat.elf"
echo "Built $install_prefix/bin/ziggurat.elf (x86-64 kernel, Multiboot wrapper)"
