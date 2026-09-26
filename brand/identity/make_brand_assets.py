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
    "Ground": ("#F4F5F9", "#0F1233", "#FFFFFF", "#070920"),
    "Surface": ("#FFFFFF", "#171A42", "#FFFFFF", "#1D2150"),
    "TextPrimary": ("#161A3F", "#ECEDF7", "#000000", "#FFFFFF"),
    "TextSecondary": ("#5D627E", "#A6AAC8", "#3E4262", "#C8CBE2"),
    "Rule": ("#E1E3EC", "#262A58", "#B9BCCC", "#4A4F85"),
    "Hatch": ("#C9CCDB", "#3A3F72", "#9EA2B8", "#5A5F96"),
    "Highlighter": ("#F5D63D", "#F5D63D", "#F5D63D", "#F5D63D"),
    "HighlighterWash": ("#F5D63D8C", "#F5D63D", "#F5D63DCC", "#F5D63D"),
    "OnHighlight": ("#161A3F", "#1B1F4B", "#000000", "#000000"),
    "Ink": ("#1B1F4B", "#1B1F4B", "#10133A", "#10133A"),
    "RingDone": ("#1B1F4B", "#F5D63D", "#10133A", "#F5D63D"),
    "RingActive": ("#3441B5", "#F5D63D", "#26319A", "#F5D63D"),
    "RingGlyph": ("#F5D63D", "#1B1F4B", "#F5D63D", "#10133A"),
    "Attention": ("#93590F", "#E6A547", "#6E4209", "#F2BD6B"),
    "Problem": ("#C23B30", "#F07A6E", "#9A2A21", "#F79B91"),
    "OnAccent": ("#FFFFFF", "#1B1F4B", "#FFFFFF", "#10133A"),
}
ACCENT = ("#3441B5", "#F5D63D", "#26319A", "#F5D63D")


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


ICONS = {
    "icon-default": ("#1B1F4B", "rgba(244,245,249,0.92)", "rgba(244,245,249,0.10)",
                     "rgba(244,245,249,0.50)", "#F5D63D"),
    "icon-dark": ("#08091A", "rgba(244,245,249,0.85)", "rgba(244,245,249,0.08)",
                  "rgba(244,245,249,0.42)", "#F5D63D"),
    "icon-tinted": ("#000000", "rgba(255,255,255,0.70)", "rgba(255,255,255,0.08)",
                    "rgba(255,255,255,0.45)", "#FFFFFF"),
    "icon-paper": ("#F4F5F9", "#5D627E", "rgba(27,31,75,0.06)", "rgba(27,31,75,0.38)",
                   "#1B1F4B"),
    "icon-highlighter": ("#F5D63D", "rgba(27,31,75,0.72)", "rgba(27,31,75,0.07)",
                         "rgba(27,31,75,0.42)", "#1B1F4B"),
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
