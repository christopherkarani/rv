#!/usr/bin/env bash
# Scripts/throwaway-localhost-ca.sh DIRECTORY [BUNDLE [NAME...]]
#
# For the end-to-end trials that need a real HTTPS request to a stand-in
# API on this machine: makes DIRECTORY (which must not exist) and in it a
# certificate for localhost and 127.0.0.1 (server.pem, server.key), good
# for two days, signed by an authority made for it (ca.pem), and
# bundle.crt, which is BUNDLE (default: the system's) with that authority
# added. The authority's key is deleted: it signs nothing else. Each NAME
# is one more host the certificate is good for.
#
# Nothing here trusts it. A trial binds bundle.crt over the system's in a
# mount namespace of its own.
set -euo pipefail

DIRECTORY="${1:?usage: throwaway-localhost-ca.sh DIRECTORY [BUNDLE [NAME...]]}"
BUNDLE="$(readlink -f "${2:-/etc/ssl/certs/ca-certificates.crt}")"

die() { printf 'throwaway-localhost-ca: %s\n' "$*" >&2; exit 1; }
[[ -f "$BUNDLE" ]] || die "$BUNDLE is missing (package ca-certificates)"
command -v openssl >/dev/null || die "openssl is not installed"

mkdir -m 0755 "$DIRECTORY"
cd "$DIRECTORY"
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=rv e2e CA" 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=localhost" 2>/dev/null
names="DNS:localhost,IP:127.0.0.1"
for name in "${@:3}"; do names+=",DNS:$name"; done
printf 'subjectAltName=%s\n' "$names" > san.cnf
openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem -days 2 \
  -extfile san.cnf 2>/dev/null
rm -f ca.key ca.srl server.csr san.cnf
cat "$BUNDLE" ca.pem > bundle.crt
chmod 0644 ./*
