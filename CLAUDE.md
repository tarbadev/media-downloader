# CLAUDE.md

A macOS SwiftUI app (macOS 13+, Swift 5.9 package, no Xcode project) that wraps yt-dlp + ffmpeg for a
non-technical user. Features, install, release flow and troubleshooting are in README.md; this file covers
what you need to work on the code safely.

## Layout

- `Sources/MediaDownloaderCore`: all logic, fully unit-testable. `Downloader.swift` (yt-dlp arguments and output
  parsing), `DownloadJob.swift` (one download: yt-dlp, then HEVC/AAC conversion), `DownloadQueue.swift`
  (persisted queue, parallelism), `Converter.swift`, `ProcessRunner.swift`, `Tools.swift` (yt-dlp install and
  self-update), `Updates.swift` (app self-update), `Text.swift` (link detection, friendly errors).
- `Sources/MediaDownloaderApp`: the SwiftUI window plus `AppModel`, `AppUpdater` and `TestHooks` (test-only
  launch arguments, all documented there).
- `Tests/MediaDownloaderCoreTests`: unit and integration tests. `QueueTests` drive a fake yt-dlp bash script
  (`fake://NAME?seconds=&items=&fail=&vcodec=…`) so they run offline.
- `Tests/EndToEndTests`: launch the built `.app` and read `E2E {json}` events from its stderr.
- `Tests/TestSupport`: shared helpers (`TestEnv`, `makeTempDir`, `sh`, `MediaInfo.probe` via AVFoundation).

## Build and test

```bash
./build.sh                                   # → dist/arm64/Media Downloader.app (+ zip)
swift test --filter MediaDownloaderCoreTests # ~10 s, offline apart from real-ffmpeg conversion tests
APP_PATH="dist/arm64/Media Downloader.app" swift test --filter EndToEndTests   # ~2–3 min
```

- Rebuild with `./build.sh` before end-to-end tests; they test the bundle, not the sources.
- `E2E_YOUTUBE=0` skips real YouTube downloads, `E2E_NETWORK=0` skips everything online,
  `REQUIRE_ALL_TESTS=1` turns skips into failures (CI and the pre-push hook set it).
- `NO_DENO=1 ./build.sh` skips bundling Deno. Use it if downloading Deno isn't possible in your environment;
  everything still works. CI always bundles it (`REQUIRE_DENO=1`).
- Third-party binaries are cached in `vendor/` (gitignored), as are `build/`, `dist/`, `.build/`.
- Local builds are version `0.0.0`, so opening one normally replaces it with the latest GitHub release. Pass
  `-noAppUpdate YES` (or build with `UPDATE_REPO=`) when running a local build by hand.

## Releasing: pushing to main ships to the user

- Every push to `main` that touches non-Markdown files is a release: CI tests, tags the next version and
  publishes it, and the installed app updates itself at next launch. Commit message controls the bump:
  patch by default, `[minor]`, `[major]`, or `[skip release]`.
- `.githooks/pre-push` (enable with `git config core.hooksPath .githooks`) builds and runs the whole suite,
  including YouTube tests, before any push to `main`. It needs a clean tree with HEAD being the pushed
  commit, and takes ~3 min. CI can't run the YouTube tests (YouTube blocks GitHub runners), so the hook is
  their only gate: don't use `--no-verify` for code changes.
- Never create tags or releases by hand; CI computes versions from existing tags.

## Conventions and gotchas

- Every user-facing feature gets an end-to-end test if it can be driven through `TestHooks` launch arguments;
  add a new hook rather than leaving a feature untested. Pure logic goes in Core with unit tests.
- User-facing text is plain, non-technical English (the user isn't a developer). Map yt-dlp errors through
  `FriendlyError`.
- Don't call `Process.waitUntilExit()` off the main thread: it can hang indefinitely. Use `terminationHandler`
  plus a `DispatchGroup`/semaphore, as `ProcessRunner` and `sh()` do.
- Stopping a download must stop the whole process tree (yt-dlp starts ffmpeg): use `ProcessRunner.interrupt()`
  / `stop(timeout:)`, which signal descendants too.
- Don't re-assign a `@Published` property inside its own `didSet` unconditionally (infinite recursion; see
  `DownloadQueue.maxParallel`).
- yt-dlp output is parsed from the `ITEM`/`PROGRESS`/`SAVED` print templates in `DownloadRequest.arguments`.
  Change the template and `DownloaderEvent.parse` together, with tests.
- yt-dlp runs from `~/Library/Application Support/Media Downloader/`, not the bundle, so it can self-update.
  ffmpeg and Deno run from the bundle.
- UserDefaults launch arguments can't carry JSON (braces are dropped); pass a file path instead
  (`-queueFile`).
- In tests, wait for an observable event (a start event, a marker file, `.part` files) rather than sleeping,
  and set a fake script's `trap` before it signals readiness.
