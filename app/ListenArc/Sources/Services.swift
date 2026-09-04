// Feed and network responsibilities live in focused files under Sources/Feeds.
// This compatibility source remains in the target so generated projects that
// still reference Services.swift continue to build during the source split.

// Downloads go through `BackgroundDownloader` (Sources/BackgroundWork.swift)
// so they survive app suspension and termination.
