# ListenArc UI overhaul and brand identity

## Goal

ListenArc needs a look and feel of its own, and its everyday screens need to
be calm, legible, and quick to act on. The app makes two promises: you hear
the show, not the ads, and the work happens on your phone. Both should be
visible in every screen, in the icon, and in the App Store listing.

The visual proposal is the
[ListenArc Redesign board](https://claude.ai/code/artifact/20b1cf8f-ceb4-47be-a480-1c8c0254c3b1).
It shows the palette, type, icon, components, and screen mockups this plan
builds.

## What's wrong today

The evidence is simulator screenshots from September 14, 2026, and the view
code.

- **No identity.** The tint is the system default, and there are no color
  sets or custom type. The icon is a glossy gradient illustration: an orange
  "L" with bars and a glowing dot on navy. Nothing in the app echoes it, and
  `ListenArcLogo` is the same image.
- **Errors interrupt.** `RootView` shows a blocking alert for
  `pipeline.lastError`, even for background conditions nobody can act on. At
  launch on the simulator, "On-device speech models aren't available here"
  covers the Library.
- **Status reads like engineering output.** Rows in Queue, Show, Episode, and
  Player carry three progress bars (Download, Transcribe, Find ads) with ETAs
  and "done" or "—". The Queue header says "Preparing 5 episodes · about 25s"
  when three of them have failed for good.
- **Flat hierarchy.** There are 64 `.caption` uses, and rows stack four lines
  of small grey text. Status colors are ad hoc: green means queued, played,
  ready, and done; orange means ads and failures; red means a stage error.
- **Ambiguous and risky controls.** A Feed row carries a disclosure chevron, a
  play button, and a queue glyph. A green check means "queued" there and
  "played" elsewhere. Swiping the mini player down stops playback.
- **Two transcript screens.** "Transcript & chapters" (`TranscriptView`) and
  "Ads and transcript" (`AnnotationView`) show the same text, and the player
  links to each of them twice, from the toolbar and from rows.
- **The signature feature is small.** The ad timeline is a 6 pt bar with
  orange blocks, and a skip announces itself only in a caption toast.
- **Settings are written for the developer.** "Detector lexical-v3", "Skip
  model-detected ads", model and policy versions, diagnostics, and background
  history sit beside everyday settings.
- **No first run.** A new install opens on an empty Library that says "Search
  above".

## Brand

### The idea: the arc over the ad

Every episode is a line through time. ListenArc lifts the playhead over the
ads and sets it down where the show resumes. That arc is the brand:
- It is the mark and the icon.
- It is the readiness indicator: three arcs close into a ring as an episode
  downloads, transcribes, and has its ads found.
- It is the one animation that matters: the playhead hopping over a hatched
  ad block on the timeline.

An ad is never drawn as an error. It is hatched, like a passage struck from a
transcript.

### Mark and app icon

- **Mark.** A baseline with a hatched block on it, and a highlighter-yellow
  arc taking off before the block and landing after it with a round cap. It
  reads at 29 pt because the arc carries it alone; the hatching is detail.
- **Wordmark.** "ListenArc" set in Literata Display Semibold, tracked −1%.
  The lockup puts the mark on the left, sized to the cap height × 1.6.
- **App icon.** Built in Icon Composer as a layered `.icon`: the ink ground,
  the baseline and block, and the arc as its own layer, so iOS 26 can give
  the arc depth in the Clear and Tinted appearances. The variants:
  - Default: ink ground, yellow arc.
  - Dark: near-black ground, yellow arc.
  - Tinted: luminance-only.
  - Clear.
- **Alternate icons**, in Settings → Appearance: Paper (ink arc on paper),
  Highlighter (ink arc on yellow), and Classic (the current icon, for anyone
  attached to it).

### Color

A small palette with fixed roles. The accent is a highlighter: on paper it
is always a surface, never text; on ink it can be a stroke.

| Role | Light | Dark | Use |
|---|---|---|---|
| Ink | `#1B1F4B` | `#0F1233` (ground) | Brand ground, primary text on paper |
| Paper | `#F4F5F9` | `#171A42` (surface) | Light ground; dark raised surface |
| Highlighter | `#F5D63D` as a wash | `#F5D63D` | The arc, the current transcript line, the dark-mode tint |
| Fountain | `#3441B5` | — | Light-mode tint: buttons, links, toggles |
| Graphite | `#5D627E` | `#A6AAC8` | Secondary text (5.5:1 and 8:1 on their grounds) |
| Hatch | `#C9CCDB` | `#3A3F72` | Ad blocks, dividers, rings still waiting |
| Attention | `#93590F` | `#E6A547` | "Couldn't prepare", needs a retry |
| Problem | `#C23B30` | `#F07A6E` | Destructive actions and real errors only |

- Measured contrast: Ink on Paper 14.3:1; Fountain on Paper 7.5:1;
  Highlighter on Ink 10.8:1. Highlighter on Paper is 1.3:1, which is why it
  is only ever a wash there.
- "Ready" has no color of its own. It is the filled readiness ring: ink with
  a highlighter arc in light mode, and the reverse in dark mode. Green no
  longer means four different things.

- Every role is a color set in `Assets.xcassets`, with Any, Dark, and
  High Contrast appearances. Nothing in a view uses a literal color.
- The player takes its ground from the artwork: the dominant color, darkened
  toward ink until it holds white text at 7:1.

### Type

| Role | Face | Where |
|---|---|---|
| Display | Literata (opsz 60–72, 600) | Large titles, the player's episode title, first run, share cards |
| Reading | Literata (opsz 12–18, 400) | Transcripts and show notes |
| Interface | SF Pro (system) | Everything you tap: rows, buttons, settings |
| Data | SF Mono (`.monospaced`) | Timestamps, durations, speeds, counts |

- Literata is bundled (OFL), subset to Latin since the app is English-only.
  Every custom style goes through `Font.custom(_:size:relativeTo:)` so it
  follows Dynamic Type. Large navigation titles use it through
  `UINavigationBarAppearance` with `UIFontMetrics`.
- The scale is SF Pro text styles, with one rule: each row has exactly one
  line in a primary style. Metadata is one SF Mono line, like
  `52 min · 3 ads · 9 ch`, not a stack of captions.

### Iconography

- SF Symbols throughout, at one weight (medium) per context.
- Six custom symbols, exported as symbol templates with three weights and
  three scales:
  - `arc.skip`: the mark as a glyph, used for skip settings and the skip toast.
  - `ready.ring`: the readiness states.
  - `transcript`: lines with one highlighted.
  - `chapter.ticks`
  - `upnext`: stacked lines with a small arc.
  - `time.back`: an arc closing on a clock, for the time-saved stat.
- `wand.and.sparkles` for Prepare is retired. Preparing is not magic, and the
  ring says what it does.

### Motion and haptics

- **The skip.** When an ad is skipped, the playhead rises along an arc over
  the hatched block (0.45 s, spring), and the toast "Skipped 1:32 of ads ·
  Undo" rises with a light impact haptic. With Reduce Motion, the playhead
  moves and the toast fades.
- **Ready.** When an episode becomes ready while on screen, its three arcs
  close into a ring (0.3 s). There is no haptic, because readiness is silent
  by design.
- Nothing else animates beyond system transitions.

### Voice

Plain, specific, calm, and written from the listener's side:
- "Ads we found", not "Detected — engine output".
- "Ads", not "Find ads".
- "3 couldn't be prepared · Retry", not "Preparing 5 episodes · about 25s".
- "Transcription needs Apple's on-device speech models. Preparation resumes
  when they're installed." shows as an inline notice, not a modal alert.
- Keep what already works: "Paused — continues while charging or when you
  open ListenArc".

## Design system in code

A `Views/DesignSystem/` folder that every screen draws from:
- `Palette.swift`: typed accessors for the color sets (`Color.ink`,
  `.highlighter`, `.graphite`, …) and the artwork-tinted player ground.
- `Typography.swift`: `Font.display`, `.reading`, `.meta`, and the large-title
  appearance.
- `Metrics.swift`: an 8 pt spacing scale, row heights, and corner radii
  (artwork 12, 16, and 22 by size; continuous corners).
- Components:
  - `EpisodeRow`: artwork, show eyebrow, one-line-style title, meta line, and
    `ReadyRing`, with swipe actions. It replaces the four row variants in
    Feed, Queue, Show, and Search.
  - `ReadyRing`: not prepared, queued, preparing (three arcs filling in
    order), ready, and couldn't prepare. Its VoiceOver label reads like
    "Ready: 3 ads, 9 chapters".
  - `ArcTimeline`: chapter ticks, hatched ad blocks, the skip arc, and the
    playhead. It keeps today's rule that only the playhead layer observes the
    0.25 s clock.
  - `GlassControl`: circular and capsule controls on `.glassEffect()`.
  - `Notice`: the inline replacement for the error alert.
  - `EmptyState`: the arc motif plus one sentence and one action.
  - `SkipToast`

## Information architecture

- The tabs become **Up Next** (home), **Latest**, **Library**, and **Search**
  (`Tab(role: .search)`). Settings moves to a toolbar button on Library.
- `startTab` migrates to the new tags, so the stored value lands on the tab
  that replaced the old one.
- The mini player stays in `tabViewBottomAccessory`, and the tab bar
  minimizes on scroll (`.tabBarMinimizeBehavior(.onScrollDown)`).
- Swiping the mini player down no longer stops playback. Stop moves to a
  long-press menu.

## Screens

- **Up Next** (replaces Queue):
  - A readiness line: "All 4 ready · 3 h 12 min · 11 ads to skip", or which
    ones are preparing or couldn't be prepared, with Retry.
  - The next episode is shown larger, then the rest as `EpisodeRow`s with
    drag to reorder.
  - A quiet footer: "Saved 41 min of ads this week".
- **Now Playing**:
  - An artwork-tinted ground, artwork at 300 pt, and the title in Literata
    Display.
  - The `ArcTimeline` at 44 pt tall, with a chapter chip and previous/next
    buttons, then −15, a glass play/pause, and +30.
  - A glass toolbar for speed (a sheet with 0.1× steps), sleep timer,
    AirPlay, and transcript.
  - Swipe up for the live transcript, set in Literata, with the current line
    in a highlighter wash, the way Music shows lyrics.
- **Transcript** merges `TranscriptView` and `AnnotationView` into one
  reading surface:
  - Chapters are headings, with a mono timestamp.
  - Ads collapse into hatched bands: "Ad · 1:32 · skipped", with "Not an ad".
  - Select lines, then "Mark as ad" from the bottom bar.
  - The chapter index is a sheet.
- **Episode:**
  - A header with the title, date, and `ReadyRing` summary.
  - Play and queue as two glass buttons.
  - Show notes set in Literata.
  - Reprocess moves to the ⋯ menu, with the existing confirmations.
- **Latest** (replaces Feed): `EpisodeRow`s grouped by day. Played episodes
  move into a collapsed "Played" group instead of fading to 50%.
- **Library:** a grid of shows, each with a count of new and ready episodes.
  Settings sits in the toolbar.
- **Show:**
  - A large artwork header with the title in Literata and the author.
  - The show's settings behind one button.
  - The episodes as `EpisodeRow`s.
- **Search:** results as rows with a single Follow button, plus Popular and
  Import OPML when the field is empty.
- **Settings**, grouped by what people recognize:
  - Playback: speed, skip intervals, skip ads.
  - Preparation: the queue and charging settings.
  - Storage
  - Appearance: the app icon.
  - Subscriptions: import and export OPML.
  - About
  - Detector, model, diagnostics, and background history move to
    **Advanced**, at the bottom.
- **First run**, three screens:
  1. "Podcasts, minus the ads", with the skip arc animating on a timeline.
  2. "It all happens on your iPhone": transcription and ad finding are on
     device.
  3. Add shows: search, Popular, or Import OPML. Then the choice to prepare
     queued episodes automatically, which is on by default.
- **Empty and error states:**
  - Every empty screen has an `EmptyState` with one sentence and one action.
  - Background errors become `Notice`s on the screen they affect and states
    on the episode.
  - Alerts are kept only for actions the person just took that failed.

## System surfaces

- The app icon variants and alternate icons above.
- **Widgets**, a new WidgetKit extension:
  - Up Next, small and medium: the next episode, its `ReadyRing`, and play
    through an App Intent.
  - A Lock Screen widget: "4 ready · 11 ads to skip".
- **Share a quote.** Selecting transcript lines offers a share card: the
  quote in Literata on ink, with the show, episode, timestamp, and mark.
- **App Store:** six screenshots on the brand grid (Up Next, the skip moment,
  the transcript, on-device privacy, Library, widgets) and a 20-second
  preview of the skip.
- There are no Live Activities, consistent with silent background
  preparation. Now Playing on the Lock Screen stays the system's.

## Accessibility

- Text meets 4.5:1 contrast, and 3:1 for large text and glyphs, in both
  themes and in High Contrast. Highlighter is never text on paper.
- Dynamic Type works up to AX5. `EpisodeRow` reflows to put the artwork above
  the text at accessibility sizes, and the player stacks its controls.
- VoiceOver:
  - `ReadyRing` and `ArcTimeline` have labels and values.
  - The timeline is adjustable, with a rotor for chapters and ads.
  - Transcript ad bands announce their duration and state.
- Reduce Motion and Reduce Transparency are honored. With Reduce
  Transparency, glass falls back to solid ink or paper surfaces.

## Work, in order

1. **Foundations.**
   - Color sets, `Palette`, `Typography`, and `Metrics`.
   - Bundle Literata: `UIAppFonts` in `project.yml`, and the OFL license in
     Settings → About.
   - Set the accent color, which drives the tint.
   - The large-title appearance.
   - No screen changes yet, except the global tint and titles.
2. **Mark and icon.**
   - Draw the mark as vector masters (SVG) in `brand/identity/`.
   - Build the `.icon` in Icon Composer with the default, dark, tinted, and
     clear appearances.
   - Add the alternate icons through
     `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES`.
   - Replace `ListenArcLogo` with the lockup.
3. **Components.** `EpisodeRow`, `ReadyRing`, `ArcTimeline`, `GlassControl`,
   `Notice`, `EmptyState`, and `SkipToast`. Each has previews over fixture
   episodes in every state, both themes, and AX5.
4. **Now Playing and the mini player.**
   - Rebuild `PlayerView` on `ArcTimeline` and `GlassControl`, with the
     artwork-tinted ground, the speed sheet, and the sleep timer.
   - Build the live transcript panel.
   - Implement the skip motion and haptic.
   - Remove the stop-on-swipe gesture.
5. **Up Next, Latest, Library, Show, and Search.**
   - Restructure the tabs with the `startTab` migration.
   - Adopt `EpisodeRow` everywhere.
   - Fix the readiness summary so failed episodes are counted as couldn't
     prepare, not as preparing.
   - Add the time-saved stat, which counts the seconds each skip saves.
6. **Transcript merge.** Build one reading and marking surface that replaces
   `TranscriptView` and `AnnotationView`, keeping today's selection and
   marking behavior and its training-record hooks.
7. **Episode, Settings, first run, and errors.**
   - Slim down `EpisodeDetailView`.
   - Regroup Settings, with an Advanced section.
   - Add the three first-run screens.
   - Replace the `lastError` alert with `Notice`s and episode states.
8. **System surfaces.** Widgets, the share card, and the App Store
   screenshots and preview.
9. **Audit and polish.**
   - Contrast in both themes and in High Contrast, AX5, VoiceOver, Reduce
     Motion, and Reduce Transparency.
   - Performance: the player body must not rebuild per tick, and lists must
     scroll at 120 Hz on a 6,000-episode library.

Each step ships on its own. After step 1 the app looks different without
changing behavior; steps 4–7 each replace one screen family.

## Tests (new logic only)

- Readiness summary: ready, preparing, and couldn't prepare, including the
  failed-counted-as-preparing case.
- Time-saved accounting: a skip adds its duration once, and an undone skip
  subtracts it.
- The `startTab` migration to the new tab tags.
- The transcript merge keeps annotation behavior. The existing annotation
  tests move to the new view model.

Visual review is done through SwiftUI previews and screenshots, not snapshot
tests.

## Acceptance

- Side-by-side before/after screenshots of every main screen, in light and
  dark, at the default size and at AX5, and with Increase Contrast.
- A VoiceOver pass of Up Next, Now Playing, and Transcript, finished without
  sight of the screen.
- The icon is legible at 29 pt on light and dark wallpapers, and in the
  tinted and clear appearances.
- No modal alert appears for background work.
- The existing test suite passes. The player, transcript, and 6,000-episode
  feed hold their current performance.

## Decisions for you

1. **Icon direction:** the arc over the ad (recommended), a monogram, or a
   refined version of today's icon.
2. **Up Next as the home tab**, with Settings moving into Library.
3. **Literata bundled** (about 1 MB before subsetting), or Apple's system
   serif (New York), with no bundle cost and less of our own voice.
4. **The time-saved stat**: shown in Up Next, or only in Settings → About.

## Out of scope

- iPad and Mac layouts. They come after the iPhone design settles.
- Languages other than English. The app is English-only by decision.
- New features beyond the ones this redesign needs: the time-saved stat, the
  sleep timer, widgets, and the share card.

## Implementation status (September 14, 2026)

All nine steps are implemented. The four decisions went with the
recommendations: the arc icon, Up Next as home, Literata bundled, and the
time-saved stat in Up Next.

**Built**

1. **Foundations.**
   - Color sets for every role in `app/Shared/Brand.xcassets`, generated by
     `brand/identity/make_brand_assets.py`, with light, dark, and high-contrast
     appearances.
   - `Palette`, `Typography` (three static Literata instances subset to Latin,
     about 95 KB each, with Dynamic Type through `relativeTo:`), and `Metrics`.
   - The accent color, and large titles in Literata Display.
   - The launch screen uses the Ground color.
2. **Mark and icon.**
   - SVG masters in `brand/identity`.
   - `render_icons.sh` renders the default, dark, and tinted icons.
   - Alternate icons: Paper, Highlighter, and Classic (the old icon), chosen
     in Settings → Appearance → App icon.
   - The unused `ListenArcLogo` image is gone.
3. **Components** in `Views/DesignSystem`: `Readiness` (the one state mapping),
   `ReadyRing`, `EpisodeRow`, `ArcTimeline` (with the hop animation), `Notice`,
   `EmptyState`, `SkipToast`, and the filled button styles. `ArcMark`, `Hatch`,
   and `SkipDemo` live in `app/Shared`.
4. **Now Playing.**
   - An artwork-tinted ground and the arc timeline with a dashed preview of
     the next skip.
   - A glass play control and a chapter chip.
   - A glass toolbar for speed (a sheet in 0.1× steps), the sleep timer
     (minutes or end of episode), AirPlay, chapters, and the transcript.
   - A live transcript card below the controls.
   - Each skip gives a light haptic and adds to the time-saved stat.
   - The mini player opens on tap and stops only from its long-press menu.
5. **Tabs.**
   - Up Next is home, with Latest, Library, and Search (`Tab(role: .search)`).
   - `startTab` migrates to `selectedTab`.
   - One `EpisodeRow` everywhere.
   - The Up Next summary counts failures as "needs a retry", with Retry.
   - Latest groups by day and gathers played episodes into one group.
   - Library shows ready and new counts, with Settings and Add in its toolbar.
6. **Transcript.** One screen replaces `TranscriptView` and `AnnotationView`:
   - Chapter headings, and the current line in a highlighter wash.
   - Ads collapse into hatched bands with Not an ad.
   - Select turns on Ads we found, line selection, Mark as ad, and Share
     quote, which renders a card in Literata on ink.
   - Marking keeps its annotation and training-record behavior.
7. **Episode, Settings, first run, errors.**
   - The episode screen: header, Play and Up Next, a readiness card with
     steps on demand, the transcript link, show notes, and reprocessing in ⋯.
   - Settings regrouped, with an Advanced section for detector and model
     switches, diagnostics, and background history.
   - Three first-run screens.
   - Background errors show as a dismissible notice instead of a modal alert.
8. **System surfaces.**
   - `ListenArcWidgets`: Up Next as small and medium Home Screen widgets, and
     rectangular, circular, and inline Lock Screen widgets.
   - They read a snapshot the app writes to the `group.app.listenarc` app
     group.
   - Five App Store screenshots composed by `brand/app-store/compose.sh`.
9. **Audit.**
   - Every screen was captured in light, dark, and AX5 text on the simulator.
   - Fixes from that review: the not-prepared ring's contrast, Up Next
     reflowing at AX5, and the tint set explicitly at every sheet boundary.
     The asset catalog's global accent did not reach presented sheets.

**Where it differs from the plan**

- **App icon.** It ships as an asset-catalog icon set with dark and tinted
  PNGs rather than a layered Icon Composer `.icon`. Icon Composer is an
  interactive tool, and the SVG masters are ready for it.
- **Custom glyphs.** They are template SVG image sets, not SF Symbols
  templates with three weights and three scales.
- **Timeline accessibility.** It uses custom actions (next chapter, previous
  chapter, skip past the next ad) rather than a rotor.
- **Widget playback.** A widget opens the app and plays through
  `listenarc://up-next/play`, rather than playing in the background through
  an App Intent.
- **No widget App Store screenshot.** A widget has to be placed on a Home
  Screen by hand before it can be captured.
- **App Store screenshots use simulator data.** The simulator can't
  transcribe, so its queue shows "Couldn't prepare". Recapture Up Next and
  Library from a real library before submitting; `compose.sh` takes any
  directory of captures.

**Verification**

- 227 tests, 0 failures (2 device-only benchmarks skipped), and no compiler
  warnings, including the widget extension.
- New tests in `RedesignLogicTests`:
  - The readiness summary, including the failed-counted-as-preparing case.
  - Time-saved accounting.
  - The tab migration.

**Still to check on the phone**

- The Literata rendering and Liquid Glass on a real display.
- Alternate icons, which need a Home Screen.
- The widgets. The first device build must provision the app group, which
  automatic signing does through `-allowProvisioningUpdates`.
- A VoiceOver pass of Up Next, Now Playing, and Transcript.

## Sources

- [Human Interface Guidelines: App icons](https://developer.apple.com/design/human-interface-guidelines/app-icons)
- [Icon Composer](https://developer.apple.com/icon-composer/)
- [Applying custom fonts to text](https://developer.apple.com/documentation/swiftui/applying-custom-fonts-to-text)
- [Creating custom symbol images for your app](https://developer.apple.com/documentation/uikit/creating-custom-symbol-images-for-your-app)
- [Literata on Google Fonts (OFL)](https://fonts.google.com/specimen/Literata)
