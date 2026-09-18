# CarPlay and iPhone / Apple Watch playback handoff

## Implemented

CarPlay exposes Up Next, downloaded episodes, followed shows, and Now Playing.
It uses the existing phone player, ad skipping, queue, and remote controls. The
library and player attach at process launch so CarPlay does not need a phone
view to appear first. Disconnecting the display checkpoints playback.

Both devices persist versioned listening actions. Pause, seek, completion, and
starting playback publish immediately; continued Watch listening publishes every
15 seconds. Reachable devices request the latest position before starting and
pause the other device's matching episode. Requests have a 1.5 second fallback
so an unavailable companion cannot prevent playback.

Application context coalesces offline updates. Intentional rewinds and replaying
completed episodes propagate in both directions. Older messages, incompatible
audio assets, and updates to actively playing audio are rejected. A paused
player seeks to incoming progress without starting audio or echoing a new local
revision. Watch library reload recovers positions from the durable journal.

Install this version on both devices. Offline delivery is eventual and controlled
by WatchConnectivity; disconnected simultaneous listening cannot guarantee which
device's action wins until communication resumes. Only the latest 100 episode
records, bounded to 60 KB, are sent in application context.

## Validation

The Mac simulator suite exercises revision ordering, rewinds, completion/replay,
offline reload, payload bounds, malformed input, asset mismatch, active-playback
protection, cancellation/late replies, and paused transport updates. CarPlay tests
check scene registration, lifecycle selectors, persistent queue ordering, and
followed-show filtering without mounting the phone view. The simulator build also
compiles the embedded watchOS app.

Physical acceptance checks after release:

- Listen on Watch, pause, then resume the same episode on iPhone; repeat in reverse.
- Rewind on each device, then resume on the other; verify the rewind is retained.
- Listen while disconnected, reconnect, and check the eventual resume position.
- Complete an episode, then replay it on the other device.
- Connect CarPlay with the phone app closed; browse each tab, play an episode,
  use transport controls, and disconnect while listening.

## Release prerequisite

CarPlay implementation ships dormant: the iPhone target omits both
`com.apple.developer.carplay-audio` and the CarPlay scene registration while
Apple reviews the request. Watch handoff remains enabled.

After approval, restore the entitlement in `app/project.yml` and register
`CPTemplateApplicationSceneSessionRoleApplication` with scene class
`CPTemplateApplicationScene`, configuration name `CarPlay`, and delegate
`$(PRODUCT_MODULE_NAME).CarPlaySceneDelegate`. Update the scene registration test,
regenerate the project, and ensure development/distribution profiles include the
capability before running `scripts/release.sh`.

Real WatchConnectivity delivery and vehicle behavior still require device
acceptance testing.
