#!/bin/bash
# Starts what build.sh made in the image that every box starts from, the way a
# box has it: rv's own browser, and the ones that a project's own Playwright
# downloads. Needs the network, for Playwright:
#   release/browser/try.sh amd64|arm64
# BOX in the environment takes the place of the box's image.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir "$work/browser"
tar -xzf "release/out/browser-$1.tar.gz" -C "$work/browser"
cat "$work/browser/etc/rv-addon"
hash=$(grep -A1 'pub const IMAGE:' crates/rv-box/src/lib.rs | grep -oE '[0-9a-f]{64}')
cat > "$work/inside.sh" <<'BOX'
page='data:text/html,<title>x</title><script>document.title=6*7</script>'
shown=$(/opt/rv/browser/bin/chromium --headless --no-sandbox --disable-dev-shm-usage --dump-dom "$page" 2> /tmp/said) || true
[[ $shown == *'<title>42'* ]] || { cat /tmp/said; echo "try: rv's own browser does not start"; exit 1; }
echo "rv's own browser starts"

# The part of the box's service that lends the libraries and the fonts.
python3 - <<'PY'
import ast, os, subprocess
MOUNT = "/opt/rv/browser"
with open("/service/serving.py") as file:
    service = ast.parse(file.read())
def quietly(do, *what):
    do(*what)
wanted = [part for part in service.body if getattr(part, "name", "") == "lend_libraries"]
assert len(wanted) == 1, "serving.py has no lend_libraries any more"
exec(compile(ast.Module(wanted, []), "serving.py", "exec"))
lend_libraries()
PY
[[ $(fc-list) == *'Noto Color Emoji'* ]] || { echo "try: the fonts are not found"; exit 1; }

cd "$(mktemp -d)"
npm install --silent --no-fund --no-audit playwright
npx playwright install chromium > /dev/null
cat > start.js <<'JS'
const { chromium } = require("playwright");
(async () => {
  // Both of Playwright's: the headless shell, and the whole Chromium.
  for (const channel of [undefined, "chromium"]) {
    const browser = await chromium.launch({ channel });
    const page = await browser.newPage();
    await page.setContent("<title>x</title><p>Hello 你好 😀</p><script>document.title=6*7</script>");
    if ((await page.title()) !== "42") throw new Error("the page did not run");
    await page.screenshot();
    console.log(`Playwright's ${channel ?? "headless shell"} starts, ${browser.version()}`);
    await browser.close();
  }
})().catch((why) => { console.error(why.message); process.exit(1); });
JS
node start.js
BOX
docker run --rm --platform "linux/$1" -v "$work/inside.sh:/inside.sh:ro" -v "$work/browser:/opt/rv/browser:ro" \
  -v "$PWD/crates/rv-browser/service:/service:ro" \
  "${BOX:-docker.io/library/node:24-bookworm@sha256:$hash}" bash -euo pipefail /inside.sh
