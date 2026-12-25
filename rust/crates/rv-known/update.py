#!/usr/bin/env python3
"""Writes src/rules.tsv and NOTICE out of a release of MongoDB's Kingfisher:

    curl -LO https://static.crates.io/crates/kingfisher-rules/kingfisher-rules-5.0.1.crate
    python3 update.py kingfisher-rules-5.0.1.crate

Taken over is what a key looks like: the rule's name, written as a variable,
the words that a text with one has, how random it is at least, how many digits
and large and small letters it has, and the pattern. rv leaves out how
Kingfisher asks a service whether a key works, and how it revokes one. It also
leaves out rules for what is no secret (a user name, an address), and those
for one file of one tool, because rv looks at every file that Git does not
track.

It needs PyYAML. The release's SHA-256 is written here: look at what changed
before you change it."""

import hashlib
import io
import re
import re._parser as parser
import sys
import tarfile
from pathlib import Path

import yaml

RELEASE = "kingfisher-rules-5.0.1"
SHA256 = "9f84f0c11bda945c613345911e24432d7eeeef8f8f69654eb628886df88b8f5a"
HERE = Path(__file__).parent


class Loader(yaml.CSafeLoader):
    """A `=` alone is a text here."""


Loader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))


def needed(pattern):
    """Words of which a text must have one, or there is no match in it."""

    def best(options):
        options = [words for words in options if words]
        return max(options, key=lambda words: min(map(len, words)), default=None)

    def each(items):
        """All that a part can be, when that is a few words."""
        words = {""}
        for kind, value in items:
            if kind is parser.LITERAL and 32 < value < 127:
                ends = {chr(value).lower()}
            elif kind is parser.IN and all(kind is parser.LITERAL for kind, _ in value):
                ends = {chr(letter).lower() for _, letter in value}
            elif kind is parser.SUBPATTERN:
                ends = each(value[3])
            elif kind is parser.BRANCH:
                branches = [each(branch) for branch in value[1]]
                ends = set().union(*branches) if all(branches) else None
            else:
                ends = None
            words = {word + end for word in words for end in ends} if ends else None
            if not words or len(words) > 12:
                return None
        return words

    def of(items):
        options, run = [], {""}
        for item in items:
            ends = each([item])
            if ends and len(run) * len(ends) <= 12:
                run = {word + end for word in run for end in ends}
                continue
            options, run = options + [run], ends or {""}
            kind, value = item
            if kind is parser.SUBPATTERN:
                options.append(of(value[3]))
            elif kind is parser.BRANCH:
                all_of = [of(branch) for branch in value[1]]
                options.append(set().union(*all_of) if all(all_of) else None)
            elif kind in (parser.MAX_REPEAT, parser.MIN_REPEAT) and value[0] > 0:
                options.append(of(value[2]))
        return best([words for words in options + [run] if words and all(words)])

    python = pattern.replace(r"\z", r"\Z").replace("[:alnum:]", "a-zA-Z0-9").replace("[:alpha:]", "a-zA-Z")
    python = python.replace("[:digit:]", "0-9").replace("[:xdigit:]", "0-9a-fA-F").replace("[:space:]", r"\s")
    return of(parser.parse(python))


def least(rule):
    """How random a key is at least, in bits for each of its letters."""
    found = [float(rule.get("min_entropy") or 0)]

    def walk(node):
        if isinstance(node, dict):
            left, right = node.get("left"), node.get("right")
            if node.get("operator") in ("<", "<=") and isinstance(left, dict) and isinstance(right, dict):
                if left.get("callee", {}).get("value") == "entropy" and "value" in right:
                    found.append(float(right["value"]))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(rule.get("betterleaks_filter"))
    return max(found)


def is_taken(rule):
    name = rule["id"].rsplit("/")[-1]
    is_secret = rule.get("visible", True) or re.search("secret-|-secret$|passphrase|security-token|ovh", name)
    # For these rv has its own: whatever is random and has a key's name, a password
    # in an address or in a list of settings, and the inside of a private key. A
    # public key is none, and the user before a password in `curl -u` stays.
    own = "pub-key|generic-api-key|generic-credential-uri|private-key$|connection-string.password|curl-auth-user"
    return is_secret and not rule.get("path") and not re.search(own, name)


def notice(notices):
    """Who wrote the rules. The word lists that Kingfisher also names are not here."""
    parts = dict(re.findall(r"(?ms)^===== (.*?) =====\n(.*?)(?=^===== |\Z)", notices))
    mit = parts["Betterleaks (MIT)"].strip()
    google = parts["Upstream source header"].split("\n\n")[0].strip()
    veles = parts["Veles / OSV-SCALIBR (Apache-2.0)"].strip().split("\n")[0]
    return f"""Keys of known services

src/rules.tsv holds rules of {RELEASE.replace("-rules-", " ")}, by MongoDB, Inc.:
https://github.com/mongodb/kingfisher

rv changed them. It takes a rule's name, words, limits and pattern, and leaves
the rest out. update.py does that, and says which rules it does not take.

Kingfisher is under the Apache License, Version 2.0, and so are the rules that
it took from Veles in Google's OSV-SCALIBR ({veles}):

{google}

The other rules came to Kingfisher from Betterleaks:

{mit}
"""


def main():
    release = Path(sys.argv[1]).read_bytes()
    if hashlib.sha256(release).hexdigest() != SHA256:
        sys.exit("This is not the release that this script knows.")
    files = tarfile.open(fileobj=io.BytesIO(release))
    read = lambda name: files.extractfile(f"{RELEASE}/{name}").read().decode()
    lines = []
    for source in ("betterleaks", "kingfisher", "veles"):
        for rule in yaml.load(read(f"generated/rules/{source}.yml"), Loader)["rules"]:
            if not is_taken(rule):
                continue
            pattern = rule["pattern"].strip()
            if re.match(r"\(\?[a-z]*x", pattern):
                if re.search(r"(?m)(?<!\\)#.*$", re.sub(r"\[[^\]]*\]", "", pattern)):
                    sys.exit(f"{rule['id']}: a note in the pattern")
                pattern = re.sub(r"\s*\n\s*", " ", pattern)
            words = rule.get("keywords") or needed(pattern)
            if any("," in word for word in words or []):
                sys.exit(f"{rule['id']}: a comma")
            if not words or min(map(len, words)) < 3:
                print("always looked for:", rule["id"], words)
                words = []
            group = str(rule.get("betterleaks_secret_group") or 0)
            needs = rule.get("pattern_requirements") or {}
            needs = [needs.get(f"min_{kind}") or 0 for kind in ("digits", "uppercase", "lowercase")]
            words = ",".join(sorted({word.lower() for word in words}))
            name = re.sub(r"\.\d+$", "", rule["id"]).split(".", 1)[1].rsplit("/")[-1]
            name = re.sub(r"\W", "_", name).upper()
            fields = [name, words, group, f"{least(rule):g}", ",".join(map(str, needs)), pattern]
            if any("\t" in field or "\n" in field for field in fields):
                sys.exit(f"{rule['id']}: a tab or a line")
            lines.append("\t".join(fields) + "\n")
    (HERE / "src/rules.tsv").write_text("".join(lines))
    (HERE / "NOTICE").write_text(notice(read("generated/NOTICES.txt")))
    print(len(lines), "rules")


main()
