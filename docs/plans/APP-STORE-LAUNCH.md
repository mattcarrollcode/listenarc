# Public beta: a full launch rehearsal

Status: active, September 30, 2026. Progress on §1–§6 as of October 3 is under [Progress](#progress); what is left there needs a person, a second iPhone, or an outward step.

The public TestFlight beta is run as the real launch: everything the App
Store release needs is done before the public link opens, so the beta tests
the product, the listing, the website, support and the release process
together. Once the beta meets its exit criteria (§8), the App Store release
is only the submission (§11). Other active plans ([structure model](STRUCTURE-MODEL-APP.md),
[sync](SYNC-REMAINING.md), [backlog](BACKLOG.md)) keep their details.

## 0. Decisions

| Question | Decision |
| --- | --- |
| Ad model | **On in every build** (done September 30): the TestFlight-only approval is gone and the release gates sit just below the shipped model's human32 grade. |
| Sync | **Ships**, after full validation (§3). |
| Price | **Free** for now; charging later is possible (§7). |
| Seller | **Open**: individual or LLC (§7). Decide before the beta opens. |
| Market | **United States** only. |
| Category | **News**, secondary Entertainment. |
| Beta size | Public link capped at 50, raised in steps (limit 10,000). |

## 1. Code and build fixes

| # | Problem | Fix |
| --- | --- | --- |
| 1 | Site and welcome screen say nothing leaves the device ("no account and no server"), but opt-in iCloud and nearby sync exist. | Reword: processing is on the iPhone; no ListenArc account or server; optional sync uses your iCloud or your own devices. |
| 2 | Acknowledgements omits ModernBERT (Apache-2.0). | Bundle its license and NOTICE beside `Literata-OFL.txt`; check the IPA for other third-party code. |
| 3 | No privacy manifest in any target (~127 required-reason API uses). | Add `PrivacyInfo.xcprivacy` to app, widgets, Watch, complications; check Xcode's privacy report. |
| 4 | CloudKit production schema not promoted; Release builds use Production. | Promote with `scripts/cloudkit-schema.sh` (§3). Afterwards production changes are additive only. |
| 5 | `aps-environment: development` in the spec; CarPlay entitlement unverified. | Check the exported IPA with `codesign -d --entitlements -`; expect `production` and CarPlay audio. |
| 6 | Screenshots show real publishers' art, errors and a debug row; no Watch screenshots. | Seed a fictional library with original art; recapture iPhone and Watch; recompose with `compose.sh`. |
| 7 | 290 MB model triggers the cellular download prompt. | Measure the thinned size; if it hurts, deliver the model with Background Assets. |
| 8 | Fast test tier stops: no pytest in the model venv. | Install `scripts/requirements-test.txt`; give `test_bundle` a small fixture tree. |
| 9 | Stale export-compliance comment. | Say "Apple's encryption only" in all four targets. |
| 10 | No in-app support, privacy or feedback links; no review prompt. | Add them to Settings → About; prompt for a review after a few skipped ads. |
| 11 | Legacy top-podcasts feed. | Move to `rss.marketingtools.apple.com` (Later). |

## 2. Docs cleanup

- Archive `BACKGROUND-PREPARATION-NEXT.md` (implemented); its overnight
  charging check moves to §4.
- Make `docs/app.md`'s chapter paragraphs agree with the code (where chapter
  work runs; two vs six topics per chunk).
- Move `docs/reviews/` and flatten `plans/archive/2026-09-12/` into the
  archive.
- Rename `TRANSFER-ACCEPTANCE.md` to `device-acceptance.md` and add the
  device matrix (§4).
- Delete the two one-off disk scripts behind an `archive/dev-scripts` tag.
- Fix the "no model is bundled" comment in `project.yml`.
- New `docs/release.md` runbook (§9); document the screenshot pipeline and
  the Vercel deployment.
- Update the indexes; recheck the "only Downloaded" backlog bug.
- Move the eight unshipped 596 MB checkpoints out of LFS; prune local
  archives and runs.
- Later: drop the app's pass-through detection shims and the retired
  `prepare.0/.1` background identifiers.

## 3. Sync validation

Cases and details: [SYNC-REMAINING](SYNC-REMAINING.md) and the acceptance
procedure. Record every case with build hash and evidence.

1. Promote the schema; confirm a TestFlight build syncs.
2. Settings check in a signed install (the simulator hit Keychain `-34018`).
3. Full two-phone matrix (borrow a second iPhone): first sync, independent
   libraries, concurrent edits, offline, account switch, reset, quota and
   network loss, nearby pairing and permissions, revocation, interrupted
   transfers, active playback, relaunch, background expiration, low disk.
4. Scale: 20 GB library, seeding, memory, disk, oldest supported phone.
5. Watch reconciliation: 100+ records, offline deletion, reinstall.

If a case cannot be fixed in time, hide Device sync and keep backup.

## 4. Testing

- `scripts/verify.sh all` and `premerge.py --corpus` on the candidate.
- Upgrade from the current TestFlight build keeps the library, model and
  Watch copies; clean install works.
- On-device model measurement on your iPhone and the oldest supported one:
  setup, Neural Engine compile, seconds per window, memory, energy, heat.
- Overnight charging: do background processing tasks launch?
- Limited phones: no Apple Intelligence, no speech assets, non-English
  episodes — clear messages, nothing stuck.
- Accessibility: VoiceOver, Dynamic Type, Reduce Motion, contrast.
- Device matrix: oldest and newest iPhone, Watch, CarPlay in a car, AirPlay
  and Bluetooth, calls, lock screen, offline, low storage, 500 episodes.

## 5. App Store Connect

Fill in everything the release needs now, so it is reviewed with the beta.

- **TestFlight**: beta description, feedback email, marketing and privacy
  URLs, review notes (demo feed, background modes, CarPlay, ad skipping with
  Undo and the per-show switch), a "Public beta" group and link.
- **Listing** (text kept in `brand/app-store/metadata/en-US/`): name,
  subtitle, keywords, description, promotional text, copyright, category,
  screenshots, support URL. State iOS 26, Apple Intelligence for chapters,
  English-only detection.
- **App Privacy**: "Data Not Collected", with the reasoning in
  `docs/release.md`.
- **Age rating** (expect high: feeds can carry mature content), export
  compliance, US-only availability, Accessibility Nutrition Labels.

## 6. Website (listenarc.app)

- Privacy policy and support pages; fixed claims (§1 #1); fictional show
  names in the mock.
- **Join the beta** button with the TestFlight link, replacing the mailto.
- Watch, CarPlay, transcripts, chapters, sync; Open Graph image, favicon,
  404, sitemap; self-hosted fonts; press kit.
- Working `hello@` and `support@` addresses.

## 7. Legal and business (done ourselves)

- **Seller**: individual is free and immediate but your name is public and
  there is no liability shield. An LLC (Overcast's seller is "Overcast
  Radio, LLC") shields you if finances stay separate, and costs state fees
  (California: $800 a year minimum), an EIN, a bank account and a D-U-N-S
  number (one to two weeks).
- **Trademark**: search USPTO (classes 9, 41), the App Store and the web for
  "ListenArc"; reserve handles; decide on filing.
- **Privacy policy**: what stays on the iPhone, what reaches publishers and
  Apple, optional sync, user-sent diagnostics and feedback, TestFlight's
  data sharing, no tracking, children, contact, changes, a CCPA statement.
- **Publisher stance page** and complaint policy; factual ad-skipping claims.
- **Training data**: keep the repo private; confirm no corpus text ships.
- Apple's standard EULA; Apple marks used per its guidelines; agreements
  accepted in App Store Connect.
- **If paid later**: Paid Apps agreement, banking, W-9, Small Business
  Program (15%), StoreKit with Restore Purchases.

## 8. Running the beta

- Open the link at 50 testers; raise in steps.
- Ship at least monthly (builds expire after 90 days), with What to Test.
- Feedback: TestFlight screenshots and crashes, the in-app feedback row,
  diagnostics exports, ad corrections; triage weekly into the backlog.
- **Exit criteria**: two weeks at 50+ testers; no data loss; no crash
  affecting more than a few testers in the last build; sync matrix passing;
  wrong skips rare and Undo working; support mail answered within a day.

## 9. Release process

- Runbook: promote schema → `scripts/release.sh` → device smoke test →
  What to Test → Beta App Review → share the link.
- Tags: `v1.0-beta.N` per beta build, `v1.0.0` at submission.
- Rollback: re-release the previous build. The structure model has no off
  switch and there is no lexical fallback any more.
- Secrets: back up `.secrets/`; note the Admin key; rotate on a leak.

## 10. Marketing

- Positioning: podcasts with the ad breaks skipped, privately on the iPhone.
- Recruit in steps: friends, then podcast and Apple communities, Mastodon,
  Bluesky, the website.
- Press kit and a launch post ready; a mailing list for launch day.

## 11. After the beta: App Store release

Submit the last beta build with the prepared listing, release in phases
over 7 days, switch the site to the App Store badge and Smart App Banner,
publish the launch post, and know how to request an expedited review.

## Progress

December 6, 2026. The structure model replaced ModernBERT and the lexical
rules ([STRUCTURE-MODEL-APP.md](STRUCTURE-MODEL-APP.md)), which reopens two
§1 items:

- **#2**: Acknowledgements now carries the Gemma notice and a link to the
  Gemma Terms of Use; the full terms text is to be added as
  `Resources/Licenses/Gemma-Terms.txt`, and App Store Connect needs a custom
  license agreement that passes on Gemma's use restrictions.
- **#7**: the bundled model is about 480 MB uncompressed (ModernBERT was
  292 MB). Measure the thinned download size again.

October 3, 2026. Done in the repository:

- **§1 code**: #1 claims fixed on the site (the welcome screen already
  matched); #2 ModernBERT license and notice in Acknowledgements; #3 privacy
  manifests in all four targets, checked against each binary's symbols; #5
  the last exported IPA has `aps-environment` `production`, Production
  CloudKit and CarPlay audio; #6 fictional-library screenshots for iPhone and
  Watch (`brand/app-store/capture.sh`); #7 measured, about 282 MB compressed,
  so the cellular prompt stays (docs/release.md; Background Assets not done);
  #8 the fast tier runs again; #9 export-compliance comments; #10 About links
  and the review prompt.
- **§2 docs**: all items, except pruning local archives and runs.
- **§4**: `verify.sh all` and `premerge.py --corpus` on the candidate.
- **§5**: the listing, TestFlight text, review notes and age-rating answers in
  `brand/app-store/metadata/`, applied by `scripts/asc_metadata.py`; App
  Privacy reasoning in docs/release.md.
- **§6**: privacy, support, press and 404 pages, Join the beta through
  `/beta`, the feature sections, Open Graph image, favicon, sitemap and
  self-hosted fonts.

Still open in §0–§6:

- **Decisions**: seller (individual or LLC); the copyright line in
  `metadata/copyright.txt` follows it.
- **Outward steps**: push `main` (deploys the site); `asc_metadata.py --apply
  --screenshots`, then App Privacy, Accessibility Nutrition Labels, price and
  US-only availability by hand; create the email forwarders.
- **§1 #4 / §3.1**: save a cktool token, promote the CloudKit schema in
  Console, confirm a TestFlight build syncs.
- **§3** two-phone, scale and Watch qualification, and **§4** device work
  (upgrade, on-device model measurement, overnight charging, limited phones,
  accessibility, the device matrix in docs/device-acceptance.md).
- **§2**: prune `ad-detection-model/runs` (21 GB) and `app/.build-release`
  (12 GB) once nothing in them is needed.

## Order of work

1. Seller decision, trademark search, docs cleanup.
2. Code fixes (§1), each its own commit.
3. Sync validation and testing (§3, §4).
4. Screenshots, listing, website, privacy policy (§5–§7).
5. Open the beta; run it to the exit criteria (§8).
6. Submit (§11).
