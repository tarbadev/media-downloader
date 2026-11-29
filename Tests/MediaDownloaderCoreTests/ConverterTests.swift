import MediaDownloaderCore
import TestSupport
import XCTest

final class ConverterArgumentTests: XCTestCase {
    func testVideoConversionUsesHEVCWithSoftwareFallbackAndKeepsEverythingElse() {
        let file = SavedFile(url: URL(fileURLWithPath: "/m/a.mp4"), vcodec: "vp9", acodec: "mp4a.40.2", kbps: 8000)
        let args = Converter.arguments(for: file, output: URL(fileURLWithPath: "/m/a.converting.mp4"))
        XCTAssertEqual(args.last, "/m/a.converting.mp4")
        for expected in [["-map", "0"], ["-map_metadata", "0"], ["-map_chapters", "0"], ["-c", "copy"],
                         ["-c:v:0", "hevc_videotoolbox"], ["-allow_sw", "1"], ["-b:v:0", "10000k"], ["-tag:v:0", "hvc1"]] {
            XCTAssertNotNil(args.indices.first { Array(args[$0..<min($0 + 2, args.count)]) == expected }, "\(expected)")
        }
        XCTAssertFalse(args.contains("aac_at"), "AAC audio is copied")
    }

    func testAudioOnlyConversion() {
        let file = SavedFile(url: URL(fileURLWithPath: "/m/a.mp4"), vcodec: "avc1", acodec: "opus")
        let args = Converter.arguments(for: file, output: URL(fileURLWithPath: "/m/a.converting.mp4"))
        XCTAssertTrue(args.contains("aac_at"))
        XCTAssertFalse(args.contains("hevc_videotoolbox"), "H.264 video is copied")
    }

    func testTemporaryFileSitsNextToTheOriginal() {
        XCTAssertEqual(Converter.temporaryURL(for: URL(fileURLWithPath: "/m/My video.mp4")).path, "/m/My video.converting.mp4")
    }
}

/// Real conversions with the bundled ffmpeg on generated test videos (no network needed).
final class ConverterIntegrationTests: XCTestCase {
    private var ffmpeg: URL!

    override func setUpWithError() throws {
        ffmpeg = try TestEnv.ffmpeg()
    }

    /// Makes a short .mp4 with the given encoders and an embedded cover image, like yt-dlp produces.
    private func makeVideo(in dir: URL, name: String, video: [String], audio: [String], duration: Int = 2) throws -> URL {
        let cover = dir.appendingPathComponent("cover-\(name).jpg")
        try XCTAssertEqual(sh(ffmpeg.path, ["-v", "error", "-f", "lavfi", "-i", "color=red:size=320x180", "-frames:v", "1", cover.path]).code, 0)
        let out = dir.appendingPathComponent("\(name).mp4")
        let result = try sh(ffmpeg.path, ["-v", "error", "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=25:duration=\(duration)",
                                          "-f", "lavfi", "-i", "sine=frequency=440:duration=\(duration)", "-i", cover.path,
                                          "-map", "0:v", "-map", "1:a", "-map", "2:v", "-c:v:0"] + video + ["-c:a"] + audio
                                          + ["-c:v:1", "copy", "-disposition:v:1", "attached_pic",
                                             "-metadata", "title=Test \(name)", "-t", "\(duration)", out.path])
        XCTAssertEqual(result.code, 0, result.output)
        try FileManager.default.removeItem(at: cover)
        return out
    }

    private func convert(_ file: SavedFile) async -> (ok: Bool, progress: [Double]) {
        var progress: [Double] = []
        let ok = await Converter(ffmpeg: ffmpeg).convert(file, runner: ProcessRunner(), queue: DispatchQueue(label: "conv"),
                                                          onProgress: { progress.append($0) })
        return (ok, progress)
    }

    private func assertPlayableOnMac(_ url: URL, video: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let info = try await MediaInfo.probe(url)
        XCTAssertTrue(info.isPlayable, "AVFoundation can play it", file: file, line: line)
        XCTAssertTrue(info.codecs.contains(video), "video \(video) in \(info.codecs)", file: file, line: line)
        XCTAssertTrue(info.codecs.contains("aac "), "AAC audio in \(info.codecs)", file: file, line: line)
        XCTAssertTrue(info.hasArtwork, "cover image kept", file: file, line: line)
        XCTAssertEqual(info.width, 640, file: file, line: line)
        XCTAssertEqual(info.title?.hasPrefix("Test"), true, "metadata kept", file: file, line: line)
        XCTAssertEqual(info.duration, 2, accuracy: 0.2, file: file, line: line)
    }

    func testVP9AndOpusAreConvertedToHEVCAndAACInPlace() async throws {
        let dir = try makeTempDir(self, "vp9")
        let url = try makeVideo(in: dir, name: "vp9", video: ["libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "1M"],
                                audio: ["libopus"])
        let before = try await MediaInfo.probe(url)
        XCTAssertTrue(before.codecs.contains("vp09"), "test input is VP9: \(before.codecs)")

        let result = await convert(SavedFile(url: url, vcodec: "vp9", acodec: "opus", kbps: 1000, height: 360, duration: 2))
        XCTAssertTrue(result.ok)
        try await assertPlayableOnMac(url, video: "hvc1")
        XCTAssertEqual(result.progress.last ?? 0, 1, accuracy: 0.05, "progress reaches the end")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["vp9.mp4"], "no temporary files left")
    }

    func testAV1IsConvertedToHEVC() async throws {
        let dir = try makeTempDir(self, "av1")
        let url = try makeVideo(in: dir, name: "av1", video: ["libaom-av1", "-cpu-used", "8", "-row-mt", "1", "-b:v", "500k"],
                                audio: ["aac"])
        let result = await convert(SavedFile(url: url, vcodec: "av01.0.05M.08", acodec: "mp4a.40.2", duration: 2))
        XCTAssertTrue(result.ok)
        try await assertPlayableOnMac(url, video: "hvc1")
    }

    func testOnlyAudioIsConvertedWhenVideoIsAlreadyH264() async throws {
        let dir = try makeTempDir(self, "h264")
        let url = try makeVideo(in: dir, name: "h264", video: ["libx264", "-preset", "ultrafast"], audio: ["libopus"])
        let result = await convert(SavedFile(url: url, vcodec: "avc1.64001e", acodec: "opus", duration: 2))
        XCTAssertTrue(result.ok)
        try await assertPlayableOnMac(url, video: "avc1")
    }

    func testFailedConversionLeavesOriginalUntouched() async throws {
        let dir = try makeTempDir(self, "broken")
        let url = dir.appendingPathComponent("broken.mp4")
        try Data("not a video".utf8).write(to: url)
        let result = await convert(SavedFile(url: url, vcodec: "vp9", acodec: "opus", duration: 2))
        XCTAssertFalse(result.ok)
        XCTAssertEqual(try Data(contentsOf: url), Data("not a video".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["broken.mp4"])
    }

    func testInterruptedConversionLeavesOriginalUntouched() async throws {
        let dir = try makeTempDir(self, "interrupt")
        let url = try makeVideo(in: dir, name: "long", video: ["libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8"],
                                audio: ["libopus"], duration: 30)
        let original = try Data(contentsOf: url)
        let runner = ProcessRunner()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { runner.interrupt() }
        let ok = await Converter(ffmpeg: ffmpeg).convert(SavedFile(url: url, vcodec: "vp9", acodec: "opus", duration: 30),
                                                          runner: runner, queue: DispatchQueue(label: "conv"))
        if ok { throw XCTSkip("conversion finished before it could be interrupted") }
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["long.mp4"])
    }
}

final class PartialFilesTests: XCTestCase {
    private func touch(_ url: URL, created: Date = Date()) throws {
        try Data("x".utf8).write(to: url)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path)
    }

    func testRemovesLeftoversOfACancelledRunOnly() throws {
        let dir = try makeTempDir(self, "cleanup")
        let start = Date()
        let hourAgo = start.addingTimeInterval(-3600)

        let oldPart = dir.appendingPathComponent("old download.part")
        try touch(oldPart, created: hourAgo)
        let userFile = dir.appendingPathComponent("notes.txt")
        try touch(userFile)
        let saved = dir.appendingPathComponent("01 - Done.mp3")
        try touch(saved)
        let savedThumbName = dir.appendingPathComponent("Kept.jpg")
        try touch(savedThumbName, created: hourAgo)
        for name in ["Video.mp4.part", "Video.f313.webm", "Video.f140.m4a", "Video.jpg", "Video.webp", "Video.converting.mp4",
                     "Video.mp4.ytdl", "Video.temp.mp4", "Video.mp4.part-Frag3"] {
            try touch(dir.appendingPathComponent(name))
        }
        // A playlist folder created by this run that only holds leftovers, and an older one the user had.
        let newPlaylist = dir.appendingPathComponent("New Album", isDirectory: true)
        try FileManager.default.createDirectory(at: newPlaylist, withIntermediateDirectories: true)
        try touch(newPlaylist.appendingPathComponent("01 - Song.webm.part"))
        let oldPlaylist = dir.appendingPathComponent("Old Album", isDirectory: true)
        try FileManager.default.createDirectory(at: oldPlaylist, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.creationDate: hourAgo], ofItemAtPath: oldPlaylist.path)
        try touch(oldPlaylist.appendingPathComponent("03 - New.webm.part"))
        try touch(oldPlaylist.appendingPathComponent("01 - Old.mp3"), created: hourAgo)

        PartialFiles.clean(folder: dir, since: start.addingTimeInterval(-1), keep: [saved])

        let remaining = Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
        XCTAssertEqual(remaining, ["old download.part", "notes.txt", "01 - Done.mp3", "Kept.jpg", "Old Album"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: oldPlaylist.path), ["01 - Old.mp3"])
    }
}
