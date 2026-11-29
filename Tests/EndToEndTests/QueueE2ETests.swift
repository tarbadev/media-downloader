import Foundation
import MediaDownloaderCore
import TestSupport
import XCTest

/// The queue in the real app: several links, each with its own mode and folder, running in parallel.
final class QueueE2ETests: AppTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try requireYouTube()
    }

    /// Writes the queue the app should start with and returns the file's path.
    private func queueFile(_ entries: [(String, Mode, URL)]) throws -> String {
        let list = entries.map { ["url": $0.0, "mode": $0.1.rawValue, "folder": $0.2.path] }
        let file = support.deletingLastPathComponent().appendingPathComponent("queue-request-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: list).write(to: file)
        addTeardownBlock { try? FileManager.default.removeItem(at: file) }
        return file.path
    }

    func testMixedQueueRunsInParallelIntoEachItemsFolder() async throws {
        let music = output.appendingPathComponent("Music", isDirectory: true)
        let movies = output.appendingPathComponent("Movies", isDirectory: true)
        let request = try queueFile([(DownloadTests.song, .audio, music), (DownloadTests.song, .video, movies),
                                  ("https://www.youtube.com/watch?v=xxxxxxxxxxx", .audio, music)])
        let run = try await AppRun.launch(app, [
            "-queueFile", request, "-parallel", "2", "-supportDir", support.path,
            "-skipToolUpdate", "YES", "-noAppUpdate", "YES", "-quitWhenDone", "YES",
        ], timeout: 300, until: { run in run.events.contains { $0["event"] as? String == "idle" } })

        let started = run.events.filter { $0["event"] as? String == "started" }
        let finished = run.events.filter { $0["event"] as? String == "finished" }
        XCTAssertEqual(started.count, 3, run.log)
        XCTAssertEqual(finished.count, 3, run.log)
        guard started.count == 3, finished.count == 3 else { return }

        // Two at a time: the first two started before either finished, the third only after one finished.
        let startTimes = started.compactMap { $0["time"] as? Double }.sorted()
        let finishTimes = finished.compactMap { $0["time"] as? Double }.sorted()
        XCTAssertLessThan(startTimes[1], finishTimes[0], "the first two ran at the same time")
        XCTAssertGreaterThanOrEqual(startTimes[2], finishTimes[0], "the third waited for a free slot")

        // Each item went where it was asked, in the format it was asked.
        XCTAssertEqual(try outputFiles(), ["Movies/\(DownloadTests.songTitle).mp4", "Music/\(DownloadTests.songTitle).mp3"])
        let audio = try XCTUnwrap(finished.first { $0["mode"] as? String == "audio" && $0["phase"] as? String == "finished" })
        XCTAssertEqual((audio["files"] as? [String])?.first.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent }, "Music")
        let failure = try XCTUnwrap(finished.first { $0["phase"] as? String == "failed" })
        XCTAssertEqual((failure["error"] as? String).map { $0.contains("isn't available") }, true, "one bad link doesn't stop the rest")

        let mp4 = try await MediaInfo.probe(movies.appendingPathComponent("\(DownloadTests.songTitle).mp4"))
        XCTAssertTrue(mp4.isPlayable)
        let mp3 = try await MediaInfo.probe(music.appendingPathComponent("\(DownloadTests.songTitle).mp3"))
        XCTAssertEqual(mp3.codecs.first, ".mp3")

        // The queue (with where everything went) is saved for next launch.
        let saved = try Data(contentsOf: support.appendingPathComponent("queue.json"))
        let items = try JSONSerialization.jsonObject(with: saved) as? [[String: Any]]
        XCTAssertEqual(items?.count, 3)
        XCTAssertEqual(Set(items?.compactMap { $0["state"] as? String } ?? []), ["done", "failed"])
    }

    func testQuittingMidDownloadStopsEverythingAndResumesNextLaunch() async throws {
        let movies = output.appendingPathComponent("Movies", isDirectory: true)
        let request = try queueFile([(DownloadTests.longVideo4K, .video, movies)])
        let args = ["-supportDir", support.path, "-skipToolUpdate", "YES", "-noAppUpdate", "YES"]
        // The harness waits 5 s after the start, then sends SIGTERM (like a logout or `kill`).
        let first = try await AppRun.launch(app, ["-queueFile", request] + args, timeout: 60, until: { run in
            run.events.contains { $0["event"] as? String == "started" }
        })
        let id = try XCTUnwrap(first.events.first { $0["event"] as? String == "started" }?["id"] as? String)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        for pattern in [support.path, app.appendingPathComponent("Contents/Resources/bin/ffmpeg").path] {
            XCTAssertNotEqual(try sh("/usr/bin/pgrep", ["-f", pattern]).code, 0, "left running after quit: \(pattern)")
        }
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: support.appendingPathComponent("queue.json"))) as? [[String: Any]]
        XCTAssertEqual(saved?.first?["state"] as? String, "running", "saved as in progress")

        // Next launch (no queue file this time): the item is restored and starts again by itself.
        let second = try await AppRun.launch(app, args, timeout: 60, until: { run in
            run.events.contains { $0["event"] as? String == "started" }
        })
        XCTAssertEqual(second.events.first { $0["event"] as? String == "started" }?["id"] as? String, id, second.log)
    }
}
