import MediaDownloaderCore
import TestSupport
import XCTest

/// A stand-in for yt-dlp driven by its link: `fake://NAME?seconds=1&items=3&fail=1&vcodec=vp9&src=/file`.
/// It prints the same progress lines the real one does (see DownloadRequest), writes files, leaves a `.part`
/// file behind when interrupted, and records in `<folder>/.events` when it starts and how many copies were
/// running at that moment.
private let fakeYtdlpScript = #"""
#!/bin/bash
folder=""; audio=0; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -P) folder="$2"; shift ;;
    -x) audio=1 ;;
    --) url="$2"; break ;;
  esac
  shift
done
param() { echo "$url" | sed -n "s/.*[?&]$1=\([^&]*\).*/\1/p"; }
name=${url#fake://}; name=${name%%\?*}
seconds=$(param seconds); seconds=${seconds:-0}
items=$(param items); items=${items:-1}
runs="$(dirname "$0")/running"
mkdir -p "$runs" "$folder"
trap 'rm -f "$runs/$name.$$"; exit 130' INT TERM
touch "$runs/$name.$$"
echo "start $name $(ls "$runs" | wc -l | tr -d ' ')" >> "$(dirname "$0")/events"
if [ -n "$(param fail)" ]; then
  rm -f "$runs/$name.$$"
  echo "ERROR: [fake] $name: Video unavailable" >&2
  exit 1
fi
if [ $audio = 1 ]; then ext=mp3; vcodec=none; acodec=opus; else ext=mp4; vcodec=$(param vcodec); vcodec=${vcodec:-avc1}; acodec=$(param acodec); acodec=${acodec:-mp4a.40.2}; fi
ticks=$(awk "BEGIN { print int($seconds * 10) }")
for i in $(seq 1 "$items"); do
  if [ "$items" -gt 1 ]; then
    printf 'ITEM\t%s\t%s\t%s\t%s\n' "$i" "$items" "Album $name" "$name $i"
    mkdir -p "$folder/Album $name"; file="$folder/Album $name/0$i - $name $i.$ext"
  else
    printf 'ITEM\t\t\t\t%s\n' "$name"; file="$folder/$name.$ext"
  fi
  touch "$file.part"
  for t in $(seq 1 "$ticks"); do
    printf 'PROGRESS\t%s\t%s%%\n' "$vcodec" "$(awk "BEGIN { print 100 * $t / $ticks }")"
    sleep 0.1
  done
  printf 'PROGRESS\t%s\t100.0%%\n' "$vcodec"
  src=$(param src)
  if [ -n "$src" ]; then cp "$src" "$file"; else echo "fake $name" > "$file"; fi
  rm -f "$file.part"
  printf 'SAVED\t%s\t%s\t\t\t%s\t%s\n' "$vcodec" "$acodec" "$(param duration)" "$file"
done
rm -f "$runs/$name.$$"
"""#

/// Fake tools in a temp folder, plus helpers to read what the fake yt-dlp recorded.
private struct FakeTools {
    let dir: URL
    let ytdlp: URL

    init(_ test: XCTestCase) throws {
        dir = try makeTempDir(test, "tools")
        ytdlp = dir.appendingPathComponent("yt-dlp")
        try fakeYtdlpScript.write(to: ytdlp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ytdlp.path)
    }

    /// ffmpeg that fails if anything tries to convert.
    func environment(ffmpeg: URL = URL(fileURLWithPath: "/usr/bin/false")) -> JobEnvironment {
        JobEnvironment(ytdlp: ytdlp, ffmpeg: ffmpeg)
    }

    /// (name, copies running when it started) in start order.
    var starts: [(name: String, running: Int)] {
        let text = (try? String(contentsOf: dir.appendingPathComponent("events"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: " ")
            guard parts.count == 3, let n = Int(parts[2]) else { return nil }
            return (String(parts[1]), n)
        }
    }

    var maxConcurrent: Int { starts.map(\.running).max() ?? 0 }
    var running: [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("running").path)) ?? [] }
}

@MainActor
private func waitUntil(_ timeout: TimeInterval = 20, _ what: String = "condition", file: StaticString = #filePath,
                       line: UInt = #line, _ condition: () -> Bool) async {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
    if !condition() { XCTFail("timed out waiting for \(what)", file: file, line: line) }
}

@MainActor
final class DownloadJobTests: XCTestCase {
    func testAudioJobReportsProgressAndTheSavedFile() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        var updates: [JobProgress] = []
        let job = DownloadJob(url: "fake://song?seconds=0.5", mode: .audio, folder: out, environment: tools.environment()) {
            updates.append($0)
        }
        let result = await job.run()
        XCTAssertEqual(result.files, [out.appendingPathComponent("song.mp3")])
        XCTAssertNil(result.error)
        XCTAssertFalse(result.cancelled)
        XCTAssertEqual(updates.compactMap(\.fraction).last ?? 0, 1, accuracy: 0.001)
        let fractions = updates.compactMap(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted(), "progress only moves forward")
        XCTAssertEqual(updates.last?.title, "song")
        XCTAssertEqual(updates.last?.stage, .downloading)
    }

    func testPlaylistJobCountsItemsAndUsesTheAlbumFolder() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        var statuses: [String] = []
        var last = JobProgress()
        let job = DownloadJob(url: "fake://mix?items=3&seconds=0.2", mode: .audio, folder: out, environment: tools.environment()) {
            statuses.append($0.status)
            last = $0
        }
        let result = await job.run()
        XCTAssertEqual(result.files.count, 3)
        XCTAssertTrue(statuses.contains("Song 2 of 3 · mix 2"), "\(Set(statuses))")
        XCTAssertEqual(last.playlistTitle, "Album mix")
        XCTAssertEqual(last.fraction ?? 0, 1, accuracy: 0.001)
    }

    func testFailedJobExplainsWhy() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let result = await DownloadJob(url: "fake://gone?fail=1", mode: .video, folder: out, environment: tools.environment()).run()
        XCTAssertEqual(result.files, [])
        XCTAssertEqual(result.error, "This video isn't available (it may be private or removed).")
    }

    func testCancelledJobStopsAndCleansUp() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let job = DownloadJob(url: "fake://long?seconds=30", mode: .video, folder: out, environment: tools.environment())
        _ = Task { @MainActor in
            try await Task.sleep(nanoseconds: 700_000_000)
            job.cancel()
        }
        let start = Date()
        let result = await job.run()
        XCTAssertTrue(result.cancelled)
        XCTAssertNil(result.error)
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [], "the .part file was removed")
        XCTAssertEqual(tools.running, [], "downloader stopped")
    }

    func testMacNativeVideoIsNotConverted() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        // ffmpeg is /usr/bin/false here: any conversion attempt would be counted as a failure.
        let result = await DownloadJob(url: "fake://clip?vcodec=avc1.640028", mode: .video, folder: out,
                                       environment: tools.environment()).run()
        XCTAssertEqual(result.files.count, 1)
        XCTAssertEqual(result.unconverted, 0)
    }

    func testVP9VideoIsConvertedForMac() async throws {
        let ffmpeg = try TestEnv.ffmpeg()
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let source = tools.dir.appendingPathComponent("source.mp4")
        let made = try sh(ffmpeg.path, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=2",
                                        "-f", "lavfi", "-i", "sine=duration=2", "-c:v", "libvpx-vp9", "-deadline", "realtime",
                                        "-cpu-used", "8", "-c:a", "libopus", "-t", "2", source.path])
        XCTAssertEqual(made.code, 0, made.output)

        var stages: Set<JobProgress.Stage> = []
        let job = DownloadJob(url: "fake://clip?vcodec=vp9&acodec=opus&duration=2&src=\(source.path)", mode: .video,
                              folder: out, environment: tools.environment(ffmpeg: ffmpeg)) { stages.insert($0.stage) }
        let result = await job.run()
        XCTAssertEqual(result.unconverted, 0)
        XCTAssertTrue(stages.contains(.converting))
        let info = try await MediaInfo.probe(try XCTUnwrap(result.files.first))
        XCTAssertTrue(info.isPlayable)
        XCTAssertTrue(info.codecs.contains("hvc1"), "\(info.codecs)")
        XCTAssertTrue(info.codecs.contains("aac "), "\(info.codecs)")
    }
}

@MainActor
final class DownloadQueueTests: XCTestCase {
    private func makeQueue(_ tools: FakeTools, parallel: Int = 1, store: URL? = nil,
                           setup: (@Sendable () async -> String?)? = nil) -> DownloadQueue {
        DownloadQueue(environment: tools.environment(), maxParallel: parallel, storeURL: store, setup: setup)
    }

    func testRunsOneAtATimeInTheOrderAdded() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        for name in ["a", "b", "c"] { queue.add(url: "fake://\(name)?seconds=0.3", mode: .audio, folder: out) }
        XCTAssertEqual(queue.runningCount, 1)
        XCTAssertEqual(queue.waitingCount, 2)
        await waitUntil(15, "queue to finish") { !queue.isBusy }
        XCTAssertEqual(tools.starts.map(\.name), ["a", "b", "c"])
        XCTAssertEqual(tools.maxConcurrent, 1)
        XCTAssertEqual(queue.items.map(\.state), [.done, .done, .done])
        XCTAssertEqual(queue.items.map(\.status), ["1 song saved", "1 song saved", "1 song saved"])
    }

    func testNeverRunsMoreThanTheParallelLimit() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools, parallel: 2)
        for i in 1...5 { queue.add(url: "fake://item\(i)?seconds=1", mode: .audio, folder: out) }
        XCTAssertEqual(queue.runningCount, 2)
        await waitUntil(20, "queue to finish") { !queue.isBusy }
        XCTAssertEqual(tools.maxConcurrent, 2, "\(tools.starts)")
        XCTAssertEqual(queue.items.filter { $0.state == .done }.count, 5)
    }

    func testRaisingTheLimitStartsWaitingItemsRightAway() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        for i in 1...3 { queue.add(url: "fake://item\(i)?seconds=3", mode: .audio, folder: out) }
        XCTAssertEqual(queue.runningCount, 1)
        queue.maxParallel = 3
        XCTAssertEqual(queue.runningCount, 3)
        await waitUntil(5, "all three running") { tools.running.count == 3 }
        queue.cancelAll()
        await waitUntil(10, "queue to stop") { !queue.isBusy }
    }

    func testParallelLimitStaysInRange() async throws {
        let queue = makeQueue(try FakeTools(self), parallel: 99)
        XCTAssertEqual(queue.maxParallel, DownloadQueue.parallelRange.upperBound)
        queue.maxParallel = 0
        XCTAssertEqual(queue.maxParallel, 1)
    }

    func testEachItemKeepsItsOwnModeAndFolder() async throws {
        let tools = try FakeTools(self)
        let music = try makeTempDir(self, "music"), movies = try makeTempDir(self, "movies")
        let queue = makeQueue(tools, parallel: 2)
        let song = queue.add(url: "fake://song", mode: .audio, folder: music)
        let clip = queue.add(url: "fake://clip", mode: .video, folder: movies)
        await waitUntil(10, "queue to finish") { !queue.isBusy }
        XCTAssertEqual(queue.item(song.id)?.files, [music.appendingPathComponent("song.mp3")])
        XCTAssertEqual(queue.item(clip.id)?.files, [movies.appendingPathComponent("clip.mp4")])
        XCTAssertEqual(queue.item(song.id)?.location.path, music.path)
        XCTAssertEqual(queue.item(clip.id)?.status, "1 video saved")
    }

    func testLocationIsTheAlbumFolderForPlaylists() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        let mix = queue.add(url: "fake://mix?items=2", mode: .audio, folder: out)
        await waitUntil(10, "queue to finish") { !queue.isBusy }
        XCTAssertEqual(queue.item(mix.id)?.location.lastPathComponent, "Album mix")
        XCTAssertEqual(queue.item(mix.id)?.title, "Album mix")
        XCTAssertEqual(queue.item(mix.id)?.status, "2 songs saved")
    }

    func testCancellingWaitingAndRunningItems() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        let slow = queue.add(url: "fake://slow?seconds=30", mode: .audio, folder: out)
        let next = queue.add(url: "fake://next", mode: .audio, folder: out)
        queue.cancel(next.id)
        XCTAssertEqual(queue.item(next.id)?.state, .cancelled, "a waiting item is cancelled at once")
        await waitUntil(5, "slow to start") { tools.starts.count == 1 }
        queue.cancel(slow.id)
        await waitUntil(8, "slow to stop") { queue.item(slow.id)?.state == .cancelled }
        XCTAssertFalse(queue.isBusy)
        XCTAssertEqual(tools.running, [])
        XCTAssertEqual(tools.starts.map(\.name), ["slow"], "the cancelled waiting item never ran")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: out.path), [], "partial files removed")
    }

    func testFailedItemsShowTheReasonAndCanBeRetried() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        let bad = queue.add(url: "fake://bad?fail=1", mode: .video, folder: out)
        await waitUntil(10, "failure") { queue.item(bad.id)?.state == .failed }
        XCTAssertEqual(queue.item(bad.id)?.error, "This video isn't available (it may be private or removed).")
        queue.retry(bad.id)
        await waitUntil(10, "second failure") { tools.starts.count == 2 && queue.item(bad.id)?.state == .failed }
        XCTAssertEqual(queue.items.count, 1, "retried in place, not duplicated")
    }

    func testRemovingARunningItemStopsIt() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        let slow = queue.add(url: "fake://slow?seconds=30", mode: .audio, folder: out)
        let next = queue.add(url: "fake://next", mode: .audio, folder: out)
        await waitUntil(5, "slow to start") { tools.starts.count == 1 }
        queue.remove(slow.id)
        XCTAssertNil(queue.item(slow.id))
        await waitUntil(10, "next to finish") { queue.item(next.id)?.state == .done }
        XCTAssertFalse(tools.running.contains { $0.hasPrefix("slow.") })
    }

    func testClearFinishedKeepsWhatIsStillToDo() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools)
        queue.add(url: "fake://ok", mode: .audio, folder: out)
        queue.add(url: "fake://bad?fail=1", mode: .audio, folder: out)
        await waitUntil(10, "both finished") { queue.finishedCount == 2 }
        let pending = queue.add(url: "fake://slow?seconds=30", mode: .audio, folder: out)
        queue.clearFinished()
        XCTAssertEqual(queue.items.map(\.id), [pending.id])
        queue.cancelAll()
        await waitUntil(10, "stopped") { !queue.isBusy }
    }

    func testQueueIsSavedAndRestored() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let store = try makeTempDir(self, "store").appendingPathComponent("queue.json")
        let first = makeQueue(tools, store: store)
        let done = first.add(url: "fake://song", mode: .audio, folder: out)
        await waitUntil(10, "done") { !first.isBusy }

        let restored = makeQueue(tools, store: store)
        XCTAssertEqual(restored.items.count, 1)
        XCTAssertEqual(restored.item(done.id)?.state, .done)
        XCTAssertEqual(restored.item(done.id)?.files, [out.appendingPathComponent("song.mp3")])
        XCTAssertEqual(restored.item(done.id)?.status, "1 song saved")
    }

    func testItemsInterruptedByQuittingGoBackInLine() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let store = try makeTempDir(self, "store").appendingPathComponent("queue.json")
        var interrupted = QueueItem(url: "fake://song", mode: .audio, folder: out)
        interrupted.state = .running
        interrupted.status = "Song 1 of 2"
        interrupted.progress = 0.4
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([interrupted]).write(to: store)

        let queue = makeQueue(tools, store: store)
        XCTAssertEqual(queue.item(interrupted.id)?.state, .waiting)
        XCTAssertNil(queue.item(interrupted.id)?.progress)
        queue.resume()
        await waitUntil(10, "restored item to run") { queue.item(interrupted.id)?.state == .done }
    }

    func testQuittingStopsDownloadsButKeepsThemForNextLaunch() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let store = try makeTempDir(self, "store").appendingPathComponent("queue.json")
        let queue = makeQueue(tools, parallel: 2, store: store)
        let a = queue.add(url: "fake://a?seconds=30", mode: .audio, folder: out)
        let b = queue.add(url: "fake://b?seconds=30", mode: .video, folder: out)
        await waitUntil(5, "both downloading") {
            (try? FileManager.default.contentsOfDirectory(atPath: out.path).count) == 2
        }
        queue.stopForQuit()
        XCTAssertEqual(tools.running, [], "no downloader left behind")
        let restored = makeQueue(tools, store: store)
        XCTAssertEqual(restored.item(a.id)?.state, .waiting, "back in line next launch")
        XCTAssertEqual(restored.item(b.id)?.state, .waiting)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: out.path)), ["a.mp3.part", "b.mp4.part"],
                       "partial downloads kept so they can resume")
    }

    func testDownloadsWaitForSetupAndReportItsFailure() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools, setup: {
            try? await Task.sleep(nanoseconds: 500_000_000)
            return "The app couldn't set itself up."
        })
        XCTAssertTrue(queue.preparing)
        let item = queue.add(url: "fake://song", mode: .audio, folder: out)
        XCTAssertEqual(queue.item(item.id)?.state, .waiting, "nothing starts before setup is done")
        await waitUntil(10, "failure") { queue.item(item.id)?.state == .failed }
        XCTAssertFalse(queue.preparing)
        XCTAssertEqual(queue.item(item.id)?.error, "The app couldn't set itself up.")
        XCTAssertEqual(tools.starts.count, 0)
    }

    func testCallbacksForStartFinishAndIdle() async throws {
        let tools = try FakeTools(self), out = try makeTempDir(self, "out")
        let queue = makeQueue(tools, parallel: 2)
        var started: [String] = [], finished: [String] = [], idle = 0
        queue.onItemStarted = { started.append($0.url) }
        queue.onItemFinished = { finished.append($0.url) }
        queue.onIdle = { idle += 1 }
        queue.add(url: "fake://a", mode: .audio, folder: out)
        queue.add(url: "fake://b?fail=1", mode: .audio, folder: out)
        await waitUntil(10, "idle") { idle > 0 }
        XCTAssertEqual(Set(started), ["fake://a", "fake://b?fail=1"])
        XCTAssertEqual(Set(finished), ["fake://a", "fake://b?fail=1"])
    }
}
