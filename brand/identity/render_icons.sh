#!/bin/zsh
# Rasterizes the SVG icon masters into the app icon sets and the in-app icon
# previews, using headless Chrome. Run from the repository root after
# make_brand_assets.py.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BRAND="$ROOT/brand/identity"
CATALOG="$ROOT/app/ListenArc/Assets.xcassets"
CHROME="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

render() {
    local svg="$1" out="$2"
    print -r -- "<!doctype html><html><head><style>html,body{margin:0;background:#000}img{display:block;width:1024px;height:1024px}</style></head><body><img src=\"file://$svg\"></body></html>" > "$WORK/page.html"
    "$CHROME" --headless=new --disable-gpu --hide-scrollbars --force-device-scale-factor=1 \
        --window-size=1024,1024 --screenshot="$out" "file://$WORK/page.html" >/dev/null 2>&1
    # App Store icons must be opaque: flatten away any alpha channel.
    sips -s format png -s formatOptions best "$out" --out "$out" >/dev/null
    magick "$out" -alpha off "$out"
}

iconset() {
    local name="$1"
    mkdir -p "$CATALOG/$name.appiconset"
}

iconset AppIcon
render "$BRAND/icon-default.svg" "$CATALOG/AppIcon.appiconset/AppIcon.png"
render "$BRAND/icon-dark.svg" "$CATALOG/AppIcon.appiconset/AppIcon-Dark.png"
render "$BRAND/icon-tinted.svg" "$CATALOG/AppIcon.appiconset/AppIcon-Tinted.png"
cat > "$CATALOG/AppIcon.appiconset/Contents.json" <<'JSON'
{
  "images" : [
    { "filename" : "AppIcon.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" },
    { "appearances" : [ { "appearance" : "luminosity", "value" : "dark" } ], "filename" : "AppIcon-Dark.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" },
    { "appearances" : [ { "appearance" : "luminosity", "value" : "tinted" } ], "filename" : "AppIcon-Tinted.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON

for pair in "AppIconPaper:icon-paper" "AppIconHighlighter:icon-highlighter"; do
    name="${pair%%:*}"; master="${pair##*:}"
    iconset "$name"
    render "$BRAND/$master.svg" "$CATALOG/$name.appiconset/$name.png"
    cat > "$CATALOG/$name.appiconset/Contents.json" <<JSON
{
  "images" : [ { "filename" : "$name.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" } ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
done

# Previews for the icon picker in Settings. App icon sets are not loadable as
# images, so each choice also ships as a small image set.
mkdir -p "$CATALOG/IconPreviews"
print -r -- '{ "info" : { "author" : "xcode", "version" : 1 } }' > "$CATALOG/IconPreviews/Contents.json"
for pair in "IconPreviewDefault:$CATALOG/AppIcon.appiconset/AppIcon.png" \
            "IconPreviewPaper:$CATALOG/AppIconPaper.appiconset/AppIconPaper.png" \
            "IconPreviewHighlighter:$CATALOG/AppIconHighlighter.appiconset/AppIconHighlighter.png" \
            "IconPreviewClassic:$CATALOG/AppIconClassic.appiconset/AppIconClassic.png"; do
    name="${pair%%:*}"; source="${pair##*:}"
    mkdir -p "$CATALOG/IconPreviews/$name.imageset"
    sips -Z 180 "$source" --out "$CATALOG/IconPreviews/$name.imageset/$name.png" >/dev/null
    cat > "$CATALOG/IconPreviews/$name.imageset/Contents.json" <<JSON
{
  "images" : [ { "filename" : "$name.png", "idiom" : "universal" } ],
  "info" : { "author" : "xcode", "version" : 1 }
}
JSON
done
print "Rendered app icons and previews."
