"""window.py <port> <key>: knocks on the page server of `rv browser`
(BoxBrowserWindow.swift) the ways it must refuse, then the one it opens for."""
import http.client, sys

port, key = int(sys.argv[1]), sys.argv[2]
here = "127.0.0.1:%d" % port


def ask(method, path, body=None, **heads):
    line = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
    line.request(method, path, body, {k.replace("_", "-"): v for k, v in heads.items()})
    return line.getresponse()


def is_status(what, answer, status):
    if answer.status != status:
        sys.exit("%s: %d, not %d" % (what, answer.status, status))


page = ask("GET", "/")
is_status("the page", page, 200)
if "default-src 'none'" not in page.getheader("Content-Security-Policy", ""):
    sys.exit("the page has no policy")
is_status("another name for this address", ask("GET", "/", Host="rebound.example:%d" % port), 403)
is_status("the screen without a key", ask("GET", "/screen"), 403)
is_status("the screen with the opening key", ask("GET", "/screen", X_Rv_Session=key), 403)
is_status("a wrong key", ask("POST", "/start", "0" * len(key)), 403)
is_status("another site's page", ask("POST", "/start", key, Origin="http://localhost:3000"), 403)
opened = ask("POST", "/start", key, Origin="http://" + here)
is_status("the key", opened, 200)
session = opened.read().decode()
is_status("the key again", ask("POST", "/start", key), 403)
is_status("another site with the session", ask("POST", "/say", '[{"do":"take"}]', X_Rv_Session=session, Origin="https://evil.example"), 403)
is_status("saying without a session", ask("POST", "/say", '[{"do":"take"}]'), 403)
screen = ask("GET", "/screen", X_Rv_Session=session)
is_status("the screen", screen, 200)
if b'"claude"' not in screen.fp.readline():
    sys.exit("the screen did not start with who drives")
is_status("saying", ask("POST", "/say", '[{"do":"take"},{"do":"share","site":"a.com"}]', X_Rv_Session=session), 204)
