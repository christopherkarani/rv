#!/usr/bin/env bash
# Open rv boxes under real Firecracker and end them with rv's own commands.
#
#   Scripts/firecracker-commands-e2e.sh [--cache DIR]
#
# firecracker-box-e2e.sh --box-commands, under a name the ledger can point at.
# What it needs and its exit status are said there.
set -euo pipefail

exec "$(cd "$(dirname "$0")" && pwd)/firecracker-box-e2e.sh" --box-commands "$@"
