# ListenArc website

The static site at [listenarc.app](https://listenarc.app): no build step and
no dependencies.

| File | What it is |
| --- | --- |
| `index.html` | Home page. |
| `privacy.html`, `support.html`, `press.html` | Privacy policy, help, press kit. |
| `404.html` | Not-found page (Vercel serves it automatically). |
| `styles.css`, `script.js` | Shared by every page (navigation menu, reveal animation, year). |
| `assets/` | The mark (the app icon, `brand/identity/icon-default.svg`, copied, and its 1024 px render), self-hosted Manrope and DM Mono (SIL OFL, licenses beside them), press screenshots, `og-image.png`. |
| `vercel.json` | Clean URLs (`/privacy` serves `privacy.html`), headers, and the `/beta` redirect. |
| `robots.txt`, `sitemap.xml`, `favicon.ico`, `apple-touch-icon.png` | The usual. |

**Join the beta**: every "Join the beta" link points at `/beta`, which
`vercel.json` redirects to the public TestFlight link of the "Public beta"
group (capped at 50 testers; raise it in App Store Connect). The support page
links to it directly.

**Source**: every footer links to `/source`, which `vercel.json` redirects to
the GitHub repository; change the repository URL there only.

**Deploying**: Vercel deploys this folder on every push to `main` (see
[docs/release.md](../../docs/release.md#website)). `.vercelignore` keeps this
README, the tests and the image script off the site.

Preview locally (clean URLs need `.html` here):

```sh
cd brand/website && python3 -m http.server 8000   # http://localhost:8000/privacy.html
node --test brand/website/tests/site.test.js
```

`make_og_image.sh` renders `assets/og-image.png` from the chapters screenshot;
rerun it after recapturing the App Store screenshots, and copy fresh press
images with `magick ../app-store/<name>.png -resize 660x -strip assets/press/<name>.png`.
