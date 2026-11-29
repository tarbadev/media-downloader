import MediaDownloaderCore
import XCTest

final class DownloadRequestTests: XCTestCase {
    let folder = URL(fileURLWithPath: "/tmp/out", isDirectory: true)
    let ffmpeg = URL(fileURLWithPath: "/app/bin/ffmpeg")

    private func value(after flag: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func testAudioDownloadsBestAudioAsHighestQualityMP3() {
        let args = DownloadRequest(url: "https://youtu.be/x", mode: .audio, folder: folder, ffmpeg: ffmpeg).arguments
        XCTAssertEqual(value(after: "-f", in: args), "bestaudio/best")
        XCTAssertTrue(args.contains("-x"))
        XCTAssertEqual(value(after: "--audio-format", in: args), "mp3")
        XCTAssertEqual(value(after: "--audio-quality", in: args), "0")
        XCTAssertFalse(args.contains("--merge-output-format"))
    }

    func testVideoPrefersHighestResolutionThenMacNativeCodecsInMP4() {
        let args = DownloadRequest(url: "https://youtu.be/x", mode: .video, folder: folder, ffmpeg: ffmpeg).arguments
        XCTAssertEqual(value(after: "-f", in: args), "bv*+ba/b")
        let sort = value(after: "-S", in: args)?.components(separatedBy: ",") ?? []
        XCTAssertEqual(sort.first, "res", "resolution must win over codec preference")
        XCTAssertLessThan(sort.firstIndex(of: "res")!, sort.firstIndex(of: "vcodec:h264")!)
        XCTAssertTrue(sort.contains("+hdr"), "SDR preferred")
        XCTAssertTrue(sort.contains("acodec:aac"))
        XCTAssertEqual(value(after: "--merge-output-format", in: args), "mp4")
        XCTAssertTrue(args.contains("--embed-chapters"))
        XCTAssertFalse(args.contains("-x"))
    }

    func testCommonOptions() {
        let args = DownloadRequest(url: "https://youtu.be/x", mode: .audio, folder: folder, ffmpeg: ffmpeg).arguments
        for flag in ["--ignore-config", "--no-playlist", "--ignore-errors", "--embed-metadata", "--embed-thumbnail",
                     "--no-mtime", "--newline", "--progress", "--no-simulate"] {
            XCTAssertTrue(args.contains(flag), flag)
        }
        XCTAssertEqual(value(after: "-P", in: args), "/tmp/out")
        XCTAssertEqual(value(after: "--ffmpeg-location", in: args), "/app/bin/ffmpeg")
        XCTAssertEqual(value(after: "-o", in: args), DownloadRequest.outputTemplate)
        XCTAssertEqual(Array(args.suffix(2)), ["--", "https://youtu.be/x"], "URL comes last, after --")
        XCTAssertFalse(args.contains("--js-runtimes"))
        XCTAssertFalse(args.contains("-I"))
    }

    func testOptionalDenoAndPlaylistItems() {
        let deno = URL(fileURLWithPath: "/app/bin/deno")
        let args = DownloadRequest(url: "u", mode: .video, folder: folder, ffmpeg: ffmpeg, deno: deno,
                                   playlistItems: "1:2").arguments
        XCTAssertEqual(value(after: "--js-runtimes", in: args), "deno:/app/bin/deno")
        XCTAssertEqual(value(after: "-I", in: args), "1:2")
    }

    func testOutputTemplatePutsPlaylistsInNumberedFolder() {
        XCTAssertTrue(DownloadRequest.outputTemplate.hasPrefix("%(playlist_title|.)s/"))
        XCTAssertTrue(DownloadRequest.outputTemplate.contains("%(playlist_index&{:02d} - |)s"))
    }
}

final class DownloaderEventTests: XCTestCase {
    func testParsesItemLines() {
        XCTAssertEqual(DownloaderEvent.parse("ITEM\t3\t31\tSaska circus\tEscargot"),
                       .item(index: 3, total: 31, playlist: "Saska circus", title: "Escargot"))
        XCTAssertEqual(DownloaderEvent.parse("ITEM\t\t\t\tChien - Instru"), .item(index: nil, total: nil, playlist: nil, title: "Chien - Instru"))
        XCTAssertEqual(DownloaderEvent.parse("ITEM\t1\t2\tP\tA\tB"), .item(index: 1, total: 2, playlist: "P", title: "A\tB"))
    }

    func testParsesProgressLines() {
        XCTAssertEqual(DownloaderEvent.parse("PROGRESS\tvp9\t 45.0%"), .progress(isAudioStream: false, fraction: 0.45))
        XCTAssertEqual(DownloaderEvent.parse("PROGRESS\tnone\t100.0%"), .progress(isAudioStream: true, fraction: 1))
        XCTAssertEqual(DownloaderEvent.parse("PROGRESS\tavc1\tN/A"), .progress(isAudioStream: false, fraction: 0))
        XCTAssertEqual(DownloaderEvent.parse("PROGRESS\tavc1\t150%"), .progress(isAudioStream: false, fraction: 1))
    }

    func testParsesSavedLines() {
        let event = DownloaderEvent.parse("SAVED\tvp9\tmp4a.40.2\t13466.3\t2160\t213\t/Movies/A\tB.mp4")
        XCTAssertEqual(event, .saved(SavedFile(url: URL(fileURLWithPath: "/Movies/A\tB.mp4"), vcodec: "vp9",
                                               acodec: "mp4a.40.2", kbps: 13466.3, height: 2160, duration: 213)))
        let audio = DownloaderEvent.parse("SAVED\tnone\topus\t\t\t\t/Music/Song.mp3")
        XCTAssertEqual(audio, .saved(SavedFile(url: URL(fileURLWithPath: "/Music/Song.mp3"), vcodec: "none", acodec: "opus")))
    }

    func testIgnoresOtherLines() {
        XCTAssertNil(DownloaderEvent.parse(""))
        XCTAssertNil(DownloaderEvent.parse("[download] Destination: x.webm"))
        XCTAssertNil(DownloaderEvent.parse("ITEM\t1"))
        XCTAssertNil(DownloaderEvent.parse("ITEM\t1\t2\tTitle"), "old 4-field format")
        XCTAssertNil(DownloaderEvent.parse("SAVED\tvp9\t/x.mp4"))
    }

    func testErrorLines() {
        XCTAssertEqual(DownloaderEvent.errorMessage(fromStderr: "ERROR: [youtube] x: Video unavailable"),
                       "[youtube] x: Video unavailable")
        XCTAssertNil(DownloaderEvent.errorMessage(fromStderr: "WARNING: something"))
    }
}

final class ProgressMathTests: XCTestCase {
    func testAudioItemProgressIsTheDownloadProgress() {
        XCTAssertEqual(ProgressMath.item(mode: .audio, isAudioStream: true, fraction: 0.5), 0.5)
    }

    func testVideoProgressWeighsPictureThenSound() {
        XCTAssertEqual(ProgressMath.item(mode: .video, isAudioStream: false, fraction: 0), 0)
        XCTAssertEqual(ProgressMath.item(mode: .video, isAudioStream: false, fraction: 1), 0.9, accuracy: 1e-9)
        XCTAssertEqual(ProgressMath.item(mode: .video, isAudioStream: true, fraction: 0), 0.9, accuracy: 1e-9)
        XCTAssertEqual(ProgressMath.item(mode: .video, isAudioStream: true, fraction: 1), 1, accuracy: 1e-9)
    }

    func testOverallProgressAcrossPlaylist() {
        XCTAssertEqual(ProgressMath.overall(index: 1, total: 4, item: 0), 0)
        XCTAssertEqual(ProgressMath.overall(index: 2, total: 4, item: 0.5), 0.375)
        XCTAssertEqual(ProgressMath.overall(index: 4, total: 4, item: 1), 1)
        XCTAssertEqual(ProgressMath.overall(index: nil, total: nil, item: 0.3), 0.3)
        XCTAssertEqual(ProgressMath.overall(index: 1, total: 1, item: 0.3), 0.3)
    }

    func testStatusText() {
        XCTAssertEqual(ProgressMath.status(mode: .audio, index: 3, total: 31, title: "Escargot"), "Song 3 of 31 · Escargot")
        XCTAssertEqual(ProgressMath.status(mode: .video, index: 1, total: 2, title: "Clip"), "Video 1 of 2 · Clip")
        XCTAssertEqual(ProgressMath.status(mode: .video, index: nil, total: nil, title: "Clip"), "Downloading…",
                       "a single item's title is already the row's title")
    }
}
