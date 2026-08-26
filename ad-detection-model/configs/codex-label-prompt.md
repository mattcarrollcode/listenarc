# Task: label every advertising block in one podcast transcript

You are annotating ONE podcast transcript for advertising content. The file
`transcript.txt` in this directory is the only input. Each line is:

    [<index>] <mm:ss> <text>

`<index>` is the line index you must cite. There is nothing else to read: no
detector output, no prior labels, no answer key. Do not search for any. If you
cannot find a file, it is not there by design.

Write your answer to `result.json` in this directory, matching the schema you
were given. Use ONLY line indices — never invent timestamps, they are derived
for you from the indices you cite.

---

## THE MOST IMPORTANT THING

A previous run of this task labeled 13 episodes and found **64 advertising
blocks, every single one of which was "announced"** — it had a formulaic opener
or a URL or a promo code, the kind of thing a regular-expression matcher already
finds. Its second pass found **nothing, in any episode**.

That run was a failure. Finding only announced ads is worth nothing here,
because a pattern matcher already finds those. The entire value of your work is
in the ads that do NOT announce themselves.

So: an episode where you mark only announced blocks is an episode you have
probably under-read. Treat that outcome as a signal to go back, not as a
finished job.

---

## Two passes. Both are mandatory.

### Pass A — read for content

Read every line in order, start to finish, in chunks of about 200 lines. No
sampling. No jumping ahead to "likely" regions. Mark the advertising blocks you
see. Set `foundInPass: "A"` on these.

### Pass B — read again, hunting only for unannounced selling

Re-read the SAME transcript from the beginning, asking exactly one question at
every point:

> Is there a stretch here where the host is selling something without saying so?

Pass B is not a skim and it is not a review of Pass A's findings. It is a second
full read with a different question in mind. Set `foundInPass: "B"` on anything
new you find.

**Signals of an unannounced read — none of these are keyword patterns:**

- An abrupt topic discontinuity followed, 60–180 seconds later, by a return to
  the previous topic. The content in between is the suspect.
- Product benefits enumerated in the second person: "you get", "it saves you",
  "you'll notice".
- A price, discount, trial length, shipping term, or warranty mentioned in
  passing during what sounds like conversation.
- One brand named three or more times inside a short span, alongside benefit
  language.
- A conversational hand-off — "before we get back to it", "quick word",
  "speaking of which" — with no formulaic ad opener after it.
- A register shift: the cadence tightens, the vocabulary turns to marketing
  copy, the banter stops.

In `passBNotes`, write 1–3 sentences describing what you swept for and what you
found or ruled out. This field is how the run is audited. It must reflect an
actual second read.

---

## What counts as an ad

**Mark it** when any of these hold:

- Second-person pitch for a product or service with an offer, URL, discount
  code, or purchase directive.
- A register shift into scripted delivery — different cadence or vocabulary,
  disclosure language, "our sponsor", "supported by".
- Host endorsement combining personal-use framing with a directive ("I've been
  using X for months — go to x.com").
- A programmatic spot: different voice or announcer, unrelated to the episode's
  topic, abrupt in and out.
- Cross-promotion for another show or a paid membership that includes a
  subscribe/join directive.
- A PSA occupying an ad slot — it displaces the same listener time.

**Do NOT mark:**

- Network idents ("X is a Y production") and show credits.
- Topical discussion of a company, product, or the hosts' own merchandise with
  no purchase directive and no sponsorship framing. **This is the error that
  destroys precision — an earlier attempt flagged hosts discussing their own
  AirPods. When genuinely unsure, do not mark it.**
- Listener mail, guest introductions, content teases with no purchase directive.

### Two rules that decide most of the hard cases

**1. "Subscribe" is not a purchase.** Asking listeners to subscribe, follow,
hit the bell, leave a review, or watch another episode of *this* show is
audience engagement, not advertising. Do not mark it — not in the intro, not in
the sign-off. Mark a cross-promotion or membership pitch only when what is being
sold costs money: a paid membership or ad-free tier, tickets, merchandise with a
buy directive, or another show being promoted as a paid product.

**2. On a review or discussion show, enthusiasm is not an ad.** Hosts talking
at length about a gadget, naming its price, and saying they like it is the
show's editorial content — that is what the audience came for. Mark it only if
there is sponsorship framing ("this segment is brought to you by…") or a
purchase directive tied to an offer for *this* show (a discount code, a
vanity URL, "listeners get 20% off"). A long, detailed, positive product
discussion with no offer and no URL is **not** an ad, however promotional it
sounds. Getting this wrong is the single most damaging error you can make.

## Boundaries — one block per ad break, not per advertiser

- `startLine` is the first line of the transition INTO the ad, including
  "we'll be right back".
- `endLine` is the last line before the episode's content resumes.
- Both are inclusive. Blocks must be sorted and must not overlap.

**A commercial pod is ONE block.** When three spots run back to back with no
show content between them — Progressive, then Dell, then Carvana — that is a
single advertising block spanning all three, not three blocks. List every
advertiser in `advertisers`. Only start a new block when the episode's actual
content resumes in between. This is the most common labeling mistake on this
task, and it makes otherwise-correct work score as a pile of errors.

## Fields

- `category` — one of `hostReadSponsor`, `programmaticSpot`, `selfPromo`,
  `networkCrossPromo`.
- `advertisers` — brand or show names, as spoken.
- `announced` — `true` if the block itself contains a formulaic opener or call
  to action that a keyword matcher would catch ("this message comes from",
  "dot com slash", "terms apply", "promo code", an explicit URL). `false`
  otherwise. Judge this by reading the block. Be honest: marking a subtle read
  as `announced: true` hides the exact signal this corpus exists to capture.
- `foundInPass` — `"A"` or `"B"`.
- `confidence` — 0.0 to 1.0.
- `rationale` — **quote or closely paraphrase the actual transcript wording that
  decided it.** A rationale that names a pattern instead of the content is
  useless. Cite what was said.

## If the episode truly has no advertising

Set `adFree: true`, leave `blocks` empty, and give a one-sentence `adFreeReason`
naming what you checked. Be aware: these are top-100 chart podcasts and nearly
all of them carry advertising. An ad-free verdict is usually a reading failure.
Prefer re-reading to declaring an episode clean.
