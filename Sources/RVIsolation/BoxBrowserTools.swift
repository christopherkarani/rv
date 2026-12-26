extension BoxBrowser {
    /// The second part of ``service``: tabs, and everything an agent may do.
    static let tools = #"""
        # ---- tabs: each agent has its own, popups join the tab that opened them

        class Tab:
            def __init__(self, target, session, address):
                self.target, self.session, self.address, self.title = target, session, address, ""
                self.frame, self.contexts, self.said = target, {}, []
                self.loading, self.ready, self.notes = threading.Event(), threading.Event(), []
                self.loading.set()

        class Seat:
            "Whoever drives: one agent, or the person signing in."
            def __init__(self, name, context=None):
                self.name, self.context, self.tabs = name, context, []
                self.width, self.height = 1280, 800
                self.origins = set()

            @property
            def tab(self):
                return self.tabs[-1] if self.tabs else None

        TOOLS = {
            "open": ("Open a page in this box's own browser, on its own screen. Use it to look at and test the site you are building: "
                     "url takes http://localhost:3000/pricing, or just /pricing for the site already open.",
                     {"url": ("string", "An address, or a path on the site already open."),
                      "width": ("integer", "Page width in pixels, 390 for a phone."), "height": ("integer", "Page height in pixels.")}, ["url"]),
            "read": ("The page as text: every heading, link, button and field, each with a ref for click and type.", {}, []),
            "screenshot": ("A picture of the page as it looks now.",
                           {"full_page": ("boolean", "The whole page, not only what fits the screen."),
                            "save": ("boolean", "Also keep it as a PNG file in the box, and say where.")}, []),
            "click": ("Click something on the page.",
                      {"ref": ("integer", "The ref read gave it."), "x": ("number", "Or a place on the screenshot."), "y": ("number", "")}, []),
            "type": ("Type into a field, in place of what it holds. For a dropdown, the choice's words.",
                     {"ref": ("integer", "The field's ref from read."), "text": ("string", "What to type."),
                      "enter": ("boolean", "Press Enter afterwards.")}, ["ref", "text"]),
            "press": ("Press one key: Enter, Escape, Tab, ArrowDown, a letter, or with Control+ or Shift+ before it.",
                      {"key": ("string", "The key.")}, ["key"]),
            "scroll": ("Scroll the page.", {"down": ("integer", "Pixels down; less than 0 goes up.")}, ["down"]),
            "resize": ("Change the page's size, to check it on a phone or a wide screen.",
                       {"width": ("integer", "Pixels."), "height": ("integer", "Pixels.")}, ["width"]),
            "back": ("Go back one page.", {}, []),
            "console": ("What the page wrote to its console, its errors and its failed requests. Only on localhost.", {}, []),
            "run_script": ("Run JavaScript in the page and get its value. Only on localhost.",
                           {"script": ("string", "An expression, or statements in an async function that return a value.")}, ["script"]),
        }

        KEYS = {"Enter": (13, "\r"), "Tab": (9, ""), "Escape": (27, ""), "Backspace": (8, ""), "Delete": (46, ""), "ArrowUp": (38, ""),
                "ArrowDown": (40, ""), "ArrowLeft": (37, ""), "ArrowRight": (39, ""), "Home": (36, ""), "End": (35, ""),
                "PageUp": (33, ""), "PageDown": (34, ""), "Space": (32, " ")}
        QUIET_ROLES = {"none", "generic", "InlineTextBox", "LineBreak", "ignored", "StaticText", "paragraph", "RootWebArea",
                       "LabelText", "MenuListPopup"}
        LOCAL_ONLY = "%s works only on this box's own pages (localhost). Here use open, read, click, type and screenshot."

        def described(tool):
            words, fields, needed = TOOLS[tool]
            return {"name": tool, "description": words, "inputSchema": {
                "type": "object", "required": needed,
                "properties": {name: ({"type": kind, "description": about} if about else {"type": kind}) for name, (kind, about) in fields.items()}}}

        def told(text):
            return {"content": [{"type": "text", "text": text}]}

        class Tools:
            "What an agent may do. No cookies, no storage, no debugger, whatever it asks."

            def do_open(self, seat, url, width=None, height=None):
                here = seat.tab.address if seat.tab else ""
                if url.startswith("/") and not url.startswith("//"):
                    if not origin_of(here):
                        raise Refused("no page is open yet; give the whole address, such as http://localhost:3000" + url)
                    url = origin_of(here) + url
                elif re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:(?!\d)", url) is None:
                    url = ("http://" if is_local("http://" + url) else "https://") + url
                if url != "about:blank" and not origin_of(url):
                    raise Refused("this browser opens http and https addresses only")
                if width:
                    self.size(seat, width, height or seat.height)
                tab = self.ready_tab(seat)
                self.go(tab, url)
                said = self.where(tab)
                self.row("open", self.short(tab.address) + (" at %d wide" % seat.width if width else ""))
                return told(said)

            def do_back(self, seat):
                tab = self.open_tab(seat)
                past = self.web.ask("Page.getNavigationHistory", session=tab.session)
                if past["currentIndex"] < 1:
                    raise Refused("there is no page to go back to")
                tab.loading.clear()
                self.web.ask("Page.navigateToHistoryEntry", {"entryId": past["entries"][past["currentIndex"] - 1]["id"]}, tab.session)
                self.settle(tab)
                self.row("back", self.short(tab.address))
                return told(self.where(tab))

            def do_read(self, seat):
                tab = self.open_tab(seat)
                lines = []
                for frame in self.frames(tab):
                    nodes = quietly(self.web.ask, "Accessibility.getFullAXTree", {"frameId": frame}, tab.session)
                    if nodes:
                        self.outline(nodes["nodes"], lines)
                text = "\n".join(lines) or "(the page is empty)"
                self.row("read", self.short(tab.address))
                return told(self.where(tab) + "\n\n" + (text if len(text) <= 60000 else text[:60000] + "\n(cut here: the page goes on)"))

            def do_screenshot(self, seat, full_page=False, save=False):
                tab = self.open_tab(seat)
                words = {}
                if full_page:
                    size = self.web.ask("Page.getLayoutMetrics", session=tab.session)["cssContentSize"]
                    words.update(captureBeyondViewport=True, clip={
                        "x": 0, "y": 0, "width": size["width"], "height": min(size["height"], 8000), "scale": 1})
                def take(**kind):
                    return self.web.ask("Page.captureScreenshot", dict(words, **kind), tab.session)["data"]
                picture = take(format="jpeg", quality=80)
                kept = "\nCopy it into the project to keep it after the box closes. Saved as " + self.keep_picture(take(format="png")) if save else ""
                self.row("screenshot", self.short(tab.address))
                return {"content": [{"type": "text", "text": self.where(tab) + kept}, {"type": "image", "data": picture, "mimeType": "image/jpeg"}]}

            def keep_picture(self, data):
                "Root writes only in rv's own folder, under rv's own name; the agent copies it from there."
                folder = HOME + "/pictures"
                os.makedirs(folder, mode=0o755, exist_ok=True)
                self.pictures += 1
                path = "%s/%d.png" % (folder, self.pictures)
                with open(path, "wb") as f:
                    f.write(base64.b64decode(data))
                quietly(os.unlink, "%s/%d.png" % (folder, self.pictures - 50))
                return path

            def do_click(self, seat, ref=None, x=None, y=None):
                tab = self.open_tab(seat)
                if ref is not None:
                    x, y = self.place(tab, ref)
                elif x is None or y is None:
                    raise Refused("click needs a ref from read, or x and y")
                before = seat.tab
                if self.watching:
                    tell({"point": [x, y]})
                self.mouse(tab, x, y)
                self.settle(tab, brief=True)
                self.row("click", self.short(tab.address))
                return told(("It opened a new tab. " if seat.tab is not before and seat.tab else "") + self.where(seat.tab or tab))

            def do_type(self, seat, ref, text, enter=False):
                tab = self.open_tab(seat)
                thing = self.thing(tab, ref)
                chosen = self.web.ask("Runtime.callFunctionOn", {"objectId": thing, "returnByValue": True, "arguments": [{"value": text}],
                    "functionDeclaration": """function (words) {
                        if (this instanceof HTMLSelectElement) {
                            const found = [...this.options].find(o => o.label.trim() === words.trim() || o.value === words);
                            if (!found) return 'choices: ' + [...this.options].map(o => o.label).join(', ');
                            this.value = found.value;
                            this.dispatchEvent(new Event('input', {bubbles: true}));
                            this.dispatchEvent(new Event('change', {bubbles: true}));
                            return 'chosen';
                        }
                        this.focus();
                        if (this.select) this.select();
                        else if (this.isContentEditable) getSelection().selectAllChildren(this);
                        else return 'not a field';
                        return 'type';
                    }"""}, tab.session)["result"].get("value", "")
                if chosen.startswith("choices"):
                    raise Refused("no such choice; " + chosen)
                if chosen == "not a field":
                    raise Refused("ref %s is not a field; read gives the fields' refs" % ref)
                if chosen == "type":
                    if text:
                        self.web.ask("Input.insertText", {"text": text}, tab.session)
                    else:
                        self.key(tab, "Backspace")
                if enter:
                    self.key(tab, "Enter")
                self.settle(tab, brief=True)
                self.row("type", self.short(tab.address))
                return told(self.where(seat.tab or tab))

            def do_press(self, seat, key):
                tab = self.open_tab(seat)
                self.key(tab, key)
                self.settle(tab, brief=True)
                self.row("press", key)
                return told(self.where(seat.tab or tab))

            def do_scroll(self, seat, down):
                tab = self.open_tab(seat)
                self.web.ask("Input.dispatchMouseEvent", {"type": "mouseWheel", "x": seat.width / 2, "y": seat.height / 2,
                                                          "deltaX": 0, "deltaY": down}, tab.session)
                time.sleep(0.2)
                self.row("scroll", self.short(tab.address))
                return told(self.where(tab))

            def do_resize(self, seat, width, height=None):
                self.size(seat, width, height or seat.height)
                self.row("resize", "%d by %d" % (seat.width, seat.height))
                return told("The page is now %d by %d." % (seat.width, seat.height))

            def do_console(self, seat):
                tab = self.open_tab(seat)
                if not is_local(tab.address):
                    raise Refused(LOCAL_ONLY % "console")
                lines = list(tab.said)
                self.row("console", self.short(tab.address))
                return told("\n".join(lines) or "Nothing: no messages, no errors, no failed requests.")

            def do_run_script(self, seat, script):
                tab = self.open_tab(seat)
                # The script goes into the page's own local world by its unique name:
                # if the page moves to another site first, that world is gone.
                world = next((c["uniqueId"] for c in tab.contexts.values()
                              if c.get("auxData", {}).get("isDefault") and c["auxData"].get("frameId") == tab.frame and is_local(c["origin"])), None)
                if world is None:
                    raise Refused(LOCAL_ONLY % "run_script")
                def run(words):
                    return self.web.ask("Runtime.evaluate", {"expression": words, "uniqueContextId": world, "awaitPromise": True,
                                                             "returnByValue": True, "userGesture": True, "timeout": 20000}, tab.session)
                found = run(script)
                if "SyntaxError" in found.get("exceptionDetails", {}).get("exception", {}).get("className", ""):
                    found = run("(async () => {\n%s\n})()" % script)
                self.settle(tab, brief=True)
                self.row("run_script", self.short(tab.address))
                if "exceptionDetails" in found:
                    wrong = found["exceptionDetails"]
                    raise Refused(wrong.get("exception", {}).get("description") or wrong.get("text", "the script failed"))
                value = found["result"].get("value", found["result"].get("description"))
                return told((value if isinstance(value, str) else json.dumps(value, indent=1))[:60000])

            # -- what the tools are made of

            def open_tab(self, seat):
                if seat.tab is None:
                    raise Refused("no page is open; use open first")
                seat.tab.ready.wait(10)
                return seat.tab

            def ready_tab(self, seat):
                if seat.tab is None:
                    words = {"url": "about:blank"}
                    if seat.context:
                        words["browserContextId"] = seat.context
                    with self.lock:
                        self.expected = seat
                    target = self.web.ask("Target.createTarget", words)["targetId"]
                    until = time.time() + 10
                    while time.time() < until and not any(t.target == target for t in seat.tabs):
                        time.sleep(0.01)
                    if seat.tab is None or not seat.tab.ready.wait(10):
                        raise Refused("the browser did not open a tab")
                return seat.tab

            def go(self, tab, url):
                tab.loading.clear()
                tab.said.clear()
                answer = self.web.ask("Page.navigate", {"url": url}, tab.session, timeout=60)
                if answer.get("errorText") and answer["errorText"] != "net::ERR_ABORTED":
                    tab.loading.set()
                    raise Refused("%s did not open: %s" % (url, answer["errorText"].replace("net::", "")))
                if "loaderId" not in answer:
                    tab.loading.set()
                self.settle(tab)

            def settle(self, tab, brief=False):
                "Waits for the page to load; after a click, only if it starts to."
                if brief:
                    time.sleep(0.25)
                if not tab.loading.wait(timeout=15):
                    tab.notes.append("It is still loading.")
                time.sleep(0.1)

            def where(self, tab):
                found = quietly(self.web.ask, "Target.getTargetInfo", {"targetId": tab.target})
                if found:
                    tab.title = found["targetInfo"]["title"]
                notes, tab.notes = tab.notes, []
                return " ".join([tab.address + (" · " + tab.title if tab.title and tab.title not in tab.address else "")] + notes)

            def short(self, url):
                parts = urllib.parse.urlsplit(url)
                return (parts.path or "/") if is_local(url) else (parts.hostname or url) + (parts.path if parts.path != "/" else "")

            def size(self, seat, width, height):
                seat.width, seat.height = max(200, min(int(width), 3840)), max(200, min(int(height), 2400))
                for tab in list(seat.tabs):
                    self.shape(seat, tab)

            def shape(self, seat, tab):
                self.web.ask("Emulation.setDeviceMetricsOverride", {
                    "width": seat.width, "height": seat.height, "deviceScaleFactor": 1, "mobile": False}, tab.session)

            def frames(self, tab):
                found = []
                def walk(tree):
                    found.append(tree["frame"]["id"])
                    for child in tree.get("childFrames", []):
                        walk(child)
                walk(self.web.ask("Page.getFrameTree", session=tab.session)["frameTree"])
                return found[:20]

            @staticmethod
            def outline(nodes, lines):
                by_id = {n["nodeId"]: n for n in nodes}
                def value(node, name):
                    return str(node.get(name, {}).get("value", "")).strip()
                def walk(node, depth):
                    role, name = value(node, "role"), value(node, "name")
                    facts = {p["name"]: p["value"].get("value") for p in node.get("properties", [])}
                    shown = depth
                    if not node.get("ignored") and (role not in QUIET_ROLES or (role == "StaticText" and name)):
                        words = name if role == "StaticText" else role + (' "%s"' % name if name else "")
                        held = value(node, "value")
                        if held and held != name and not facts.get("protected") and set(held) != {"•"}:
                            words += ' = "%s"' % held[:200]
                        words += "".join(" (%s)" % f for f in ("disabled", "checked", "selected", "expanded", "focused")
                                         if facts.get(f) in (True, "true"))
                        if facts.get("level"):
                            words += " h%s" % facts["level"]
                        if role != "StaticText" and "backendDOMNodeId" in node:
                            words = "[%d] %s" % (node["backendDOMNodeId"], words)
                        lines.append("  " * min(depth, 12) + words)
                        shown += 1
                    children = [by_id[c] for c in node.get("childIds", []) if c in by_id]
                    if role in ("button", "link", "heading") and name:
                        children = [c for c in children if value(c, "role") != "StaticText"]
                    for child in children:
                        walk(child, shown)
                for node in nodes:
                    if node.get("parentId") not in by_id:
                        walk(node, 0)

            def thing(self, tab, ref):
                try:
                    return self.web.ask("DOM.resolveNode", {"backendNodeId": int(ref)}, tab.session)["object"]["objectId"]
                except Refused:
                    raise Refused("nothing on the page has ref %s now; read gives fresh refs" % ref) from None

            def place(self, tab, ref):
                node = {"backendNodeId": int(ref)}
                self.thing(tab, ref)
                quietly(self.web.ask, "DOM.scrollIntoViewIfNeeded", node, tab.session)
                found = quietly(self.web.ask, "DOM.getContentQuads", node, tab.session)
                if not found or not found.get("quads"):
                    raise Refused("ref %s is not visible on the page" % ref)
                quad = found["quads"][0]
                return sum(quad[0::2]) / 4, sum(quad[1::2]) / 4

            def mouse(self, tab, x, y, count=1):
                for kind in ("mouseMoved", "mousePressed", "mouseReleased"):
                    words = {"type": kind, "x": x, "y": y}
                    if kind != "mouseMoved":
                        words.update(button="left", clickCount=count)
                    # A click that opens a tab may never be answered: its page is behind now.
                    try:
                        self.web.ask("Input.dispatchMouseEvent", words, tab.session, timeout=2)
                    except Refused:
                        pass

            def key(self, tab, key):
                *held, key = key.split("+") if key != "+" else ["+"]
                bits = sum({"Alt": 1, "Control": 2, "Ctrl": 2, "Meta": 4, "Shift": 8}.get(h, 0) for h in held)
                if key in KEYS:
                    code, text = KEYS[key]
                elif len(key) == 1:
                    code, text = ord(key.upper()), key
                else:
                    raise Refused("no key is called " + key)
                words = {"key": " " if key == "Space" else key, "windowsVirtualKeyCode": code, "modifiers": bits,
                         "code": key if key in KEYS else "Key" + key.upper() if key.isalpha() else ""}
                down = dict(words, type="keyDown" if text and not bits & 7 else "rawKeyDown")
                if text and not bits & 7:
                    down["text"] = text
                self.web.ask("Input.dispatchKeyEvent", down, tab.session)
                self.web.ask("Input.dispatchKeyEvent", dict(words, type="keyUp"), tab.session)
        """#
}
