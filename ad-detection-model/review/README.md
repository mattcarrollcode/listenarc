# Audio-review rubric

Use the exact downloaded asset and its attached ASR transcript. RSS enclosures can
change inserted advertising; a different download of the same episode is not
interchangeable. Listen to the audio, not only the text.

1. Mark paid host-read ads, produced spots and explicit sponsorships separately
   from self-promotion, network promotion, editorial discussion and quoted ads.
   A brand name or one sentence alone does not establish a paid ad. A genuinely
   brief sponsorship remains an ad.
2. Include the entire commercial message: sponsor introduction, lead-in that belongs
   to the promotion, offer, call to action, required disclosure and return transition
   when that transition belongs to the ad. Do not swallow adjacent program speech.
3. Listen before and after each edge. Record measured seconds and honest uncertainty
   intervals. Do not snap every edge to coarse transcript rows. Use a shared break ID
   for adjacent ads in one break, but keep any intervening editorial speech separate.
4. Review the whole episode, including regions with no detector suggestions. Silence
   about a prediction is not confirmation. An unreviewed region is not a negative.
5. Mark unresolved cases ambiguous and explain them. Resolve them with another
   reviewer before evaluation. Do not manufacture confidence for unclear transitions.
6. Sign only work actually reviewed by the named person. Development, calibration
   and test need independent second review and disagreement adjudication. The UI
   records reviewer declarations; it cannot independently certify a person's work.
7. Keep held-out evaluation blind to candidate predictions. Do not use test errors
   to retune the same candidate. Collect a new future holdout for another release.

For audible-join review, compare the actual last audible program audio before a skip
and first audible program audio after it, without showing model identity. Assess
clipped speech, retained ad audio, unnatural joins and lost context separately.
Timestamp overlap metrics do not replace listening.

The local web tool reads files selected by the reviewer and exports JSON. Work stays
in browser memory until exported; keep backups between review sessions. Serve with
`python3 -m http.server 8769 --bind 127.0.0.1 --directory review/web/dist` from
`ad-detection-model/`. Import signed/draft exports with `python -m quality.review`.
