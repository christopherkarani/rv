#!/bin/sh
# Runs the tests of rv's box review script (Tests/RVReview) with python3
# and git, the two things the agent image gives it. No Swift needed.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
exec python3 -m unittest discover -s "$ROOT/Tests/RVReview" -t "$ROOT/Tests/RVReview" -v
