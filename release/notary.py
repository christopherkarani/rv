#!/usr/bin/env python3
"""Talks to Apple's notary service without a Mac.

  release/notary.py why SUBMISSION    prints why Apple refused a program
  release/notary.py send PROGRAM      sends a signed Mac program again, and waits

Apple's yes counts for the very program that was sent, wherever a copy of it
is. So one that went out before the yes needs no new release.

It needs NOTARY_KEY_ID, NOTARY_ISSUER_ID and NOTARY_KEY_PATH as sign-macos.sh
does, and to send also openssl and aws.
"""
import base64
import hashlib
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import zipfile

SERVICE = "https://appstoreconnect.apple.com/notary/v2/submissions"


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


def token():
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
    return (text + b"." + word(numbers(signed))).decode()


def ask(path="", body=None):
    request = urllib.request.Request(
        SERVICE + path,
        headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"},
        data=None if body is None else json.dumps(body).encode(),
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as answer:
            return json.load(answer)["data"]
    except urllib.error.HTTPError as error:
        sys.exit(f"notary: Apple says {error.code}: {error.read().decode(errors='replace')}")


def why(submission):
    if not re.fullmatch(r"[0-9a-f-]{36}", submission):
        sys.exit("notary: that is not the id of a submission")
    where = ask(f"/{submission}/logs")["attributes"]["developerLogUrl"]
    with urllib.request.urlopen(where, timeout=60) as answer:
        print(json.dumps(json.load(answer), indent=2))


def send(program):
    packed = io.BytesIO()
    with zipfile.ZipFile(packed, "w", zipfile.ZIP_DEFLATED) as archive:
        archive.write(program, "rv")
    packed = packed.getvalue()
    made = ask(body={"submissionName": "rv.zip", "sha256": hashlib.sha256(packed).hexdigest()})
    submission, place = made["id"], made["attributes"]
    print("submission", submission, flush=True)
    with tempfile.NamedTemporaryFile(suffix=".zip") as file:
        file.write(packed)
        file.flush()
        subprocess.run(
            ["aws", "s3", "cp", "--only-show-errors", "--region", "us-west-2",
             file.name, f"s3://{place['bucket']}/{place['object']}"],
            env={
                "PATH": os.environ["PATH"],
                "HOME": os.environ["HOME"],
                "AWS_ACCESS_KEY_ID": place["awsAccessKeyId"],
                "AWS_SECRET_ACCESS_KEY": place["awsSecretAccessKey"],
                "AWS_SESSION_TOKEN": place["awsSessionToken"],
            },
            check=True,
        )
    for _ in range(120):
        time.sleep(15)
        status = ask(f"/{submission}")["attributes"]["status"]
        if status != "In Progress":
            break
    print("status", status, flush=True)
    if status != "In Progress":
        why(submission)
    if status != "Accepted":
        sys.exit(1)


match sys.argv[1:]:
    case ["why", submission]:
        why(submission)
    case ["send", program]:
        send(program)
    case _:
        sys.exit(__doc__)
