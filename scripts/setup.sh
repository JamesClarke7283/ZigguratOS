#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=0.15.2
archive="zig-x86_64-linux-$version.tar.xz"
digest=02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239
if [[ "$(uname -m)" != x86_64 || "$(uname -s)" != Linux ]]; then
  echo 'Install Zig 0.15.2 for your host from https://ziglang.org/download/ and set ZIG.' >&2
  exit 1
fi
mkdir -p .tools
if [[ ! -x ".tools/zig-x86_64-linux-$version/zig" ]]; then
  curl --fail --location "https://ziglang.org/download/$version/$archive" -o ".tools/$archive"
  echo "$digest  .tools/$archive" | sha256sum --check
  tar -xf ".tools/$archive" -C .tools
fi
".tools/zig-x86_64-linux-$version/zig" version
for tool in qemu-system-x86_64 objcopy python3; do
  command -v "$tool" >/dev/null || { echo "Missing dependency: $tool" >&2; exit 1; }
done
