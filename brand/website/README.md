# ListenArc marketing site

This folder is a dependency-free static marketing site for [listenarc.app](https://listenarc.app).

Open `index.html` directly in a browser, or serve the folder locally:

```sh
cd brand/website
python3 -m http.server 8000
```

The page uses only `index.html`, `styles.css`, `script.js`, and the local ListenArc mark assets. The mark is a compact standalone SVG approximation of the app artwork; `listenarc-mark.png` is retained as the product reference image. The Google Fonts import is optional; the CSS includes system-font fallbacks for offline use.

Run the dependency-free website checks with:

```sh
node --test brand/website/tests/site.test.js
```
