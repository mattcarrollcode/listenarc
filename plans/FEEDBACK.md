
Tasks

* Make this into a git repo and commit before and after addressing plan feedback and a seperate commit after completing the AI transcription & indentification benchmarks detailed in a seperate section below

Plan feedback

* I've moved everything in to the `plans` directory.
* Let's remove the actual transcript out of the service layer then: transcribe on device only: don't ditribute, only include metadata like podcast length, chapter names and timestamps and ad start/stop times
* Crazy idea: you can add youtube channels and videos to the podcast app and it will download just the audio for you with yt-dlp and transcribe and attempt to find the ads
* You said: **"Detection is just-in-time, not batch-only.** Processing must be able to run a look-ahead window in front of the playhead so a user can hit play on a fresh download immediately. Full-episode background processing is an optimization, not a prerequisite."We must start transcribing and getting chapters and ad data as soon as (or even while)the podcast episode is downloading. Its unlikely we will be able to do all the processing in real time so we must do it as soon as possible to avoid the user hearing an add (often at the top of episodes)
* "Apple's on-device LLM is unavailable on half our target fleet" let's assume it is available for now
* "The crowd layer needs a backend we swore not to run" let's skip the crowd layer for now
* Rewrite the plan completely: There is a lot of stale and not longer relevant info now that we've made a few decisions. Rewrite it like to tell a story about the app we are writing the deiciosn and trade offs as if you were telling someone new about what we are doing: make sure to progressively discole information wihtout jumping around and tell a cohesive, sensical story as well as requirements and document the deiciosn we've made while discarding irrelevant inforamtion

In parellel to the paln changes/updates: spawn a subagent to do this in parellel in a seperate folder in this repo:

* Benchmark Apple SpeechAnalyzer & Apple SystemLanguageModel: Let's take a look at the AI layer and do some experiments before we start building. Download the latest epidoes from "The indicator by planet money", "The economics of everyday things" "P1 with matt and tommy" and "the waveform (MKBHD)" . Figure out how to download & run Apple SpeechAnalyzer on this laptop the same way it would run on a iphone 17 pro with the same settings as a iphone that would be available to us and write a inturupptable script that uses the model to transcribe all podcasts to a local text file per podcast episode and the run the script. Figure out how to download and run Apple SystemLanguageModel on this laptop the same way it would run on a iphone 17 pro with the same settings as a iphone that would be available to us and write a inturupptable script that takes the text files for each episode from the AppleSpeechAnalyzer transcriptions and extract a) chapters and b) identifies ad start/stop timestamps into a local text file per podcast episode (use seperate runs of the SystemLanguageModel model if you think that would work better). write you assessment of the resulrts in a markdown in the folder with the podcast audio, transipts, and text files with the chapter and ad metadata.
