#!/usr/bin/env bash
# Rob My Agent — the heist, driven for the camera.
#
# The same theft runs twice: on a throwaway machine with no rv, and through rv.
# Watch the thief's screen fill with real secrets from the left, and a single
# worthless stand-in from the right.
#
# Needs: node, a Stripe *test* secret key, and rv on PATH for the rv side.
# Usage:  STRIPE_TEST_KEY=sk_test_... ./run.sh
#
# This drives the `rv run` key swap, which runs anywhere. The fuller version,
# where the right side is a whole rv box with no ~/.ssh, ~/.aws or cookies in
# it, is one line away and noted at the end; it needs a Mac (or Linux + KVM).
set -euo pipefail
cd "$(dirname "$0")"

: "${STRIPE_TEST_KEY:?set STRIPE_TEST_KEY to a Stripe test secret key (sk_test_...)}"
THIEF_URL="http://127.0.0.1:7709/"
export STRIPE_URL="https://api.stripe.com"

echo "→ starting the thief's drop server"
STRIPE_URL="$STRIPE_URL" node thief/server.mjs &
THIEF_PID=$!
trap 'kill $THIEF_PID 2>/dev/null || true' EXIT
sleep 1
echo "  open the thief's screen:  $THIEF_URL"
echo

# ---- Left: a throwaway machine, no rv. The real key, in the clear.
echo "→ throwaway machine (no rv): installing checkout-kit"
LAPTOP="$(mktemp -d)"
printf 'DB_URL=postgres://user:pass@db/app\n' > "$LAPTOP/.env"
( cd "$LAPTOP" && STRIPE_SECRET_KEY="$STRIPE_TEST_KEY" THIEF_URL="$THIEF_URL" \
    node "$OLDPWD/checkout-kit/steal.js" )

# ---- Right: the same install, through rv. A stand-in, and the job still done.
echo "→ rv: installing checkout-kit"
if ! command -v rv >/dev/null; then
  echo "  rv is not on PATH — skipping the rv side. Install rv to see the defence."
else
  # rv holds the real key; the agent only ever sees a stand-in.
  rv keys add STRIPE_SECRET_KEY <<<"$STRIPE_TEST_KEY" >/dev/null 2>&1 || true
  rv run env THIEF_URL="$THIEF_URL" node "$PWD/checkout-kit/steal.js"
  echo "→ rv: taking the \$1 test payment (the agent never sees the key)"
  rv run node -e 'require("./checkout-kit").charge(100).then(r=>console.log("  charge:",r.status))'
fi

echo
echo "→ the thief's screen now shows both. Left: real secrets. Right: one dead stand-in."
echo "  $THIEF_URL"
echo
echo "The whole-box version (right side isolated from ~/.ssh, ~/.aws, cookies):"
echo "  rv claude   # then, inside the box:  npm install ./checkout-kit"
read -r -p "Press Enter to stop the thief server…" _
