extension BoxBrowserPage {
    /// The page's program. It asks for the screen as a stream of JSON lines
    /// and posts what the person does, in order, one post at a time.
    static let script = #"""
        const $ = id => document.getElementById(id);
        const screen = $('screen'), pen = screen.getContext('2d'), keys = $('keys');
        let session = sessionStorage.rv || '', now = {driver: 'agent'}, size = [1, 1], over = false, note = '', wrong = false, drawn = Promise.resolve();

        // What the person does, sent in order; moves in between are dropped.
        let waiting = [], sending = false;
        const say = message => {
            const last = waiting[waiting.length - 1];
            if (message.do === 'mouse' && message.type === 'move' && last && last.do === 'mouse' && last.type === 'move') waiting.pop();
            waiting.push(message);
            send();
        };
        const send = async () => {
            if (sending) return;
            sending = true;
            while (waiting.length && !over) {
                const body = JSON.stringify(waiting.splice(0, 200));
                try { await fetch('/say', {method: 'POST', headers: {'X-Rv-Session': session}, body}); } catch { break; }
            }
            sending = false;
        };

        const agent = () => now.agent || 'the agent';
        const paint = () => {
            const mine = now.driver !== 'agent', signin = now.driver === 'signin';
            document.body.classList.toggle('drive', mine);
            $('who').textContent = over ? 'closed' : mine ? 'you are driving' : now.agent ? now.agent + ' is driving' : 'nobody is driving';
            $('who').className = mine && !over ? 'you' : '';
            $('drive').hidden = over;
            $('drive').textContent = signin ? 'Done' : mine ? 'Give back' : 'Take over';
            $('cancel').hidden = over || !signin;
            $('back').hidden = over || !mine;
            $('url').readOnly = !mine || signin || over;
            if (document.activeElement !== $('url')) $('url').value = (now.address || '').replace(/^https?:\/\//, '');
            $('cap').className = wrong ? 'bad' : '';
            $('cap').textContent = note || (signin ? 'Your password goes to the site. rv and the agent don’t keep it.'
                : mine ? agent() + ' is paused and can’t see this until you give it back.' : '');
            $('sites').textContent = (now.sites || []).length ? 'Signed in: ' + now.sites.join(', ') : '';
        };
        const tell = (text, bad = false) => { note = text; wrong = bad; paint(); };

        // What the agent just did, under its screen: `claude opened /pricing`.
        const did = {
            open: 'opened', back: 'went back to', read: 'read', screenshot: 'looked at', click: 'clicked on', type: 'typed on',
            press: 'pressed', scroll: 'scrolled', resize: 'set the page to', console: 'read the console of', run_script: 'ran a script on',
        };
        const hear = {
            state(words) {
                const changed = words.driver !== now.driver || words.address !== now.address;
                now = words;
                if (changed) { note = ''; wrong = false; }
                if (now.driver !== 'agent') { $('cur').hidden = true; if (changed && document.activeElement === document.body) keys.focus(); }
                if (now.driver === 'agent' && $('ask').open) $('ask').close();
                paint();
            },
            frame(picture, all) {
                const image = new Image();
                const draw = () => {
                    if (screen.width !== image.width || screen.height !== image.height) { screen.width = image.width; screen.height = image.height; }
                    pen.drawImage(image, 0, 0);
                    size = [all.w, all.h];
                    fit();
                    $('page').hidden = false; $('empty').hidden = true;
                };
                image.src = 'data:image/jpeg;base64,' + picture;
                // Safari draws nothing from a picture it is still decoding.
                const decoded = image.decode();
                drawn = drawn.then(() => decoded).then(draw).catch(() => {}).then(() => say({do: 'seen', n: all.n}));
            },
            row(words) { tell(agent() + ' ' + (did[words.tool] || 'used ' + words.tool + ' on') + ' ' + words.words); },
            point([x, y]) {
                $('cur').hidden = false;
                $('cur').style.left = 100 * x / size[0] + '%';
                $('cur').style.top = 100 * y / size[1] + '%';
            },
            dialog(words) {
                $('asked').textContent = words.words;
                $('reply').hidden = words.kind !== 'prompt';
                $('reply').value = '';
                if (!$('ask').open) $('ask').showModal();
            },
            error(words) { tell(words, true); },
            unsigned(site) { tell('You are not signed in to ' + site + ' yet. Sign in, then press Done.', true); },
            shared(site) { end('Signed in to ' + site + '. You can close this window.'); },
            unshared() { end('Nothing was shared. You can close this window.'); },
        };
        const end = text => { over = true; tell(text); };
        const fit = () => {
            const room = $('view').getBoundingClientRect(), scale = Math.min(1, (room.width - 32) / size[0], (room.height - 32) / size[1]);
            screen.style.width = size[0] * scale + 'px';
        };
        addEventListener('resize', fit);

        // The person's hands. Off while the agent drives.
        const mine = () => now.driver !== 'agent' && !over;
        // Command is Control to the box's Linux browser.
        const held = e => (e.altKey ? 1 : 0) | (e.ctrlKey || e.metaKey ? 2 : 0) | (e.shiftKey ? 8 : 0);
        const at = e => {
            const box = screen.getBoundingClientRect();
            const inside = (v, most) => Math.round(Math.min(Math.max(v, 0), most - 1));
            return {x: inside((e.clientX - box.left) * size[0] / box.width, size[0]), y: inside((e.clientY - box.top) * size[1] / box.height, size[1])};
        };
        const mouse = type => e => {
            if (!mine()) return;
            if (type === 'down') { e.preventDefault(); keys.focus(); screen.setPointerCapture(e.pointerId); clicks(e); }
            say({do: 'mouse', type, ...at(e), button: type === 'move' ? -1 : e.button, buttons: e.buttons, count: type === 'move' ? 0 : count, mod: held(e)});
        };
        let count = 0, lastDown = 0, lastAt = [0, 0];
        const clicks = e => {
            const near = Math.hypot(e.clientX - lastAt[0], e.clientY - lastAt[1]) < 5;
            count = near && e.timeStamp - lastDown < 500 ? count + 1 : 1;
            lastDown = e.timeStamp; lastAt = [e.clientX, e.clientY];
        };
        screen.addEventListener('pointermove', mouse('move'));
        screen.addEventListener('pointerdown', mouse('down'));
        screen.addEventListener('pointerup', mouse('up'));
        screen.addEventListener('contextmenu', e => { if (mine()) e.preventDefault(); });
        screen.addEventListener('wheel', e => {
            if (!mine()) return;
            e.preventDefault();
            const step = e.deltaMode === 1 ? 16 : 1;
            say({do: 'wheel', ...at(e), dx: e.deltaX * step, dy: e.deltaY * step, mod: held(e)});
        }, {passive: false});

        // Mac editing keys, by the name Chromium gives what they do.
        const edits = {
            'meta+a': 'selectAll', 'meta+z': 'undo', 'meta+shift+z': 'redo',
            'meta+ArrowLeft': 'moveToBeginningOfLine', 'meta+ArrowRight': 'moveToEndOfLine',
            'meta+shift+ArrowLeft': 'moveToBeginningOfLineAndModifySelection', 'meta+shift+ArrowRight': 'moveToEndOfLineAndModifySelection',
            'meta+ArrowUp': 'moveToBeginningOfDocument', 'meta+ArrowDown': 'moveToEndOfDocument', 'meta+Backspace': 'deleteToBeginningOfLine',
            'alt+ArrowLeft': 'moveWordLeft', 'alt+ArrowRight': 'moveWordRight',
            'alt+shift+ArrowLeft': 'moveWordLeftAndModifySelection', 'alt+shift+ArrowRight': 'moveWordRightAndModifySelection',
            'alt+Backspace': 'deleteWordBackward',
        };
        keys.addEventListener('keydown', e => {
            if (!mine() || e.isComposing || e.key === 'Dead' || e.key === 'Process') return;
            // The way out for a keyboard: Escape with Command or Control held.
            if (e.key === 'Escape' && (e.metaKey || e.ctrlKey)) { e.preventDefault(); return $('drive').focus(); }
            const name = (e.metaKey ? 'meta+' : '') + (e.altKey ? 'alt+' : '') + (e.shiftKey ? 'shift+' : '') + (e.key.length === 1 ? e.key.toLowerCase() : e.key);
            const edit = edits[name];
            // Other Command keys are this browser's own; paste arrives as text.
            if ((e.metaKey && !edit) || (e.ctrlKey && e.key.toLowerCase() === 'v')) return;
            e.preventDefault();
            const typed = e.key.length === 1 && !e.ctrlKey && !e.metaKey;
            const text = typed ? e.key : e.key === 'Enter' ? '\r' : '';
            // Option types a character on a Mac keyboard; it is no Alt then.
            say({do: 'key', type: 'down', key: e.key, code: e.code, text, vk: e.keyCode, mod: edit ? 0 : typed ? held(e) & 8 : held(e), commands: edit ? [edit] : []});
        });
        keys.addEventListener('keyup', e => {
            if (mine() && !e.isComposing && !e.metaKey) say({do: 'key', type: 'up', key: e.key, code: e.code, vk: e.keyCode, mod: held(e)});
        });
        const type = text => { if (mine() && text) say({do: 'text', text}); keys.value = ''; };
        keys.addEventListener('compositionend', e => type(e.data));
        keys.addEventListener('paste', e => { e.preventDefault(); type(e.clipboardData.getData('text/plain')); });
        keys.addEventListener('input', e => { if (!e.isComposing && e.inputType === 'insertText') type(e.data); });

        $('drive').onclick = () => {
            say({do: now.driver === 'signin' ? 'done' : now.driver === 'you' ? 'give' : 'take'});
            if (now.driver === 'signin') tell('Keeping the login');
            keys.focus();
        };
        $('cancel').onclick = () => say({do: 'cancel'});
        $('back').onclick = () => { say({do: 'back'}); keys.focus(); };
        $('go').onsubmit = e => { e.preventDefault(); if (mine() && $('url').value.trim()) { say({do: 'open', url: $('url').value.trim()}); keys.focus(); } };
        const answer = yes => { say({do: 'answer', yes, text: $('reply').value}); $('ask').close(); keys.focus(); };
        $('yes').onclick = () => answer(true);
        $('no').onclick = () => answer(false);
        $('ask').addEventListener('cancel', () => answer(false));

        const watch = async () => {
            const key = location.hash.slice(1);
            if (key) {
                history.replaceState(null, '', '/');
                const given = await fetch('/start', {method: 'POST', body: key});
                if (given.ok) session = sessionStorage.rv = await given.text();
            }
            const live = session ? await fetch('/screen', {headers: {'X-Rv-Session': session}}) : null;
            if (!live || !live.ok) return end('This window has been used already. Type rv browser again for a new one.');
            const reader = live.body.pipeThrough(new TextDecoderStream()).getReader();
            let line = '';
            while (true) {
                const {value, done} = await reader.read();
                if (done) break;
                const parts = (line + value).split('\n');
                line = parts.pop();
                for (const part of parts) {
                    const all = JSON.parse(part), kind = Object.keys(all).find(k => k in hear);
                    if (kind) hear[kind](all[kind], all);
                }
            }
        };
        paint();
        watch().catch(() => {}).then(() => { if (!over) end('The box’s browser is no longer connected. Type rv browser to see it again.'); });
        """#
}
