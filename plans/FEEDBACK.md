Large projects

* The ad skiping is not good enough. I thought we might be able to tweak the lexical parser to work but its clear listening to a few podcasts that it breaks at least once a podcast, sometimes more. That is unacceptable. in the third "prepare" phase is basically instant so we have some room to take some time on this but we should target ~1/2 the time of the transcription or less. We need to find a good corpus of labeled podcast ads and implement ModernBERT for ad detection. We can keep lexical around too since i haven't encountered any false positives yet.
* We need to do a UI overhaul so that the style (e.g. dark blue with organe accents) looks like the fake screenshot in the website: plans/website-mock.png
* we need to add a apple watch app that actually downloads the podcasts to the watch itself for offline use and later syncing of state with the phone but we need to do the actual podcast downloads via wifi, never bluetooth. There should be a option in settings to automatically download all the episodes in the feed to the watch and there should also be a option for every episode to send to the watch.

Features/changes

* Chapters are not surfaced in the UI at all. are they even created when a episode is processed?
* Move the individual podcast settings from the library view to the settings view. Add a button called "Podcast specific settings" that opens  view that is a list of all your subscribed podcasts, when you tap on a podcast bring up the same view as "Podcast settings" under a specifici podcast in the library. remove the "Podcast settings" from the podcast library page.
* Podcasts that have been listened to should move to the bottom of the feed and have some visual indication they have been listened to completely (or 90%+ complete to account for ads at the end or the user stopped around the credit portion). The podcast should stay there for 3 days by default and then the download and processing should be removed. The user should be able to configure this to Immedatly, 1day, 3 days, 1 week, 1 month, 1 year, and never.
* We should have a way for users to view, search and nagivate to the audio via the transcript. We can keep a very similar view to the ad edit view, where tapping on a row of text brings you to that place in the audio and starts playing. We should also incorporate chapters into this UI as well
* The ad edit/manual annotation view should default to show only the identified ads +/- 1min of audio, and +/- 1min of audio from the current playing time in the podcast (with some sort of indication this is the current playing location). All the other parts of the transcritp shoudl be compressed behind a "+" or simialr row so the user can choose to expand it. There should also be a option to full expand the transcript if the user wants to but it shouldn't be promanite in the UI
* we need proper background podcast checking for new episodes of subed podcasts, downloading podcasts, transcribing downloaded podcasts and processing chapters and ads so users have a seamless experience when they reopen the app

Bugfixes

* when there is a autodetected ad and it ends early and then the user manually annotates a segment right after the ad as a ad, there is a gap between the auto detected ad and manually annotated ad where audio plays, even if in the manual ad annotation starts right where the autodetected ad ended.
