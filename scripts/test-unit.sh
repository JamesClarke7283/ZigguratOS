#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
zig_bin="${ZIG:-.tools/zig-x86_64-linux-0.15.2/zig}"
if [[ ! -x "$zig_bin" ]]; then zig_bin=zig; fi
"$zig_bin" test src/shell.zig
