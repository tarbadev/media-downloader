# Media Downloader

A tiny Mac app for downloading YouTube videos and music, made for non-technical users: paste a link, choose
**Audio** or **Video**, click **Download**. It's a friendly front end for [yt-dlp](https://github.com/yt-dlp/yt-dlp).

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
  into the chosen folder. Each mode remembers its own folder.
- A video link that happens to include `&list=…` downloads just that video.
- The link is pre-filled from the clipboard.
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
3. Pick **Audio (MP3)** or **Video**, click **Download**. When it's done, click **Show in Finder**.

## Releasing a new version

```bash
git tag v1.2.0 && git push origin v1.2.0
```

The [Release workflow](.github/workflows/release.yml) builds both architectures (fetching the latest yt-dlp,
ffmpeg and deno) and publishes the release. Installed copies update themselves.

## Building locally

Requires Xcode or the Command Line Tools.

```bash
./build.sh                  # Apple Silicon
ARCH=x86_64 ./build.sh      # Intel
ARCH=universal ./build.sh   # both in one (bigger)
```

Output: `dist/Media Downloader.app` and `dist/Media-Downloader-<arch>.zip`. Local builds are version `0.0.0`, so
they replace themselves with the latest release on first launch (set `UPDATE_REPO=` to disable that).
Third-party binaries are cached in `vendor/`; delete it to fetch fresh copies.

## Troubleshooting

- **Downloads suddenly fail:** quit and reopen the app while online. That updates yt-dlp.
- Files the app manages live in `~/Library/Application Support/Media Downloader/`. Deleting that folder resets
  yt-dlp to the version bundled in the app.
- Testing from a terminal:
  `"dist/Media Downloader.app/Contents/MacOS/MediaDownloader" -autostartURL "<link>" -mode video -folder.video /tmp/test`
  starts a download right away and prints the result.

## Credits

Bundles [yt-dlp](https://github.com/yt-dlp/yt-dlp) (Unlicense), [FFmpeg](https://ffmpeg.org) static builds by
[Martin Riedl](https://ffmpeg.martin-riedl.de) (GPL) and [Deno](https://deno.com) (MIT). Use it to download
content you have the right to download.
