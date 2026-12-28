#!/usr/bin/env python3
"""Prints why Apple refused a program: release/notary-log.py SUBMISSION

It only reads. It needs no Mac, and NOTARY_KEY_ID, NOTARY_ISSUER_ID and
NOTARY_KEY_PATH as sign-macos.sh does.
"""
import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

submission = sys.argv[1]
if not re.fullmatch(r"[0-9a-f-]{36}", submission):
    sys.exit("notary-log: that is not the id of a submission")


def word(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=")


def numbers(der):
    """The two numbers of an ECDSA signature, 32 bytes each."""
    at, both = 2, b""
    for _ in range(2):
        size = der[at + 1]
        both += der[at + 2 : at + 2 + size].lstrip(b"\0").rjust(32, b"\0")
        at += 2 + size
    return both


now = int(time.time())
head = {"alg": "ES256", "kid": os.environ["NOTARY_KEY_ID"], "typ": "JWT"}
body = {
    "iss": os.environ["NOTARY_ISSUER_ID"],
    "iat": now,
    "exp": now + 300,
    "aud": "appstoreconnect-v1",
}
text = b".".join(word(json.dumps(part).encode()) for part in (head, body))
signed = subprocess.run(
    ["openssl", "dgst", "-sha256", "-sign", os.environ["NOTARY_KEY_PATH"]],
    input=text,
    capture_output=True,
    check=True,
).stdout
token = (text + b"." + word(numbers(signed))).decode()

ask = urllib.request.Request(
    f"https://appstoreconnect.apple.com/notary/v2/submissions/{submission}/logs",
    headers={"Authorization": f"Bearer {token}"},
)
with urllib.request.urlopen(ask, timeout=60) as answer:
    where = json.load(answer)["data"]["attributes"]["developerLogUrl"]
with urllib.request.urlopen(where, timeout=60) as answer:
    print(json.dumps(json.load(answer), indent=2))
