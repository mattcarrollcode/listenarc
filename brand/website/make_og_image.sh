#!/bin/zsh
# Renders assets/og-image.png (1200 × 630), the link preview image, from the
# site's fonts, the mark and the player screenshot. Needs Google Chrome.
set -euo pipefail
SITE="$(cd "$(dirname "$0")" && pwd)"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# The player screen, cut from its framed App Store screenshot (see compose.sh).
magick "$SITE/../app-store/3-the-skip.png" -crop 940x2043+212+662 +repage "$WORK/screen.png"
cat > "$WORK/og.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><style>
@font-face { font-family: Manrope; src: url("file://$SITE/assets/fonts/Manrope-400-800.woff2"); font-weight: 400 800; }
html, body { margin: 0; width: 1200px; height: 630px; overflow: hidden; background: #08143d; font-family: Manrope, sans-serif; color: #fff; }
.glow { position: absolute; border-radius: 50%; }
.one { top: -300px; left: -220px; width: 760px; height: 760px; background: radial-gradient(circle, rgba(43,98,255,.45), transparent 67%); }
.two { right: -260px; bottom: -320px; width: 760px; height: 760px; background: radial-gradient(circle, rgba(255,67,78,.3), transparent 66%); }
.copy { position: absolute; left: 80px; top: 92px; width: 600px; }
.brand { display: flex; align-items: center; gap: 16px; font-size: 34px; font-weight: 800; letter-spacing: -1.4px; }
.brand img { width: 64px; height: 64px; border-radius: 16px; }
h1 { margin: 64px 0 22px; font-size: 84px; line-height: 1.02; font-weight: 700; letter-spacing: -5px; }
h1 em { color: #ff9a61; font-family: Georgia, serif; font-weight: 400; letter-spacing: -5px; }
p { margin: 0; color: rgba(255,255,255,.66); font-size: 26px; }
.phone { position: absolute; right: 110px; top: 60px; width: 300px; transform: rotate(4deg); border-radius: 46px; padding: 9px; background: #05060f; box-shadow: 0 40px 80px rgba(0,0,0,.45); }
.phone img { display: block; width: 300px; border-radius: 38px; }
</style></head><body>
<div class="glow one"></div><div class="glow two"></div>
<div class="copy">
  <div class="brand"><img src="file://$SITE/assets/listenarc-mark.png">ListenArc</div>
  <h1>Podcasts.<br><em>Minus the ads.</em></h1>
  <p>Prepared on your iPhone. Now in public beta.</p>
</div>
<div class="phone"><img src="file://$WORK/screen.png"></div>
</body></html>
HTML
"$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
    --allow-file-access-from-files --window-size=1200,630 \
    --screenshot="$SITE/assets/og-image.png" "file://$WORK/og.html" >/dev/null 2>&1
magick "$SITE/assets/og-image.png" -alpha off -strip "$SITE/assets/og-image.png"
print "Wrote $SITE/assets/og-image.png"
