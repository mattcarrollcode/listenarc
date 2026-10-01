"""Generates ListenArc's brand assets from one set of definitions.

Writes the color sets into the app's asset catalog and the icon SVG masters
into brand/identity. `render_icons.sh` rasterizes the masters into the app icon
sets. Run from the repository root:

    python3 brand/identity/make_brand_assets.py
"""
import json
import pathlib

ROOT = pathlib.Path(__file__).resolve().parents[2]
# Colors live in the catalog the app and the widget extension share.
CATALOG = ROOT / "app/Shared/Brand.xcassets"
BRAND = ROOT / "brand/identity"

# name: (light, dark, light high contrast, dark high contrast), as #RRGGBB or #RRGGBBAA
COLORS = {
    # Neutral grounds with a purple accent used sparingly: toggles, rings,
    # the arc over skipped ads. Buttons are Fill (ink), not the accent.
    "Ground": ("#F6F5F9", "#0D0A16", "#FFFFFF", "#000000"),
    "Surface": ("#FFFFFF", "#18121F", "#FFFFFF", "#1E1729"),
    "Field": ("#ECEAF2", "#1F1830", "#E2DFEA", "#2A2140"),
    "TextPrimary": ("#1A1530", "#F2EEFB", "#000000", "#FFFFFF"),
    "TextSecondary": ("#625C78", "#A8A0BF", "#423D57", "#CBC5DD"),
    "Rule": ("#E5E2EE", "#2C2440", "#BDB8CC", "#4D4366"),
    "Hatch": ("#CDC8DC", "#4A3F63", "#A29DB4", "#6A5E85"),
    # The accent: dark purple on light grounds, neon purple on dark.
    "Highlighter": ("#4C1D95", "#B266FF", "#3B1574", "#C58CFF"),
    "HighlighterWash": ("#4C1D951F", "#B266FF33", "#4C1D9533", "#B266FF4D"),
    "OnHighlight": ("#1A1530", "#F2EEFB", "#000000", "#FFFFFF"),
    # Always dark: the skip toast and other surfaces that sit on anything.
    "Ink": ("#1A1530", "#2A2140", "#000000", "#3A2F55"),
    "AccentOnInk": ("#B266FF", "#B266FF", "#C58CFF", "#C58CFF"),
    # Filled buttons: ink on light grounds, near-white on dark.
    "Fill": ("#1A1530", "#F2EEFB", "#000000", "#FFFFFF"),
    "OnFill": ("#FFFFFF", "#0D0A16", "#FFFFFF", "#000000"),
    "RingDone": ("#1A1530", "#F2EEFB", "#000000", "#FFFFFF"),
    "RingActive": ("#4C1D95", "#B266FF", "#3B1574", "#C58CFF"),
    # The arc inside a ready disc, which is RingDone.
    "RingGlyph": ("#B266FF", "#4C1D95", "#C58CFF", "#3B1574"),
    "Attention": ("#93590F", "#E6A547", "#6E4209", "#F2BD6B"),
    "Problem": ("#C23B30", "#F07A6E", "#9A2A21", "#F79B91"),
    "OnAccent": ("#FFFFFF", "#120A1F", "#FFFFFF", "#000000"),
}
ACCENT = ("#4C1D95", "#B266FF", "#3B1574", "#C58CFF")


def component(hex_value):
    value = hex_value.lstrip("#")
    red, green, blue = value[0:2], value[2:4], value[4:6]
    alpha = int(value[6:8], 16) / 255 if len(value) == 8 else 1.0
    return {
        "color-space": "srgb",
        "components": {"alpha": f"{alpha:.3f}", "red": f"0x{red}", "green": f"0x{green}",
                       "blue": f"0x{blue}"},
    }


def colorset(values):
    light, dark, light_high, dark_high = values
    dark_appearance = {"appearance": "luminosity", "value": "dark"}
    high = {"appearance": "contrast", "value": "high"}
    return {
        "colors": [
            {"color": component(light), "idiom": "universal"},
            {"appearances": [dark_appearance], "color": component(dark), "idiom": "universal"},
            {"appearances": [high], "color": component(light_high), "idiom": "universal"},
            {"appearances": [dark_appearance, high], "color": component(dark_high),
             "idiom": "universal"},
            # watchOS ignores luminosity appearances and is always on black,
            # so the watch takes the dark values.
            {"color": component(dark), "idiom": "watch"},
        ],
        "info": {"author": "xcode", "version": 1},
    }


def write_json(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n")


def write_colors():
    folder = CATALOG / "Colors"
    write_json(folder / "Contents.json", {"info": {"author": "xcode", "version": 1}})
    for name, values in COLORS.items():
        write_json(folder / f"{name}.colorset" / "Contents.json", colorset(values))
    write_json(CATALOG / "AccentColor.colorset" / "Contents.json", colorset(ACCENT))


HATCH = "".join(f"M{x} 626 {x + 56} 570" for x in range(334, 646, 26))


def icon_svg(ground, line, block, hatch, arc, *, mark_only=False):
    view_box = "176 408 672 236" if mark_only else "0 0 1024 1024"
    size = 'width="672" height="236"' if mark_only else 'width="1024" height="1024"'
    background = "" if mark_only else f'<rect width="1024" height="1024" fill="{ground}"/>'
    return f"""<svg xmlns="http://www.w3.org/2000/svg" viewBox="{view_box}" {size}>
  <defs><clipPath id="block"><rect x="390" y="570" width="244" height="56" rx="12"/></clipPath></defs>
  {background}
  <path d="M196 612H332M692 612H828" stroke="{line}" stroke-width="28" stroke-linecap="round" fill="none"/>
  <g clip-path="url(#block)">
    <rect x="390" y="570" width="244" height="56" fill="{block}"/>
    <path d="{HATCH}" stroke="{hatch}" stroke-width="10" fill="none"/>
  </g>
  <path d="M332 612A180 180 0 0 1 692 612" stroke="{arc}" stroke-width="60" stroke-linecap="round" fill="none"/>
</svg>
"""


# The arc is the logo's accent: neon purple on the dark grounds, dark purple
# on paper.
ICONS = {
    "icon-default": ("#1B1F4B", "rgba(244,245,249,0.92)", "rgba(244,245,249,0.10)",
                     "rgba(244,245,249,0.50)", "#B266FF"),
    "icon-dark": ("#08091A", "rgba(244,245,249,0.85)", "rgba(244,245,249,0.08)",
                  "rgba(244,245,249,0.42)", "#B266FF"),
    "icon-tinted": ("#000000", "rgba(255,255,255,0.70)", "rgba(255,255,255,0.08)",
                    "rgba(255,255,255,0.45)", "#FFFFFF"),
    "icon-paper": ("#F4F5F9", "#5D627E", "rgba(27,31,75,0.06)", "rgba(27,31,75,0.38)",
                   "#4C1D95"),
    # "Neon" in the icon picker: the accent as the ground.
    "icon-highlighter": ("#B266FF", "rgba(27,31,75,0.72)", "rgba(27,31,75,0.08)",
                         "rgba(27,31,75,0.45)", "#1B1F4B"),
}


def write_icons():
    BRAND.mkdir(parents=True, exist_ok=True)
    for name, colors in ICONS.items():
        (BRAND / f"{name}.svg").write_text(icon_svg(*colors))
    (BRAND / "mark.svg").write_text(icon_svg(*ICONS["icon-default"], mark_only=True))
    (BRAND / "mark-on-paper.svg").write_text(icon_svg(*ICONS["icon-paper"], mark_only=True))


if __name__ == "__main__":
    write_colors()
    write_icons()
    print("colors:", len(COLORS) + 1, "icons:", len(ICONS))
