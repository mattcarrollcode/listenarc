# ListenArc marketing site

This folder is a dependency-free static marketing site for [listenarc.app](https://listenarc.app).

Open `index.html` directly in a browser, or serve the folder locally:

```sh
cd website
python3 -m http.server 8000
```

The page uses only `index.html`, `styles.css`, `script.js`, and the local SVG mark. The Google Fonts import is optional; the CSS includes system-font fallbacks for offline use.
