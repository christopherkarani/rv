/// The page of ``BoxBrowserWindow``: the box browser's screen under one bar
/// (https://claude.ai/artifact/XRY74xZsRqgeEgpKReUGsj, 23 Dec 2026). What
/// the box says is shown as text only, never as markup.
enum BoxBrowserPage {
    static func policy(nonce: String) -> String {
        "default-src 'none'; script-src 'nonce-\(nonce)'; style-src 'nonce-\(nonce)'; img-src data:; connect-src 'self'; "
            + "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
    }

    static func html(nonce: String) -> String {
        """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Box browser</title>
        <style nonce="\(nonce)">\(style)</style></head>
        <body>\(markup)
        <script nonce="\(nonce)">\(script)</script></body></html>
        """
    }

    private static let style = """
        :root{color-scheme:dark;--ink:#ededed;--mute:#929292;--line:#262626;--cy:#52a8ff;--am:#f5b041;--rd:#ff6166}
        *{box-sizing:border-box;min-width:0}
        html,body{height:100%;margin:0;background:#0a0a0a;color:var(--ink);font:14px/1.5 Geist,system-ui,sans-serif}
        body{display:flex;flex-direction:column}
        header,footer{display:flex;align-items:center;gap:10px;padding:8px 12px;min-height:49px;border-bottom:1px solid var(--line);color:var(--mute);flex-wrap:wrap}
        footer{border:0;border-top:1px solid var(--line);min-height:41px;color:#bdbdbd}
        header b{color:var(--ink);font-weight:500}
        form{display:flex;gap:6px;flex:0 1 520px}
        input{font:13px "Geist Mono",ui-monospace,monospace;background:#161616;color:#cfcfcf;border:1px solid transparent;border-radius:6px;padding:5px 10px;width:100%}
        input:not([readonly]){border-color:#444;color:#fff}
        #who{margin-left:auto}.you{color:var(--am)}.bad{color:var(--rd)}
        button{background:#ededed;color:#000;border:0;border-radius:6px;font:500 13px Geist,system-ui,sans-serif;padding:0 14px;min-height:32px;cursor:pointer}
        button.quiet{background:#262626;color:var(--ink)}
        :focus-visible{outline:2px solid var(--cy);outline-offset:2px}
        main{flex:1;min-height:0;background:#1a1a1a;display:grid;place-items:center;padding:16px;position:relative;overflow:hidden}
        #page{position:relative;max-width:100%;max-height:100%}
        canvas{display:block;max-width:100%;border-radius:6px;background:#fff}
        .drive canvas{outline:2px solid var(--am);outline-offset:3px;cursor:default}
        #keys{position:absolute;opacity:0;pointer-events:none;width:1px;height:1px;padding:0;border:0;resize:none}
        #cur{position:absolute;width:16px;height:22px;filter:drop-shadow(0 1px 1px #0008);transition:left .3s,top .3s;pointer-events:none}
        #empty{color:var(--mute);position:absolute}
        #sites{margin-left:auto;color:var(--mute)}
        dialog{background:#111;color:var(--ink);border:1px solid #333;border-radius:10px;padding:18px;max-width:420px}
        dialog::backdrop{background:#000a}dialog p{margin:0 0 14px;white-space:pre-wrap;overflow-wrap:anywhere}
        dialog input{margin:0 0 14px}dialog div{display:flex;gap:8px;justify-content:flex-end}
        @media(prefers-reduced-motion:reduce){#cur{transition:none}}
        """

    private static let markup = """
        <header><b>Box browser</b>
        <button id="back" class="quiet" aria-label="Back" hidden>←</button>
        <form id="go"><input id="url" aria-label="Address" readonly spellcheck="false" autocomplete="off"></form>
        <span id="who" role="status"></span>
        <button id="cancel" class="quiet" hidden>Cancel</button><button id="drive" hidden>Take over</button></header>
        <main id="view"><p id="empty">Waiting for the box's screen</p>
        <div id="page" hidden><canvas id="screen" width="2" height="2" role="img" aria-label="The box browser's screen"></canvas>
        <span id="cur" aria-hidden="true" hidden><svg viewBox="0 0 16 22"><path d="M1 1v16l4-4 3 7 3-1-3-7h6z" fill="#52a8ff" stroke="#fff"/></svg></span>
        <textarea id="keys" aria-label="Keys for the box's browser" autocapitalize="off" autocomplete="off" spellcheck="false" tabindex="-1"></textarea></div></main>
        <footer><span id="cap"></span><span id="sites"></span></footer>
        <dialog id="ask"><p id="asked"></p><input id="reply" aria-label="Answer"><div><button id="no" class="quiet">Cancel</button><button id="yes">OK</button></div></dialog>
        """
}
