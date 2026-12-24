#!/usr/bin/env bash
# Scripts/ci-apt.sh PACKAGE...
#
# Installs the Debian packages a CI job on a hosted Ubuntu runner lacks.
#
# A plain `apt-get install` also upgraded every listed package the runner
# image already has (gcc, g++, gfortran, the C library: over 100 MB). On a
# slow mirror that took 10 to 22 minutes, in one job of nearly every busy
# hour. What is installed stays as it is, and a stalled download is dropped
# and tried again.
set -euo pipefail

if [[ $# -eq 0 ]]; then
  printf 'usage: %s PACKAGE...\n' "$(basename "$0")" >&2
  exit 2
fi

missing=()
for package in "$@"; do
  status="$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)"
  [[ "$status" == "install ok installed" ]] || missing+=("$package")
done
if [[ ${#missing[@]} -eq 0 ]]; then
  echo "ci-apt: all $# packages are already installed"
  exit 0
fi
echo "ci-apt: installing ${missing[*]}"

# packages.microsoft.com answers 403 on hosted runners; rv needs nothing from it.
{ grep -rl packages.microsoft.com /etc/apt/sources.list.d/ || true; } | xargs -r sudo rm -f

options=(-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20)
sudo apt-get "${options[@]}" update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get "${options[@]}" install -y --no-upgrade "${missing[@]}"
