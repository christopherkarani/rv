#!/usr/bin/env bash
# Unit tests for rv's Pi package (no Swift): renders the index.ts template
# and runs Tests/PiPackage with node's test runner (node 22+).
#
#   Scripts/test-pi-package.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TEMPLATE="$ROOT/Sources/RVDomain/Resources/pi/rv-pi-index.ts.tmpl"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

grep -q '__RV_BINARY__' "$TEMPLATE" || { echo "test-pi-package: $TEMPLATE has no __RV_BINARY__" >&2; exit 1; }
# The rendered package must parse as an ES module; each test bakes its own
# fake rv into the placeholder, so the syntax check uses a stand-in path.
sed 's|__RV_BINARY__|/usr/local/bin/rv|' "$TEMPLATE" > "$OUT/index.mjs"
node --check "$OUT/index.mjs"
cp "$TEMPLATE" "$OUT/index.ts.tmpl"

RV_PI_TEMPLATE="$OUT/index.ts.tmpl" node --test "$ROOT"/Tests/PiPackage/*.test.mjs
