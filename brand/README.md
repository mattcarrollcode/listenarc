# Brand

Everything visual that lives outside the app's source: the identity the app is
built from, store art, mockups, and the public website. How these are used in
the app is described in [docs/design-system.md](../docs/design-system.md).

| Path | What it is |
| --- | --- |
| `identity/` | Icon and mark SVG masters. `make_brand_assets.py` generates them and the color sets in `app/Shared/Brand.xcassets`; `render_icons.sh` rasterizes the app and alternate icons. |
| `app-store/` | App Store screenshots (iPhone 6.9", and Apple Watch in `watch/`), `capture.sh`, which captures them from the simulator with a fictional library, and `compose.sh`, which frames them. Listing text is in `metadata/`. |
| `mockups/` | Design mockups (the website mock). |
| `website/` | The static listenarc.app site and its tests ([README](website/README.md)). |

```sh
python3 brand/identity/make_brand_assets.py   # colors + SVG masters
brand/identity/render_icons.sh                # app and alternate icon PNGs
node --test brand/website/tests/site.test.js  # website checks
```
