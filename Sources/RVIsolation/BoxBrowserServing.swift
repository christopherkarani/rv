extension BoxBrowser {
    /// The last part of ``service``: who drives, the live picture, the person's
    /// side on stdin and stdout, and one MCP server per agent.
    static let serving = #"""
        # ---- the service: one Chromium, its agents, and the person watching

        class Service(Tools, Logins):
            def __init__(self):
                self.lock, self.hands, self.keeping, self.starting = (threading.RLock() for _ in range(4))
                self.web, self.walled, self.expected, self.helper = None, walls_work(), None, None
                self.seats, self.active, self.signing, self.loose = [], None, None, None
                self.driver, self.watching, self.cast, self.visited, self.pictures = "agent", 0, None, set(), 0
                self.free, self.asked, self.logins = threading.Event(), None, {}
                for site, text in (setup.get("logins") or {}).items():
                    # Text rv keeps and never reads; one that is not JSON signs nothing in.
                    login = quietly(json.loads, text)
                    if isinstance(login, dict):
                        self.logins[site] = login
                self.free.set()

            # -- Chromium

            def start(self):
                with self.starting:
                    if self.web and self.web.alive:
                        return
                    self.web = Chromium(self.walled, self.heard)
                    try:
                        self.web.ask("Target.setAutoAttach", {"autoAttach": True, "waitForDebuggerOnStart": False, "flatten": True})
                        self.web.ask("Browser.setDownloadBehavior", {"behavior": "deny"})
                    except Refused:
                        self.web.stop()
                        self.web = None
                        raise Refused("the browser did not start in this box") from None
                    for login in self.logins.values():
                        quietly(self.put_back, login)

            def tab_of(self, session):
                seats = self.seats + ([self.signing[1]] if self.signing else []) + ([self.helper] if self.helper else [])
                for seat in seats:
                    for tab in seat.tabs:
                        if tab.session == session:
                            return seat, tab
                return None, None

            def heard(self, method, words, session):
                if method == "gone":
                    for seat in self.seats + ([self.signing[1]] if self.signing else []):
                        seat.tabs.clear()
                    self.signing, self.cast = None, None
                    return self.hand("agent")
                if method == "Target.attachedToTarget":
                    return self.attached(words["sessionId"], words["targetInfo"])
                if method == "Target.detachedFromTarget":
                    seat, tab = self.tab_of(words["sessionId"])
                    if tab:
                        seat.tabs.remove(tab)
                        tab.loading.set()
                        self.show()
                    return
                seat, tab = self.tab_of(session)
                if tab is None:
                    return
                if method == "Page.frameNavigated":
                    frame = words["frame"]
                    origin = origin_of(frame["url"])
                    if origin:
                        seat.origins.add(origin)
                        if seat.context is None:
                            self.visited.add(origin)
                    if "parentId" not in frame:
                        tab.frame, tab.address, tab.title = frame["id"], frame.get("unreachableUrl") or frame["url"], ""
                        tab.said.clear()
                        self.state()
                elif method == "Page.navigatedWithinDocument" and words["frameId"] == tab.frame:
                    tab.address = words["url"]
                    self.state()
                elif method == "Page.frameStartedLoading" and words["frameId"] == tab.frame:
                    tab.loading.clear()
                elif method == "Page.frameStoppedLoading" and words["frameId"] == tab.frame:
                    tab.loading.set()
                    self.state()
                elif method == "Runtime.executionContextCreated":
                    tab.contexts[words["context"]["id"]] = words["context"]
                elif method == "Runtime.executionContextDestroyed":
                    tab.contexts.pop(words["executionContextId"], None)
                elif method == "Runtime.executionContextsCleared":
                    tab.contexts.clear()
                elif method == "Runtime.consoleAPICalled":
                    if is_local(tab.contexts.get(words["executionContextId"], {}).get("origin", "")):
                        parts = [str(a.get("value", a.get("description", a.get("type")))) for a in words["args"]]
                        self.note(tab, words["type"], " ".join(parts))
                elif method == "Runtime.exceptionThrown":
                    wrong = words["exceptionDetails"]
                    if is_local(tab.contexts.get(wrong.get("executionContextId"), {}).get("origin", tab.address)):
                        self.note(tab, "error", wrong.get("exception", {}).get("description") or wrong["text"])
                elif method == "Log.entryAdded":
                    if is_local(tab.address):
                        entry = words["entry"]
                        self.note(tab, entry["level"], entry["text"] + (" " + entry["url"] if entry.get("url") else ""))
                elif method == "Fetch.requestPaused":
                    self.web.ask("Fetch.fulfillRequest", {
                        "requestId": words["requestId"], "responseCode": 200, "body": "",
                        "responseHeaders": [{"name": "Content-Type", "value": "text/html"}]}, session)
                elif method == "Page.javascriptDialogOpening":
                    self.dialog(tab, words)
                elif method == "Page.screencastFrame":
                    if self.cast is tab and self.watching:
                        facts = words["metadata"]
                        tell({"frame": words["data"], "n": words["sessionId"], "w": facts["deviceWidth"], "h": facts["deviceHeight"]})

            def attached(self, session, target):
                if target["type"] != "page":
                    return
                with self.lock:
                    opener = target.get("openerId")
                    every = self.seats + ([self.signing[1]] if self.signing else [])
                    seat = next((s for s in every if opener and any(t.target == opener for t in s.tabs)), None)
                    if seat is None and not opener:
                        seat, self.expected = self.expected, None
                    if seat is None:
                        if target["url"] != "about:blank" or opener:
                            quietly(self.web.ask, "Target.closeTarget", {"targetId": target["targetId"]})
                        return
                    tab = Tab(target["targetId"], session, target["url"])
                seat.tabs.append(tab)
                self.web.send("Runtime.runIfWaitingForDebugger", session=session)
                for part in ("Page", "Runtime", "Log"):
                    self.web.ask(part + ".enable", session=session)
                self.shape(seat, tab)
                self.web.ask("Emulation.setFocusEmulationEnabled", {"enabled": True}, session)
                frame = self.web.ask("Page.getFrameTree", session=session)["frameTree"]["frame"]
                tab.address = tab.address or frame.get("unreachableUrl") or frame["url"]
                tab.ready.set()
                self.show()

            def note(self, tab, level, text):
                tab.said.append("%s: %s" % (level, text[:2000]))
                del tab.said[:-200]

            def dialog(self, tab, words):
                if self.driver != "agent" and self.cast is tab and words["type"] in ("confirm", "prompt"):
                    self.asked = tab
                    return tell({"dialog": {"kind": words["type"], "words": words["message"][:500]}})
                yes = words["type"] in ("alert", "beforeunload")
                if words["type"] != "beforeunload":
                    tab.notes.append('The page showed "%s"; rv %s it.' % (words["message"][:300], "closed" if yes else "said no to"))
                self.web.ask("Page.handleJavaScriptDialog", {"accept": yes}, tab.session)

            # -- who drives

            def hand(self, driver):
                self.driver = driver
                (self.free.set if driver == "agent" else self.free.clear)()
                self.show()
                self.state()

            def use(self, seat, tool, words):
                "One call from an agent; waits its turn while the person drives."
                if tool not in TOOLS:
                    raise Refused("this browser has no tool called %s" % tool)
                _, fields, needed = TOOLS[tool]
                words = {k: v for k, v in words.items() if k in fields and v is not None}
                kinds = {"string": (str, "words"), "integer": (int, "a whole number"), "number": ((int, float), "a number"), "boolean": (bool, "true or false")}
                for name in needed:
                    if name not in words:
                        raise Refused("%s needs %s" % (tool, name))
                for name, value in words.items():
                    kind, called = kinds[fields[name][0]]
                    if not isinstance(value, kind):
                        raise Refused("%s must be %s" % (name, called))
                until = time.time() + 45
                while True:
                    if not self.free.wait(timeout=max(0, until - time.time())):
                        raise Refused("The person is signing in to %s. Wait, then try again." % self.signing[0] if self.signing else
                                      "The person is using this browser now. Wait, then try again.")
                    with self.hands:
                        if self.driver == "agent":
                            self.start()
                            self.active = seat
                            try:
                                return getattr(self, "do_" + tool)(seat, **words)
                            finally:
                                self.show()

            # -- the person's side

            def shown(self):
                seat = self.signing[1] if self.signing else self.active or self.loose
                return seat, seat.tab if seat else None

            def show(self):
                "Points the live picture at the tab in use."
                with self.lock:
                    tab = self.shown()[1] if self.watching else None
                    if tab is self.cast:
                        return
                    before, self.cast = self.cast, tab
                if before:
                    quietly(self.web.ask, "Page.stopScreencast", {}, before.session)
                if tab:
                    quietly(self.web.ask, "Page.startScreencast", {"format": "jpeg", "quality": 75, "everyNthFrame": 1}, tab.session)
                self.state()

            def state(self):
                if self.watching:
                    seat, tab = self.shown()
                    tell({"state": {"driver": self.driver, "agent": seat.name if seat and seat.name != "you" else "", "address": tab.address if tab else "",
                                    "site": self.signing[0] if self.signing else "", "sites": sorted(self.logins)}})

            def row(self, tool, words):
                if self.watching:
                    tell({"row": {"tool": tool, "words": words[:200]}})

            def person(self, words):
                does = words.pop("do")
                if does in ("take", "give") and not self.signing:
                    if does == "take":
                        self.start()
                        self.hand("you")
                        # The call under way ends before his first key goes in.
                        with self.hands:
                            pass
                        if self.shown()[0] is None:
                            self.loose = Seat("you")
                            self.seats.append(self.loose)
                            self.ready_tab(self.loose)
                            self.show()
                    else:
                        self.hand("agent")
                elif does == "share":
                    self.share(str(words["site"]))
                elif does == "done":
                    self.done()
                elif does == "cancel":
                    if self.signing:
                        self.leave()
                        tell({"unshared": True})
                elif does == "forget":
                    self.forget(str(words["site"]))
                elif does in ("mouse", "wheel", "key", "text", "open", "back", "answer") and self.driver != "agent":
                    seat, tab = self.shown()
                    if tab:
                        self.act(seat, tab, does, words)

            def act(self, seat, tab, does, words):
                bits = int(words.get("mod", 0)) & 15
                if does == "mouse":
                    self.web.send("Input.dispatchMouseEvent", {
                        "type": {"move": "mouseMoved", "down": "mousePressed", "up": "mouseReleased"}[words["type"]],
                        "x": float(words["x"]), "y": float(words["y"]), "modifiers": bits, "buttons": int(words.get("buttons", 0)),
                        "button": {0: "left", 1: "middle", 2: "right"}.get(words.get("button"), "none"), "clickCount": int(words.get("count", 0))}, tab.session)
                elif does == "wheel":
                    self.web.send("Input.dispatchMouseEvent", {"type": "mouseWheel", "x": float(words["x"]), "y": float(words["y"]), "modifiers": bits,
                                                               "deltaX": float(words["dx"]), "deltaY": float(words["dy"])}, tab.session)
                elif does == "key":
                    text = str(words.get("text", ""))
                    self.web.send("Input.dispatchKeyEvent", {
                        "type": "keyUp" if words["type"] == "up" else "keyDown" if text else "rawKeyDown", "key": str(words["key"]), "code": str(words["code"]),
                        "windowsVirtualKeyCode": int(words.get("vk", 0)), "modifiers": bits, "commands": [str(c) for c in words.get("commands", [])],
                        **({"text": text} if text and words["type"] != "up" else {})}, tab.session)
                elif does == "text":
                    self.web.send("Input.insertText", {"text": str(words["text"])[:100000]}, tab.session)
                elif does == "open":
                    url = str(words["url"]).strip()
                    if "://" not in url:
                        url = ("http://" if is_local("http://" + url) else "https://") + url
                    if not origin_of(url):
                        raise Refused("only http and https addresses open here")
                    self.go(tab, url)
                elif does == "back":
                    past = self.web.ask("Page.getNavigationHistory", session=tab.session)
                    if past["currentIndex"] > 0:
                        self.web.ask("Page.navigateToHistoryEntry", {"entryId": past["entries"][past["currentIndex"] - 1]["id"]}, tab.session)
                elif does == "answer" and self.asked is tab:
                    self.asked = None
                    self.web.ask("Page.handleJavaScriptDialog", {"accept": bool(words.get("yes")), "promptText": str(words.get("text", ""))}, tab.session)

            def watch(self, more):
                self.watching = max(0, self.watching + more)
                if self.watching == 0:
                    if self.signing:
                        self.leave()
                    elif self.driver == "you":
                        self.hand("agent")
                else:
                    with self.lock:
                        before, self.cast = self.cast, None
                    if before:
                        quietly(self.web.ask, "Page.stopScreencast", {}, before.session)
                self.show()
                self.state()

            def listen(self, way):
                "What rv on the Mac says, one line each; nobody else can write here."
                todo = queue.Queue()
                def work():
                    while True:
                        words = todo.get()
                        try:
                            if words["do"] in ("hello", "bye"):
                                self.watch(1 if words["do"] == "hello" else -1)
                            else:
                                self.person(words)
                        except Refused as wrong:
                            tell({"error": str(wrong)})
                        except (KeyError, ValueError, TypeError, OSError):
                            tell({"error": "rv's browser did not understand that"})
                threading.Thread(target=work, daemon=True).start()
                for line in sys.stdin:
                    words = quietly(json.loads, line)
                    if not isinstance(words, dict) or "do" not in words:
                        continue
                    if words["do"] == "seen":
                        tab = self.cast
                        if tab and self.web:
                            quietly(self.web.send, "Page.screencastFrameAck", {"sessionId": words.get("n", 0)}, tab.session)
                    elif words["do"] == "way":
                        way.add(str(words["id"]), str(words["url"]))
                    elif words["do"] == "unway":
                        way.drop(str(words["id"]))
                    else:
                        todo.put(words)
                # rv let go: the box is stopping.
                if self.web:
                    self.web.stop()
                os._exit(0)

            # -- the agents' side: one MCP server per connection

            def welcome(self):
                if os.path.lexists(AGENT_SOCKET):
                    os.unlink(AGENT_SOCKET)
                listener = socket.socket(socket.AF_UNIX)
                listener.bind(AGENT_SOCKET)
                os.chmod(AGENT_SOCKET, 0o666)
                listener.listen(16)
                def loop():
                    while True:
                        client, _ = listener.accept()
                        threading.Thread(target=self.serve, args=(client,), daemon=True).start()
                threading.Thread(target=loop, daemon=True).start()

            def serve(self, client):
                lines = client.makefile("r", encoding="utf-8", errors="replace")
                name = re.sub(r"[^a-z0-9-]", "", lines.readline(64).strip().lower())[:24] or "agent"
                with self.lock:
                    seat, self.loose = self.loose or Seat(name), None
                    seat.name = name
                    if seat not in self.seats:
                        self.seats.append(seat)
                try:
                    for line in lines:
                        asked = quietly(json.loads, line)
                        if isinstance(asked, dict) and "id" in asked and "method" in asked:
                            answer = self.answer(seat, asked["method"], asked.get("params") or {})
                            client.sendall((json.dumps(dict(answer, jsonrpc="2.0", id=asked["id"])) + "\n").encode())
                except OSError:
                    pass
                finally:
                    client.close()
                    with self.lock:
                        self.seats.remove(seat)
                        if self.active is seat:
                            self.active = next((s for s in self.seats[::-1] if s.tab), None)
                    for tab in list(seat.tabs):
                        quietly(self.web.ask, "Target.closeTarget", {"targetId": tab.target})
                    self.show()

            def answer(self, seat, method, words):
                if method == "initialize":
                    signed = ", ".join(sorted(self.logins))
                    return {"result": {
                        "protocolVersion": words.get("protocolVersion", "2025-06-18"), "capabilities": {"tools": {}},
                        "serverInfo": {"name": "browser", "version": "1"},
                        "instructions": "This box's own browser, on its own screen. Use it to look at and test web pages you build, on localhost, "
                            "and to read the web. " + ("The person signed it in to: %s. " % signed if signed else "")
                            + "The project's own Playwright or Puppeteer Chromium runs here too: `npx playwright install chromium`, without "
                            "--with-deps (nothing is missing, and there is no root). If a site needs a login, ask the person to run `rv browser share <site>` on their Mac; never ask for a password."}}
                if method == "ping":
                    return {"result": {}}
                if method == "tools/list":
                    return {"result": {"tools": [described(t) for t in TOOLS]}}
                if method == "tools/call":
                    try:
                        given = words.get("arguments") or {}
                        return {"result": self.use(seat, str(words.get("name")), given if isinstance(given, dict) else {})}
                    except Refused as wrong:
                        return {"result": dict(told(str(wrong)), isError=True)}
                    except (KeyError, ValueError, TypeError, OSError, AttributeError) as wrong:
                        return {"result": dict(told("the browser could not do that (%s)" % type(wrong).__name__), isError=True)}
                return {"error": {"code": -32601, "message": "no such method"}}

        def for_other_programs(walled):
            "Playwright and Chrome DevTools servers look for Chrome here; they get their own copy, with none of the logins."
            path = ROOT + "/opt/google/chrome/chrome"
            if os.path.lexists(path):
                return
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w") as f:
                f.write("#!/bin/sh\n# Set by rv: this box's Chromium, always without a window.\nexec %s/bin/chromium --headless%s "
                        "--disable-dev-shm-usage --proxy-server=http://127.0.0.1:%d \"$@\"\n" % (MOUNT, "" if walled else " --no-sandbox", PORT))
            os.chmod(path, 0o755)

        def for_downloaded_browsers():
            "A Chromium the project's own Playwright or Puppeteer downloads finds its libraries and fonts here; no agent can install them."
            known = subprocess.run(["/sbin/ldconfig", "-p"], stdout=subprocess.PIPE, timeout=20, check=True).stdout.decode()
            known = {line.split()[0] for line in known.splitlines() if "=>" in line}
            folder = "/usr/local/lib/rv-browser"
            os.makedirs(folder, exist_ok=True)
            # Only what the box lacks: every program looks here.
            for name in set(os.listdir(MOUNT + "/lib")) - known:
                os.symlink(MOUNT + "/lib/" + name, folder + "/" + name)
            with open("/etc/ld.so.conf.d/rv-browser.conf", "w") as f:
                f.write(folder + "\n")
            subprocess.run(["/sbin/ldconfig"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20, check=True)
            if not os.path.lexists("/etc/fonts/fonts.conf"):
                os.makedirs("/etc/fonts", exist_ok=True)
                os.symlink(MOUNT + "/fonts.conf", "/etc/fonts/fonts.conf")

        os.makedirs(HOME, exist_ok=True)
        os.chmod(HOME, 0o755)
        way = Way()
        for number, url in enumerate(setup.get("ways", [])):
            way.add("start%d" % number, url)
        way.serve()
        service = Service()
        for_other_programs(service.walled)
        if not ROOT:
            try:
                for_downloaded_browsers()
            except (OSError, subprocess.SubprocessError):
                pass  # rv's own browser has its own copy of all this.
        service.welcome()
        threading.Thread(target=service.look_after, daemon=True).start()
        tell({"ready": True, "walled": service.walled})
        service.listen(way)
        """#
}
