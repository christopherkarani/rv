#!/usr/bin/env bash
# Build the C hook libFuzzer harness: Fuzz/CHook/build.sh [OUT]
# Needs clang with compiler-rt (Ubuntu: libclang-rt-18-dev).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SRC="$ROOT/Sources/rv-c"
OUT="${1:-$ROOT/.build/fuzz-chook}"
mkdir -p "$OUT"
clang -O1 -g -std=c11 -Wall -Wextra -Werror \
  -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=all \
  -I "$SRC" \
  -o "$OUT/rv-fuzz-chook" \
  "$ROOT/Fuzz/CHook/fuzz_chook.c" \
  "$SRC/json_escape.c" \
  "$SRC/json_reply.c" \
  "$SRC/hook_fallback.c"
printf '%s\n' "$OUT/rv-fuzz-chook"
