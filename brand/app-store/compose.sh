#!/bin/zsh
# Composes App Store screenshots (1320 × 2868, the 6.9" size) from simulator
# captures: a headline in Literata over the ink ground, and the screen below.
#
#   brand/app-store/compose.sh <directory of captures>
#
# capture.sh makes the captures (fictional library, -debugScreen) and calls
# this. Watch captures are used as they are, copied to watch/.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SHOTS="${1:?directory of simulator captures}"
OUT="$ROOT/brand/app-store"
FONT="$ROOT/app/ListenArc/Resources/Fonts/LiterataDisplay-SemiBold.ttf"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

compose() {
    local number="$1" capture="$2" headline="$3" ground="$4" text="$5"
    cat > "$WORK/page.html" <<HTML
<!doctype html><html><head><meta charset="utf-8"><style>
@font-face { font-family: "Literata Display"; src: url("file://$FONT"); }
html, body { margin: 0; width: 1320px; height: 2868px; overflow: hidden; background: $ground; }
.headline { position: absolute; left: 110px; right: 110px; top: 150px; font: 600 104px/1.02 "Literata Display", Georgia, serif; letter-spacing: -2px; color: $text; }
.frame { position: absolute; left: 190px; top: 640px; width: 940px; height: 2043px; border-radius: 118px; padding: 22px; background: #05060F; box-shadow: 0 60px 120px rgba(0,0,0,0.35); }
.frame img { width: 940px; height: 2043px; border-radius: 96px; display: block; }
</style></head><body>
<div class="headline">$headline</div>
<div class="frame"><img src="file://$capture"></div>
</body></html>
HTML
    "$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
        --allow-file-access-from-files --window-size=1320,2868 \
        --screenshot="$OUT/$number.png" "file://$WORK/page.html" >/dev/null 2>&1
    magick "$OUT/$number.png" -alpha off "$OUT/$number.png"
}

compose 1-podcasts-minus-the-ads "$SHOTS/welcome-dark.png" "Podcasts,<br>minus the ads." "#0F1233" "#ECEDF7"
compose 2-ready "$SHOTS/home-light.png" "Ready before<br>you press play." "#F4F5F9" "#161A3F"
compose 3-the-skip "$SHOTS/player-dark.png" "The arc over<br>every ad." "#1B1F4B" "#C9A7FF"
compose 4-transcript "$SHOTS/transcript-light.png" "Read along. Fix<br>any ad in a tap." "#F4F5F9" "#161A3F"
compose 5-chapters "$SHOTS/episode-dark.png" "Chapters for<br>every episode." "#0F1233" "#ECEDF7"
if [[ -f "$SHOTS/watch-library.png" ]]; then
    mkdir -p "$OUT/watch"
    for name in library player; do
        magick "$SHOTS/watch-$name.png" -alpha off "$OUT/watch/$name.png"
    done
fi
print "Composed App Store screenshots in $OUT"
