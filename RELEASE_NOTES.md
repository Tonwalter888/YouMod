## Features

- **Picture-in-Picture captions:** Show captions in the PiP window, including Legacy PiP, with a setting to enable or disable them.
- **DeArrow titles:** Replace video titles with community-submitted DeArrow titles where available. DeArrow title and thumbnail options are grouped in SponsorBlock settings.
- **Queue search:** Search the playback and download queues by video title, channel, or video ID.
- **More interface controls:** Hide additional video actions, including Ask, comments, Thanks, Hype, remove-ads, and Report. Shorts controls can also hide Ask and channel details such as the avatar, name, Subscribe, Join, and title.
- **Fake brightness:** Gesture controls can dim the display below the system brightness minimum using an adjustable overlay.
- **Library background playback:** Improve continued playback of locally opened media when YouMod is backgrounded or the screen locks, with Picture-in-Picture support.
- **iOS 26 styling:** Add Liquid Glass styling to supported YouTube interface elements.

## Bug fixes

- Improve compatibility with recent YouTube versions, including 21.51.x, and avoid initializing hooks for selectors a YouTube build does not implement.
- Guard Liquid Glass behavior by OS availability to prevent crashes on versions earlier than iOS 26.
- Make Picture-in-Picture transitions more reliable by ignoring taps while start, stop, or restore transitions are settling.
- Improve end-of-video sleep timer detection and prevent playlist auto-advance from continuing playback after the timer fires.
- Fix Shorts playback when applying a preferred video quality, including cases where audio continued while the picture stalled.
- Make queue search, deletion, and refresh behavior safer; queue updates no longer needlessly interrupt download-queue swipe actions.
- Convert WebVTT subtitles to `mov_text` when muxing MP4 downloads.
- Ensure automatic caption settings apply correctly, including turning captions off when that option is selected.

## Build and packaging

- Publish each package build as a versioned `v<build-id>` GitHub Release instead of reusing a rolling `nightly` release; IPA packaging downloads the latest published YouMod build.
- Distinguish the product version from the per-build identifier in release titles.
- Switch the IPA packaging workflow from Cyan to Celadon.
- Standardize repository text files to LF line endings and mark the staging script executable.
