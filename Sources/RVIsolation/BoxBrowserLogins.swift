extension BoxBrowser {
    /// The third part of ``service``: what one website keeps to stay signed in,
    /// read from a sign-in and put back at the next start.
    static let logins = #"""
        # ---- website logins: what one site keeps, and nothing else

        DUMP = r"""(async () => {
            const pack = v => v instanceof Date ? {rv: 'date', v: v.getTime()}
                : v instanceof ArrayBuffer ? {rv: 'buffer', v: [...new Uint8Array(v)]}
                : ArrayBuffer.isView(v) ? {rv: 'bytes', v: [...new Uint8Array(v.buffer, v.byteOffset, v.byteLength)]}
                : Array.isArray(v) ? v.map(pack)
                : v && typeof v === 'object' ? (Object.getPrototypeOf(v) === Object.prototype
                    ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, pack(x)])) : (() => { throw 0 })())
                : v;
            const wait = r => new Promise((yes, no) => { r.onsuccess = () => yes(r.result); r.onerror = () => no(r.error) });
            const bases = [];
            for (const {name, version} of await indexedDB.databases()) {
                const base = await wait(indexedDB.open(name)), stores = [];
                for (const id of base.objectStoreNames) {
                    const store = base.transaction(id).objectStore(id), rows = [];
                    const [keys, values] = await Promise.all([wait(store.getAllKeys()), wait(store.getAll())]);
                    keys.forEach((k, i) => { try { rows.push([pack(k), pack(values[i])]) } catch {} });
                    stores.push({id, keyPath: store.keyPath, auto: store.autoIncrement, rows,
                        indexes: [...store.indexNames].map(n => store.index(n)).map(x => [x.name, x.keyPath, x.unique, x.multiEntry])});
                }
                base.close();
                bases.push({name, version, stores});
            }
            return JSON.stringify({local: {...localStorage}, bases});
        })()"""

        FILL = r"""(async held => {
            const open = v => Array.isArray(v) ? v.map(open) : v && typeof v === 'object'
                ? v.rv === 'date' ? new Date(v.v) : v.rv === 'buffer' ? new Uint8Array(v.v).buffer : v.rv === 'bytes' ? new Uint8Array(v.v)
                : Object.fromEntries(Object.entries(v).map(([k, x]) => [k, open(x)])) : v;
            for (const [k, v] of Object.entries(held.local || {})) localStorage.setItem(k, v);
            for (const base of held.bases || []) await new Promise(done => {
                const asked = indexedDB.open(base.name, base.version);
                asked.onupgradeneeded = () => { for (const s of base.stores) {
                    const store = asked.result.createObjectStore(s.id, {keyPath: s.keyPath, autoIncrement: s.auto});
                    for (const [n, p, unique, multiEntry] of s.indexes) store.createIndex(n, p, {unique, multiEntry});
                } };
                asked.onerror = done;
                asked.onsuccess = () => {
                    const all = asked.result, ids = base.stores.map(s => s.id);
                    if (!ids.length) { all.close(); return done() }
                    const work = all.transaction(ids, 'readwrite');
                    work.oncomplete = work.onabort = () => { all.close(); done() };
                    for (const s of base.stores) for (const [k, v] of s.rows)
                        s.keyPath === null ? work.objectStore(s.id).put(open(v), open(k)) : work.objectStore(s.id).put(open(v));
                };
            });
        })"""

        YEAR = 86400 * 365
        MOST = 4 * 1024 * 1024

        class Logins:
            def kept(self, site, cookies, storage):
                "What `site` alone needs to stay signed in, from everything there is."
                fields = ("name", "value", "domain", "path", "secure", "httpOnly", "sameSite", "expires", "priority", "partitionKey")
                mine = {}
                for cookie in sorted(cookies, key=lambda c: wider(c, site)):
                    if goes_to(cookie, site):
                        one = {k: cookie[k] for k in fields if k in cookie}
                        # Set for the whole company; here it goes to this site alone.
                        if wider(cookie, site):
                            one["domain"] = "." + site
                        mine[(one["domain"], one["path"], one["name"], json.dumps(one.get("partitionKey")))] = one
                login = {"cookies": [mine[k] for k in sorted(mine)], "storage": storage}
                if len(json.dumps(login)) > MOST:
                    login["storage"] = {o: {"local": s["local"], "bases": []} for o, s in storage.items()}
                if len(json.dumps(login)) > MOST:
                    raise Refused("that site keeps more in the browser than rv can hold")
                return login

            def put_cookies(self, cookies):
                words = []
                for cookie in cookies:
                    one = dict(cookie)
                    # A cookie for one visit only would go with the box; keep it like the rest.
                    if one.get("expires", -1) <= 0:
                        one["expires"] = time.time() + YEAR
                    if not one["domain"].startswith("."):
                        one["url"] = ("https://" if one.get("secure") else "http://") + one.pop("domain") + one["path"]
                    words.append(one)
                if words:
                    self.web.ask("Storage.setCookies", {"cookies": words})

            def cookies(self, context=None):
                return self.web.ask("Storage.getCookies", {"browserContextId": context} if context else {})["cookies"]

            def at_origin(self, context, origin, script):
                "Runs rv's own script on an empty page at `origin`; the site itself is not asked."
                self.helper = seat = Seat("rv", context)
                tab = self.ready_tab(seat)
                try:
                    self.web.ask("Network.enable", session=tab.session)
                    self.web.ask("Network.setBypassServiceWorker", {"bypass": True}, tab.session)
                    self.web.ask("Fetch.enable", {"patterns": [{"urlPattern": "*"}]}, tab.session)
                    self.go(tab, origin + "/")
                    if origin_of(tab.address) != origin:
                        raise Refused("could not open " + origin)
                    found = self.web.ask("Runtime.evaluate", {"expression": script, "awaitPromise": True, "returnByValue": True}, tab.session)
                    return found["result"].get("value")
                finally:
                    self.helper = None
                    quietly(self.web.ask, "Target.closeTarget", {"targetId": tab.target})

            def put_back(self, login):
                self.put_cookies(login["cookies"])
                for origin, held in login["storage"].items():
                    if held["local"] or held["bases"]:
                        quietly(self.at_origin, None, origin, "%s(%s)" % (FILL, json.dumps(held)))

            def share(self, site):
                site = site.lower().rstrip(".")
                if is_local("http://" + site):
                    raise Refused("localhost is the box's own; take over in rv browser and sign in there")
                if re.fullmatch(r"(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*[a-z0-9]", site) is None:
                    raise Refused("%s is not a website's name, such as staging.shop.com" % site)
                if not self.walled:
                    raise Refused("Chromium's own sandbox can't start in this box, so rv won't keep a login in it")
                if self.signing:
                    raise Refused("a sign-in to %s is still open" % self.signing[0])
                with self.hands:
                    self.start()
                # A place of its own for the sign-in: whatever other sites leave
                # there (Google, a company login page) goes with it.
                seat = Seat("you", self.web.ask("Target.createBrowserContext")["browserContextId"])
                self.signing = (site, seat)
                self.hand("signin")
                try:
                    self.go(self.ready_tab(seat), "https://" + site + "/")
                except Refused:
                    self.leave()
                    raise
                self.show()

            def done(self):
                if not self.signing:
                    return
                site, seat = self.signing
                origins = sorted(o for o in seat.origins if o.startswith("https://") and of_site(host_of(o), site))
                storage = {}
                for origin in origins:
                    held = quietly(self.at_origin, seat.context, origin, DUMP)
                    if held:
                        storage[origin] = json.loads(held)
                login = self.kept(site, self.cookies(seat.context), storage)
                if not login["cookies"] and not any(s["local"] or s["bases"] for s in storage.values()):
                    return tell({"unsigned": site})
                with self.keeping:
                    self.wipe(site)
                    self.put_back(login)
                    self.logins[site] = login
                    tell({"keep": {"site": site, "login": json.dumps(login)}})
                self.leave()
                for other in list(self.seats):
                    for tab in other.tabs:
                        if of_site(host_of(tab.address), site):
                            quietly(self.web.ask, "Page.reload", {}, tab.session)
                tell({"shared": site})

            def leave(self):
                "Ends the sign-in and drops everything it touched."
                signing, self.signing = self.signing, None
                if signing:
                    quietly(self.web.ask, "Target.disposeBrowserContext", {"browserContextId": signing[1].context})
                    self.hand("agent")

            def forget(self, site):
                with self.keeping:
                    self.logins.pop(site, None)
                    if self.web:
                        self.wipe(site)
                        for seat in list(self.seats):
                            for tab in seat.tabs:
                                if of_site(host_of(tab.address), site):
                                    quietly(self.go, tab, "about:blank")
                tell({"keep": {"site": site, "login": None}})
                tell({"forgot": site})

            def wipe(self, site):
                others = [s for s in self.logins if s != site]
                for cookie in self.cookies():
                    if goes_to(cookie, site) and not any(goes_to(cookie, o) for o in others):
                        self.web.ask("Storage.setCookies", {"cookies": [self.gone(cookie)]})
                for origin in {"https://" + site} | {o for o in self.visited if of_site(host_of(o), site)}:
                    quietly(self.web.ask, "Storage.clearDataForOrigin", {"origin": origin, "storageTypes": "all"})

            @staticmethod
            def gone(cookie):
                one = {k: cookie[k] for k in ("name", "path", "secure", "httpOnly", "sameSite", "partitionKey") if k in cookie}
                one.update(value="", expires=1)
                if cookie["domain"].startswith("."):
                    one["domain"] = cookie["domain"]
                else:
                    one["url"] = ("https://" if cookie.get("secure") else "http://") + cookie["domain"] + cookie["path"]
                return one

            def look_after(self):
                "Sites renew their logins as they are used; keeps what they renew."
                turn = 0
                while True:
                    time.sleep(2)
                    turn += 1
                    with self.keeping:
                        if self.logins and self.web and not self.signing:
                            quietly(self.renew, turn % 5 == 0)

            def renew(self, deep):
                now = self.cookies()
                for site, login in list(self.logins.items()):
                    storage = dict(login["storage"])
                    for tab in [t for s in self.seats for t in s.tabs] if deep else []:
                        origin = origin_of(tab.address)
                        if origin.startswith("https://") and of_site(host_of(origin), site) and tab.loading.is_set():
                            world = self.web.ask("Page.createIsolatedWorld", {"frameId": tab.frame, "worldName": "rv"}, tab.session)
                            held = self.web.ask("Runtime.evaluate", {"expression": DUMP, "contextId": world["executionContextId"],
                                                                     "awaitPromise": True, "returnByValue": True}, tab.session)
                            if held["result"].get("value") and origin_of(tab.address) == origin:
                                storage[origin] = json.loads(held["result"]["value"])
                    fresh = self.kept(site, now, storage)
                    loose = [c for c in now if goes_to(c, site) and wider(c, site)]
                    if loose:
                        self.web.ask("Storage.setCookies", {"cookies": [self.gone(c) for c in loose]})
                        self.put_cookies(fresh["cookies"])
                    if fresh != login:
                        self.logins[site] = fresh
                        tell({"keep": {"site": site, "login": json.dumps(fresh)}})
        """#
}
