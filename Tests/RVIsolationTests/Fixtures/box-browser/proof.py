"""proof.py <service program file> <chromium> <empty folder>: what the box
browser promises (BoxBrowser.swift), against a real Chromium. Exits 0 when
every promise held."""
import json, os, sys, threading, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from world import Agent, Service, World  # noqa: E402

program, site = open(sys.argv[1]).read(), "staging.shop.test"
world = World(sys.argv[3], sys.argv[2])


def holds(what, true):
    print(("ok    " if true else "FAIL  ") + what, flush=True)
    if not true:
        sys.exit(1)


box = Service(world, program, {})
claude, shop = Agent(world, "claude"), "localhost:%d" % world.shop
holds("the agent reads a page of its own", "Pricing" in claude.text("open", url=shop) + claude.text("read"))
holds("the agent gets a picture", claude.use("screenshot")["content"][1]["type"] == "image")
saved = claude.use("screenshot", save=True)["content"][0]["text"].rpartition("Saved as ")[2]
holds("a picture it asks to keep is a PNG file", open(saved, "rb").read(8) == b"\x89PNG\r\n\x1a\n")
holds("a script runs on localhost", "Shop" in claude.text("run_script", script="document.title"))
for address in ("file:///etc/passwd", "javascript:alert(1)", "chrome://version"):
    holds("refused: " + address, claude.use("open", url=address).get("isError"))

box.tell(do="hello")
state = box.wait("state", lambda s: s["agent"] == "claude")
holds("the window says who drives", state["driver"] == "agent" and state["address"].startswith("http://" + shop))
time.sleep(0.5)
holds("the window gets pictures", box.frames > 0)
box.tell(do="take")
box.wait("state", lambda s: s["driver"] == "you")
answers = []
waiting = threading.Thread(target=lambda: answers.append(claude.use("screenshot")))
waiting.start()
time.sleep(0.5)
holds("the agent waits while the person drives", answers == [])
box.tell(do="give")
waiting.join(20)
holds("and goes on after", len(answers) == 1 and not answers[0].get("isError"))

for name in ("localhost:3000", "../x", "http://a.b"):
    box.tell(do="share", site=name)
    box.wait("error")
holds("only a website's name is shared", True)
box.tell(do="share", site=site)
box.wait("state", lambda s: s["driver"] == "signin" and s["site"] == site and site in s["address"])
box.tell(do="done")
holds("nothing to keep before the sign-in", box.wait("unsigned") == site)
box.tell(do="open", url="https://sso.corp.test/ok")
box.wait("state", lambda s: s["address"].endswith("/home"))
time.sleep(0.5)
box.tell(do="done")
holds("the sign-in is kept", box.wait("shared") == site)
kept = json.dumps(box.keep)
holds("with the site's own cookie and storage", "SITESECRET" in kept and "LOCALSECRET" in kept)
holds("and nothing of the company login page", "COMPANYSECRET" not in kept)
seen = claude.text("open", url="https://%s/home" % site) + claude.text("read")
holds("the agent is signed in there", "Signed in here" in seen)
holds("no script and no console on that site", claude.use("run_script", script="document.cookie").get("isError"))
holds("the agent never saw the login", not any(s in seen for s in ("SITESECRET", "LOCALSECRET")))
world.asked.clear()
claude.text("open", url="https://sso.corp.test/")
holds("the company page is signed out", all("COMPANYSECRET" not in c for _, _, c in world.asked))
box.stop()

box = Service(world, program, dict(box.keep))
codex = Agent(world, "codex")
holds("a new boot tells the agent", site in codex.ask("initialize")["instructions"])
holds("and is still signed in", "Signed in here" in codex.text("open", url="https://%s/home" % site) + codex.text("read"))
box.tell(do="forget", site=site)
holds("forgotten", box.wait("forgot") == site and box.keep[site] is None)
holds("and signed out", "Signed in here" not in codex.text("open", url="https://%s/home" % site) + codex.text("read"))
box.stop()
