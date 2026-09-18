# Luna reviewer-c third-pass audit

Reviewed 2026-09-17. I read the complete transcript rows for the six reviewer-b files present at the start of this pass, then inspected reviewer-a and reviewer-b only for adjudication. No detector predictions or original corpus labels were inspected. All JSON reviews are transcript-only (`basis: transcript_only`, `audio_reviewed: false`) and use `reviewed_row_ranges: [[0, len(rows)]]`.

## Per-file decisions

### r001 The Daily

- Reviewer-b correctly found the YouTube Premium creatives and the New York Times app promotion at rows 240-247.
- Reviewer-b missed the clear New York Times subscription pitch at rows 140-147 (`828.66-858.9`), which reviewer-c adds as `self_promo`.
- Reviewer-a included the return-bumper rows 122 and 222 (`We'll be right back`) in the adjacent paid spans. Reviewer-c starts at the actual paid creatives, rows 123 and 223, while preserving the direct row-derived end times.

### r006 Mick Unplugged

- The Giada/Jodzi block at rows 176-202, the gift-card/product block at rows 262-291, and the closing store/giveaway block at rows 498-515 are explicitly promotional, but the transcript has no sponsorship disclosure. Reviewer-c keeps all three as `ambiguous` rather than asserting `self_promo` or paid status. It trims reviewer-a's surrounding conversational rows 174-175, 497, and 516.
- The two Chime reads are clear host-read ads. Reviewer-c uses `host_read` for rows 203-222 and 293-313; subtype disagreement between reviewers does not affect the paid span.
- The restaurant-opening/Jodzi integration at rows 394-409 is clear guest self-promotion and remains `self_promo`.

### r008 Dateline NBC

- Reviewer-a left the body of the Dateline Missing in America trailer (rows 23-42) unlabelled and split its later CTA into a separate span. Reviewer-c treats rows 17-45 as one `network_promo`, because the narrative trailer and its listening/subscription CTAs form one promotional unit.
- Mazda, Penn Foster, and Energy Transfer boundaries follow the full source row ends.

### r014 The Dylan Gemelli Podcast

- The opening Ginfinity block is an explicit “brought to you by” sponsor message, so reviewer-c uses `sponsorship`.
- Reviewer-c ends at row 7 (`73.14`), excluding the row-8 editorial “welcome back” line that reviewer-a's timestamp accidentally crossed into.

### r021 What Happened to the McStays?

- True Crime Plus subscription spots (rows 0-2, 165-174, and 389-391) are `network_promo`.
- The ESPN/NFL spot (175-183) and FX/Hulu trailer (294-303) are also network or affiliated programming promotion, so reviewer-c keeps `network_promo` rather than reviewer-a's paid `produced` label.
- Reviewer-c includes the standalone “Tupac Shakur” title lead-in at row 291 with the following ABC programming promotion (291-293).
- Third-party product creatives (Legoland, Flexcar, Dog Stars, Mint Mobile) remain `produced`; CBC's own podcast trailer remains `network_promo`.

### r024 Habits and Hustle

- The Momentous sponsor read starts at row 3 (`5.16`), after the show identification rows 0-2; reviewer-b's row-0 start is an editorial false-positive edge. Reviewer-c uses `sponsorship`.
- The subscription appeal is rows 20-27; surrounding setup/return lines 19 and 28 remain editorial.
- Reviewer-c retains the closing subscription/listener CTA at rows 310-312 (`1081.32-1088.28`), which reviewer-a missed.

All span times in the reviewer-c JSON files were copied from the selected source row's exact `start` and `end` values, including non-rounded fractional ends.

## Remaining 18 adjudication batches

The remaining 18 inputs were reviewed on 2026-09-17 in three batches of six. I read every source transcript before deciding boundaries. For the first 12, reviewer-a and reviewer-b were inspected only after the independent transcript read; the final six had no available A/B files and were reviewed independently. No detector predictions or original corpus labels were inspected. All records remain transcript-only (`basis: transcript_only`, `audio_reviewed: false`) with full exclusive row coverage.

### r027, r030, r032, r033, r038, r039

- r027: USAA is `produced` because the transcript has commercial copy but no sponsor relationship; rows 374-377 are the MrBallen/SiriusXM `network_promo` after excluding story credits and sign-off; the missed Soma Intimates commercial at rows 380-390 is added.
- r030: the Lean segment is `host_read`, reflecting host-style copy without an explicit sponsor disclosure.
- r032: reviewer-b's opening span was overbroad. Reviewer-c separates the Ascension network opening (rows 0-2) from the later Ascension resource/self-promo (rows 10-16), excluding editorial rows.
- r033: Shopify is `host_read`; guest book/business promotion is split around editorial thanks, with the first commercial-intent portion `ambiguous` because payment is unstated and the direct guest CTA `self_promo`; the show's own CTA begins at row 634.
- r038: both book/Audible segments are `ambiguous` because payment or sponsorship is not established. Reviewer-c adds the missed guest montage at rows 64-89 and restores the full second promotion at rows 124-149.
- r039: the MeidasTouch host-delivered segment is `host_read`; no sponsorship disclosure appears in the transcript.

### r041, r042, r046, r049, r051, r053

- r041: opening show introduction rows 38-52 are editorial, and the closing CTA is separated from production credits. The two Hey Jonas/McDonald's segments explicitly say “brought to you by,” so they are `sponsorship`.
- r042: the inclusive closing show message and review/share/site CTA are retained as rows 31-37 `self_promo`.
- r046: reviewer-c adds the Spanish 7-Eleven commercial (36-40), Skin Queries network promo (245-253), and LinkedIn commercial (265-272). The Hey Jonas/McDonald's block is explicit sponsorship.
- r049: the closing Dateline next-episode teaser at rows 462-471 is `network_promo`; rows 472-478 are production credits and excluded.
- r051: the guest social/streaming CTA at rows 303-305 is `self_promo`; the final CTA ends at row 337 before the sign-off row.
- r053: Alma is `produced`, following the transcript-only evidence; its commercial copy does not establish a paid relationship. The History That Doesn't Suck trailer is `network_promo`.

### r061, r064, r074, r085, r090, r091

- These six had no A/B review files and were independently reviewed from the complete transcripts.
- r061 contains repeated Momentous, Granola, Mindstone, Square, show, and book segments. The later Square block is `sponsorship` because it explicitly says support comes from Square; the other first-person commercial segments are `host_read` and show/book CTAs are `self_promo`.
- r064 contains Storyblocks, Cash App, Factor, Upwork, newsletter, and closing community/share CTAs; the interview and guest-company discussion remains editorial.
- r074 contains produced Kalshi, DeleteMe, Ethos, My Patriot Supply, and repeated Kalshi creatives. Daily Wire live/movie material is split into `network_promo`, with its subscriber membership CTA as `self_promo`.
- r085 has only the Bible Recap video-resource/subscription/follow CTA at rows 64-72; the rest is commentary.
- r090 contains Storyblocks, Cash App, Factor, Upwork, and Founder Story newsletter promotion; the remainder is interview content.
- r091 contains premium/app CTAs plus Nature Sunshine and OneSkin host reads; the story itself is editorial.

## Structural validation

Every reviewer-c file validates against `quality.machine_review.validate_review`, including source asset hashes, exact source-row timestamps, non-overlapping spans, and `reviewed_row_ranges` in the required exclusive form `[[0, len(rows)]]`. The earlier reviewer-b inclusive-range issue is not present in reviewer-c. No application or source code was changed.
