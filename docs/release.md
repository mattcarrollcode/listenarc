# Release runbook

How a ListenArc build goes from `main` to testers and the App Store, and where
everything the release needs lives. The launch plan is
[plans/APP-STORE-LAUNCH.md](plans/APP-STORE-LAUNCH.md).

## A TestFlight build

1. **CloudKit schema** (once, and again after any schema change): save a
   management token with `xcrun cktool save-token` (from CloudKit Console →
   Settings → Tokens), check with `scripts/cloudkit-schema.sh validate`, then
   deploy Development to Production in CloudKit Console → Schema → Deploy
   Schema Changes. After that,
   production changes are additive only: never delete or rename a record type
   or field the app has shipped.
2. **Verify** on the candidate commit: `scripts/verify.sh all` and
   `scripts/premerge.py --corpus` ([testing.md](testing.md)).
3. **Upload**: `scripts/release.sh` from a clean `main`. It archives, exports
   with the App Store Connect API key, uploads and adds the build to
   `ASC_BETA_GROUP_ID`. The build number comes from the source
   (`scripts/build-number.sh`). Before export, the script checks the archive's
   version, build, commit and source hash and confirms the source did not
   change during archiving. API-key signing is used for both archive and
   export when configured, including `--no-upload`; without a configured key,
   a local `--no-upload` export uses the account in Xcode.
4. **Check the IPA** when signing or capabilities change:
   `scripts/release.sh --no-upload`, then
   `codesign -d --entitlements - --xml Payload/ListenArc.app | plutil -p -`
   on the unzipped IPA. Expect `aps-environment` `production`,
   `com.apple.developer.icloud-container-environment` `Production`,
   `com.apple.developer.carplay-audio` and `get-task-allow` false.
5. **Smoke test** the TestFlight build on a device: upgrade over the previous
   build, play an episode with a prepared ad, open Settings → Device sync.
   The full matrix is in [device-acceptance.md](device-acceptance.md).
6. **What to Test**: write it in App Store Connect → TestFlight → the build.
7. **Beta App Review**: the first build of a version, and builds that change
   much, go to review when added to an external group. Review notes are in
   `brand/app-store/metadata/review/notes.txt`.
8. **Share** the public link once the build is approved.

**Tags**: `v1.0-beta.N` on the commit of each beta build, `v1.0.0` at
submission (`git tag v1.0-beta.1 && git push origin v1.0-beta.1`).

**Rollback**: there is no server, so a bad build is replaced by a new one.
The structure model has no off switch and no lexical fallback; if it
misbehaves, release a fixed build (or the previous one) and expire the bad
build in App Store Connect.

**Builds expire** 90 days after upload; ship at least monthly during the beta.

**Size**: the app is about 302 MB installed, 292 MB of it the ad model, and
about 282 MB compressed. App thinning saves little (one architecture, a small
asset catalog), so the download stays above the 200 MB at which iOS asks
before downloading over cellular. That is a one-time prompt on cellular only;
moving the model to Background Assets would avoid it at the cost of a first
launch without ad detection. Measure an export with `--no-upload`:
`du -sh Payload/ListenArc.app` and `ditto -c -k` of it.

**A new model**: the model's two large files are not in Git. After
exporting a new one, update the hashes in `scripts/structure-model.json` (and
its `artifact` and `url`), run `scripts/package-model.sh`, and upload the
printed `.tar` to a GitHub Release tagged with the artifact ID before
pushing, so `scripts/fetch-model.sh` and CI can find it. Keep old releases:
older commits fetch their own model.

## Secrets

- `.secrets/` (git-ignored) holds the App Store Connect API key
  (`AuthKey_<id>.p8`) and the Runpod and S3 keys; `.env` points at the ASC key
  and the beta group. Keep a copy of `.secrets/` in a password manager: an ASC
  key can be downloaded only once.
- The ASC key has the **Admin** role, needed for cloud signing. Treat it as the
  keys to the account.
- On a leak: revoke the key in App Store Connect → Users and Access →
  Integrations, create a new one, update `.env`, and rotate any other key
  that sat next to it.

## App Store Connect

The text lives in `brand/app-store/metadata/` and is applied with
`scripts/asc_metadata.py` (dry run by default; `--apply` writes). It covers:

| What | Source |
| --- | --- |
| Name, subtitle, privacy policy URL (app info) | `en-US/name.txt`, `subtitle.txt`, `privacy_url.txt` |
| Description, keywords, promotional text, support and marketing URLs (version 1.0) | `en-US/*.txt` |
| Copyright, categories | `copyright.txt`, `categories.txt` |
| TestFlight description, feedback email, marketing and privacy URLs | `testflight/*.txt` |
| Beta App Review and App Review notes | `review/notes.txt` |
| Age rating answers | `age_rating.json` |
| The "Public beta" external group and its public link | created on `--apply`, limit 50 |

Done by hand in App Store Connect, because the API does not cover them:
**App Privacy** (below), **Accessibility Nutrition Labels**, the **price**
(free) and **availability** (United States only), and accepting agreements.
Export compliance is answered by `ITSAppUsesNonExemptEncryption = false` in
every target's Info.plist: the app uses only Apple's encryption (TLS,
CryptoKit, CloudKit).

### App Privacy: Data Not Collected

App Store "collection" means data transmitted off the device in a way that the
developer or a third party can access. ListenArc answers **Data Not Collected**:

- **There is no ListenArc server.** Transcription (SpeechAnalyzer), ad
  detection (the bundled Core ML model and rules) and chapters (Foundation
  Models) run on the iPhone.
- **Podcast requests go to publishers.** Feeds, artwork and audio are fetched
  from the publisher's hosts, as any podcast app does. That is the user's
  request to a third party they chose, not data collected by ListenArc; the
  privacy policy says publishers see the device's IP address. Show search uses
  Apple's iTunes Search API.
- **Optional iCloud sync** writes to the user's own private CloudKit database.
  The developer cannot read it; Apple counts this as not collected.
- **Optional nearby sync** goes directly between the user's devices over the
  local network, encrypted.
- **Diagnostics and ad corrections** are exported only when the user taps
  Share and chooses where to send them. Nothing is sent automatically.
- **Feedback** is an email the user writes in Mail.
- **TestFlight** shares crash logs and feedback with the developer under
  Apple's TestFlight terms; that is Apple's beta service, not the app's data
  collection, and the privacy policy mentions it.
- No analytics, advertising or tracking SDKs, and no third-party code at all
  besides Literata (font) and the Gemma-derived structure model (model weights).

Revisit this answer if any of these change.

## Screenshots

App Store screenshots are 1320 × 2868 (6.9-inch iPhone) and 422 × 514
(Apple Watch Ultra 3, 49 mm, in `brand/app-store/watch/`). Both come from
the simulator with a fictional library, so no real publisher's name or art
appears. The Watch simulator needs `xcodebuild -downloadPlatform watchOS`.

```sh
brand/app-store/capture.sh            # build, seed, capture iPhone and Watch
brand/app-store/compose.sh <captures>  # frame captures again (capture.sh calls it)
```

- `-screenshotLibrary 1` (Debug builds) seeds an empty library from
  `ScreenshotLibrary.swift`: invented shows with artwork drawn in code,
  prepared episodes, an invented transcript around a sponsor read, chapters,
  a Queue, and the same episodes as a Watch library.
- `-debugScreen <name>` opens a screen without taps
  ([design-system.md](design-system.md)).
- `compose.sh` sets a headline in Literata over the brand ground and frames
  the capture; output lands in `brand/app-store/`.

## Website

`brand/website` is a static site served by Vercel at
[listenarc.app](https://listenarc.app). The Vercel project is connected to the
GitHub repository with `brand/website` as its root directory: **every push to
`main` deploys production**. `vercel.json` there sets clean URLs (`/privacy`
serves `privacy.html`) and headers; `404.html` is the not-found page.

- Check before pushing: `node --test brand/website/tests/site.test.js`, and
  open the pages locally (`python3 -m http.server` in `brand/website`).
- Every **Join the beta** link points at `/beta`, which `vercel.json`
  redirects to `/support#beta`. Once the public TestFlight link exists
  (`scripts/asc_metadata.py --apply --open-public-link` prints it), make it
  the redirect's `destination`.
- Mail: the domain's MX records point at the registrar's (Namecheap) email
  forwarding. `hello@` (site, press), `support@` (support page, in-app
  feedback, TestFlight feedback) and `privacy@` (privacy policy) must each be
  a forwarder there. Test each after a change by writing from an outside
  account.
