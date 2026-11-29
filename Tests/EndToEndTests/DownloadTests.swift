import Foundation
import MediaDownloaderCore
import TestSupport
import XCTest

/// Real downloads from YouTube through the app, checked with Apple's media framework.
final class DownloadTests: AppTestCase {
    // A ~1 min YouTube Music track: 1080p H.264 video, used for audio and "no conversion needed" video.
    static let song = "https://www.youtube.com/watch?v=haYludlsXBs"
    static let songTitle = "Chien - Instru"
    // A YouTube Music album (31 tracks; tests take the first 2).
    static let album = "https://youtube.com/playlist?list=OLAK5uy_lwL4qf8NDP7bokqdTj8zkJiXFTLH0RanM"
    static let albumFolder = "Saska circus - Enfance et Musique"
    // 11 s video only available as VP9 in 4K, so it must be converted for Mac playback.
    static let video4K = "https://www.youtube.com/watch?v=2PuFyjAs7JA"
    // A 3½ min 4K video, long enough to cancel mid-way.
    static let longVideo4K = "https://www.youtube.com/watch?v=dQw4w9WgXcQ"

    override func setUp() async throws {
        try await super.setUp()
        try requireYouTube()
    }

    func testAudioSongIsAHighQualityTaggedMP3() async throws {
        let run = try await download(Self.song, mode: .audio)
        assertFinished(run, count: 1)
        XCTAssertEqual(try outputFiles(), ["\(Self.songTitle).mp3"], "single songs go straight into the folder")

        let info = try await MediaInfo.probe(try XCTUnwrap(run.files.first))
        XCTAssertTrue(info.isPlayable)
        XCTAssertEqual(info.codecs.first, ".mp3")
        XCTAssertGreaterThan(info.audioBitrate, 190_000, "VBR V0 (~245 kbps)")
        XCTAssertGreaterThan(info.duration, 30)
        XCTAssertEqual(info.title, Self.songTitle)
        XCTAssertFalse((info.artist ?? "").isEmpty, "artist tag")
        XCTAssertTrue(info.hasArtwork, "cover art")
    }

    func testAlbumGoesIntoItsOwnFolderWithNumberedTracks() async throws {
        let run = try await download(Self.album, mode: .audio, extra: ["-playlistItems", "1:2"])
        assertFinished(run, count: 2)
        XCTAssertEqual(try outputFiles(), ["\(Self.albumFolder)/01 - Chats et souris.mp3", "\(Self.albumFolder)/02 - Tagada.mp3"])
        let first = try await MediaInfo.probe(try XCTUnwrap(run.files.sorted { $0.path < $1.path }.first))
        XCTAssertEqual(first.trackNumber.flatMap { Int($0.split(separator: "/")[0]) }, 1, "track number tag")
        XCTAssertFalse((first.album ?? "").isEmpty, "album tag")
    }

    func testSongLinkInsideAPlaylistDownloadsOnlyThatSong() async throws {
        let run = try await download("\(Self.song)&list=OLAK5uy_lwL4qf8NDP7bokqdTj8zkJiXFTLH0RanM", mode: .audio)
        assertFinished(run, count: 1)
        XCTAssertEqual(try outputFiles(), ["\(Self.songTitle).mp3"])
    }

    func testMacNativeVideoIsKeptWithoutConversion() async throws {
        let run = try await download(Self.song, mode: .video)
        assertFinished(run, count: 1)
        XCTAssertEqual(try outputFiles(), ["\(Self.songTitle).mp4"])
        let info = try await MediaInfo.probe(try XCTUnwrap(run.files.first))
        XCTAssertTrue(info.isPlayable)
        XCTAssertTrue(info.codecs.contains("avc1"), "\(info.codecs)")
        XCTAssertTrue(info.codecs.contains("aac "), "\(info.codecs)")
        XCTAssertGreaterThanOrEqual(info.height, 1080, "best resolution")
        XCTAssertTrue(info.hasArtwork)
    }

    func test4KVideoIsConvertedToHEVCThatPlaysOnMac() async throws {
        let run = try await download(Self.video4K, mode: .video, timeout: 600)
        assertFinished(run, count: 1)
        let files = try outputFiles()
        XCTAssertEqual(files.count, 1, "no leftovers: \(files)")
        let info = try await MediaInfo.probe(try XCTUnwrap(run.files.first))
        XCTAssertTrue(info.isPlayable)
        XCTAssertTrue(info.codecs.contains("hvc1"), "converted to HEVC: \(info.codecs)")
        XCTAssertFalse(info.codecs.contains("vp09"))
        XCTAssertTrue(info.codecs.contains("aac "), "\(info.codecs)")
        XCTAssertEqual(info.height, 2160, "kept at 4K")
        XCTAssertEqual(info.duration, 11, accuracy: 1.5)
    }

    func testUnavailableVideoIsExplained() async throws {
        let run = try await download("https://www.youtube.com/watch?v=xxxxxxxxxxx", mode: .video)
        XCTAssertEqual(run.phase, "failed")
        XCTAssertEqual(run.error.map { $0.contains("isn't available") }, true, run.error ?? run.log)
        XCTAssertEqual(try outputFiles(), [])
    }

    func testCancelStopsEverythingAndCleansUp() async throws {
        let start = Date()
        let run = try await download(Self.longVideo4K, mode: .video, extra: ["-cancelAfter", "4"], timeout: 120)
        XCTAssertEqual(run.finished?["cancelled"] as? Bool, true)
        XCTAssertLessThan(Date().timeIntervalSince(start), 60, "stops promptly")
        // Whatever stage it was cancelled at, only complete files may remain (a fully downloaded video
        // whose conversion was cancelled is kept), and no partial downloads or temporary files.
        let reported = Set(run.files.map { $0.lastPathComponent })
        for file in try outputFiles() {
            XCTAssertTrue(reported.contains(file), "leftover file: \(file)")
        }
        // No downloader or converter left running.
        for pattern in [support.path, app.appendingPathComponent("Contents/Resources/bin/ffmpeg").path] {
            XCTAssertNotEqual(try sh("/usr/bin/pgrep", ["-f", pattern]).code, 0, "process still running: \(pattern)")
        }
    }
}

/// yt-dlp updating itself from GitHub at launch (needs the internet, not YouTube).
final class ToolUpdateTests: AppTestCase {
    override func setUp() async throws {
        try await super.setUp()
        try requireNetwork()
    }

    func testYtdlpUpdatesItselfAtLaunch() async throws {
        let run = try await AppRun.launch(app, [
            "-autostartURL", "not a link", "-mode", "audio", "-folder.audio", output.path,
            "-supportDir", support.path, "-noAppUpdate", "YES", "-quitWhenDone", "YES",
        ], timeout: 300)
        XCTAssertEqual(run.phase, "failed", "the download waits for the update check, then runs")
        let installed = try String(contentsOf: support.appendingPathComponent("yt-dlp.version"), encoding: .utf8)
        let bundled = try String(contentsOf: app.appendingPathComponent("Contents/Resources/bin/yt-dlp.version"), encoding: .utf8)
        XCTAssertFalse(Versions.isNewer(bundled.trimmingCharacters(in: .whitespacesAndNewlines),
                                        than: installed.trimmingCharacters(in: .whitespacesAndNewlines)),
                       "installed yt-dlp (\(installed)) is at least the bundled one (\(bundled))")
        let reported = try sh(support.appendingPathComponent("yt-dlp").path, ["--version"]).output
        XCTAssertEqual(reported.trimmingCharacters(in: .whitespacesAndNewlines), installed.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
