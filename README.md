# Media Downloader

A tiny Mac app for downloading YouTube videos and music, made for non-technical users: paste a link, choose
**Audio** or **Video** and a folder, click **Add to Queue**. Add as many as you like; they download one after
the other, or several at once. It's a friendly front end for [yt-dlp](https://github.com/yt-dlp/yt-dlp).

**The queue**: every link is a row showing its title, Audio/Video, the folder it goes to (the album folder once
it's done), live progress ("Song 3 of 31 · Escargot", "Converting for Mac") and the result. Rows can be
cancelled, retried, removed, or shown in Finder (double-click). **Parallel downloads** (1–6, in the footer)
sets how many run at the same time. The queue is saved: it's still there after quitting, and downloads
interrupted by quitting pick up where they left off on the next launch.

**Audio (MP3)**: highest-quality audio converted to MP3 (VBR V0), with title/artist/album/track tags and cover art.

**Video (MP4)**: always the highest resolution and frame rate available (up to 4K/8K), saved as an `.mp4`
that plays in QuickTime, Photos, iPhone and over AirPlay:
- When YouTube has a Mac-native stream (H.264, typically up to 1080p), it's used as-is. No conversion.
- 1440p/4K only exist as VP9/AV1, which Macs can't play natively. Those are converted to HEVC with the Mac's
  hardware encoder at a slightly higher bitrate than the source (visually lossless). Roughly 2× faster than
  real time for 4K on Apple Silicon.
- SDR is preferred over HDR when both exist.
- Chapters, title/description metadata and the thumbnail are embedded.

Both modes:
- Albums & playlists go into their own folder with numbered items (`01 - Title.mp3`); single items go straight
  into the chosen folder. Each mode remembers its own default folder; each queued link keeps the one it was
  added with.
- A video link that happens to include `&list=…` downloads just that video.
- The link is pre-filled from the clipboard; links can also be dragged onto the window.
- Everything is bundled (yt-dlp, ffmpeg, deno). Nothing else to install.

## Staying up to date (automatic)

- **yt-dlp** updates itself every time the app opens (YouTube breaks old versions every few months).
- **The app** checks this repo's [latest release](../../releases/latest) at launch. If there's a newer one, it
  downloads it in the background and replaces itself; the new version runs the next time it's opened (or
  right away with **Restart now** in the window's footer).
  This requires the app to be in a folder the user can write to: `/Applications` for an admin account (the
  default on a personal Mac).

## Install (one time)

1. Download the zip from the [latest release](../../releases/latest):
   `Media-Downloader-arm64.zip` for Apple Silicon (M1/M2/M3/M4…), `Media-Downloader-x86_64.zip` for Intel.
   ( → About This Mac: "Chip: Apple M…" = Apple Silicon, "Processor: Intel" = Intel.)
2. Unzip it and drag **Media Downloader** into **Applications**.
3. The app isn't signed with an Apple Developer ID, so macOS blocks it the first time. In Terminal, run:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Media Downloader.app"
   ```
   (Or: try to open it, then System Settings → Privacy & Security → **Open Anyway**.)
4. Open it once while online (first launch takes ~15 s while it sets up). Drag it to the Dock.

## Using it

1. Copy the link of a video, song, album or playlist (Share → Copy link).
2. Open Media Downloader. The link is usually already filled in (otherwise click **Paste**).
3. Pick **Audio (MP3)** or **Video** and the folder, click **Add to Queue** (or press Return). Repeat for as
   many links as you want.
4. When a row shows ✓, click its magnifying glass (or double-click it) to see the files in Finder.

## Releases are automatic

**Before a push to `main` leaves your Mac**, the [pre-push hook](.githooks/pre-push) builds the app and runs
the whole test suite, including real YouTube downloads, and aborts the push if anything fails (a few
minutes; `git push --no-verify` skips it). Enable it once per clone:

```bash
git config core.hooksPath .githooks
```

The YouTube tests run there because YouTube blocks GitHub's machines ("Sign in to confirm you're not a bot").

**Then** every push to `main` runs the [CI workflow](.github/workflows/ci.yml) on a macOS runner:

1. Builds the app for Apple Silicon (fetching the latest yt-dlp, ffmpeg and deno).
2. Runs the unit and integration tests (`Tests/MediaDownloaderCoreTests`).
3. Runs the end-to-end tests against the built app (`Tests/EndToEndTests`), except the YouTube downloads:
   bundle contents and signature, first launch, error messages, yt-dlp self-update, and the app updating
   itself from a local fake release.
   (The pre-push hook additionally runs the YouTube ones: single songs, albums, 4K conversion, cancel, a mixed
   parallel queue, and quitting mid-download.)
4. Builds for Intel and runs the bundle and launch checks on it (through Rosetta).
5. If everything passed, tags the next version and publishes the GitHub release. Installed apps update
   themselves from it.

The version goes up by a patch (`1.0.1` → `1.0.2`) by default. Put `[minor]` or `[major]` in the commit
message for a bigger bump, or `[skip release]` to test without releasing. Pull requests are tested, never
released. Pushes that only change Markdown files don't run CI.

## Building and testing locally

Requires Xcode.

```bash
./build.sh                  # Apple Silicon → dist/arm64/Media Downloader.app
ARCH=x86_64 ./build.sh      # Intel         → dist/x86_64/Media Downloader.app

swift test --filter MediaDownloaderCoreTests                                   # unit + integration (~10 s)
APP_PATH="dist/arm64/Media Downloader.app" swift test --filter EndToEndTests   # end-to-end (~2 min)
```

End-to-end tests skip themselves without `APP_PATH`; `E2E_YOUTUBE=0` skips the YouTube downloads and
`E2E_NETWORK=0` everything that needs the internet.
In CI, `REQUIRE_ALL_TESTS=1` turns every skip into a failure so nothing goes untested before a release.

Local builds are version `0.0.0`, so if opened normally they replace themselves with the latest release
(build with `UPDATE_REPO=` to disable that). Third-party binaries are cached in `vendor/`; delete it to fetch
fresh copies.

The code is split into `Sources/MediaDownloaderCore` (all the logic: the download queue and jobs, yt-dlp/ffmpeg
commands, output parsing, conversion, updates) and `Sources/MediaDownloaderApp` (the SwiftUI window). Queue
tests drive a fake yt-dlp script, so they run offline in seconds. The app's test-only launch
arguments are documented in `Sources/MediaDownloaderApp/TestHooks.swift`.

## Troubleshooting

- **Downloads suddenly fail:** quit and reopen the app while online. That updates yt-dlp.
- Files the app manages live in `~/Library/Application Support/Media Downloader/`. Deleting that folder resets
  yt-dlp to the version bundled in the app.
- Testing from a terminal:
  `"dist/arm64/Media Downloader.app/Contents/MacOS/MediaDownloader" -autostartURL "<link>" -mode video -folder.video /tmp/test`
  queues a download right away and prints the result; add `-snapshot /tmp/window.png` to save a picture of the
  window after 5 s. All test arguments are listed in `Sources/MediaDownloaderApp/TestHooks.swift`.
- The saved queue lives in `~/Library/Application Support/Media Downloader/queue.json`.

## Credits

Bundles [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense), [FFmpeg](https://ffmpeg.org) static builds by
[Martin Riedl](https://ffmpeg.martin-riedl.de) (GPL) and [Deno](https://deno.com) (MIT). Use it to download
content you have the right to download.
