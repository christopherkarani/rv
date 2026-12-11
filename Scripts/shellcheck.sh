#!/usr/bin/env bash
# Scripts/shellcheck.sh — shellcheck every tracked shell script at warning level.
#
# Usage: Scripts/shellcheck.sh
# CI (pr.yml preflight) runs it; ubuntu runners ship shellcheck. Locally,
# install it (brew install shellcheck / apt-get install shellcheck).
set -euo pipefail
cd "$(dirname "$0")/.."
command -v shellcheck >/dev/null 2>&1 || {
  printf 'shellcheck.sh: shellcheck is not installed\n' >&2
  exit 127
}
files=()
while IFS= read -r f; do files+=("$f"); done < <(git ls-files '*.sh')
shellcheck --severity=warning "${files[@]}"
printf 'shellcheck: %d scripts clean at warning level\n' "${#files[@]}"
