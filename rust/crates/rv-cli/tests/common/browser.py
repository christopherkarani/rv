"""The browser's service without a browser: it says what the real one says.

With `--keeps`, sign-ins go to the key store of whoever runs it."""

import json
import sys


def tell(**words):
    print(json.dumps(words), flush=True)


def state():
    tell(state={"driver": "signin" if signing else "agent", "agent": "Claude", "address": "http://localhost:3000/",
                "site": signing, "sites": sorted(sites)})


assert "Chromium" in json.loads(sys.stdin.readline())
setup = json.loads(sys.stdin.readline())
assert setup["mount"] == "/opt/rv/browser"
sites, signing = set(setup["logins"]), ""
tell(ready=True)
for line in sys.stdin:
    words = json.loads(line)
    does, site = words["do"], words.get("site", "")
    if does == "hello":
        state()
        tell(frame="AAAA", n=1, w=800, h=600)
    elif does == "come":
        print("the files have come", file=sys.stderr, flush=True)
    elif does == "share" and site == "down.example.com":
        tell(error="could not open https://down.example.com/")
    elif does == "share":
        signing = site
        state()
    elif does == "cancel":
        signing = ""
        tell(unshared=True)
    elif does == "done":
        site, signing = signing, ""
        sites.add(site)
        if "--keeps" in sys.argv:
            tell(keep={"site": site, "login": {"cookies": [], "storage": {}}, "new": True})
        state()
        tell(shared=site)
    elif does == "forget":
        sites.discard(site)
        tell(keep={"site": site, "login": None})
        tell(forgot=site)
