import MediaDownloaderCore
import TestSupport
import XCTest

final class SavedFileTests: XCTestCase {
    private func file(_ vcodec: String, _ acodec: String = "mp4a.40.2", kbps: Double? = nil, height: Int? = nil) -> SavedFile {
        SavedFile(url: URL(fileURLWithPath: "/x.mp4"), vcodec: vcodec, acodec: acodec, kbps: kbps, height: height)
    }

    func testMacNativeVideoIsNotConverted() {
        for codec in ["avc1.640028", "h264", "hev1.1.6", "hvc1", "h265"] {
            XCTAssertFalse(file(codec).needsVideoConversion, codec)
        }
    }

    func testVP9AndAV1AreConverted() {
        for codec in ["vp9", "vp09.00.51.08", "av01.0.13M.08"] {
            XCTAssertTrue(file(codec).needsVideoConversion, codec)
        }
    }

    func testAudioOnlyFilesAreNeverConverted() {
        for codec in ["none", "", "NA"] {
            XCTAssertFalse(file(codec, "none").needsConversion, codec)
        }
    }

    func testNonAACAudioIsConverted() {
        XCTAssertTrue(file("avc1", "opus").needsAudioConversion)
        XCTAssertTrue(file("avc1", "opus").needsConversion)
        XCTAssertFalse(file("avc1", "mp4a.40.2").needsAudioConversion)
        XCTAssertFalse(file("avc1", "aac").needsAudioConversion)
    }

    func testTargetBitrateIsAboveSource() {
        XCTAssertEqual(file("vp9", kbps: 10_000).targetVideoBitrate, 12_500)
        XCTAssertEqual(file("av01.0.13M.08", kbps: 10_000).targetVideoBitrate, 16_000, "AV1 is more efficient")
        XCTAssertEqual(file("vp9", kbps: 100_000).targetVideoBitrate, 80_000, "capped")
    }

    func testTargetBitrateFallsBackToResolution() {
        XCTAssertEqual(file("vp9", height: 2160).targetVideoBitrate, 30_000)
        XCTAssertEqual(file("vp9", height: 1440).targetVideoBitrate, 16_000)
        XCTAssertEqual(file("vp9", height: 1080).targetVideoBitrate, 10_000)
        XCTAssertEqual(file("vp9", height: 720).targetVideoBitrate, 6_000)
        XCTAssertEqual(file("vp9").targetVideoBitrate, 10_000)
    }

    func testModeWording() {
        XCTAssertEqual(Mode.audio.count(1), "1 song")
        XCTAssertEqual(Mode.audio.count(31), "31 songs")
        XCTAssertEqual(Mode.video.count(2), "2 videos")
        XCTAssertEqual(Mode.audio.label, "Audio (MP3)")
        XCTAssertEqual(Mode.video.label, "Video")
    }
}

final class LinkDetectorTests: XCTestCase {
    func testRecognisesMediaLinks() {
        for link in ["https://www.youtube.com/watch?v=abc", "https://youtu.be/abc", "https://music.youtube.com/playlist?list=x",
                     "https://m.youtube.com/watch?v=abc", "  https://youtu.be/abc\n", "http://vimeo.com/1"] {
            XCTAssertEqual(LinkDetector.link(in: link), link.trimmingCharacters(in: .whitespacesAndNewlines), link)
        }
    }

    func testIgnoresOtherClipboardContent() {
        for text in ["hello", "https://example.com/page", "ftp://youtube.com/x", "notyoutube.com/x",
                     "https://evilyoutube.com/watch", "two words https://youtu.be/x", ""] {
            XCTAssertNil(LinkDetector.link(in: text), text)
        }
        XCTAssertNil(LinkDetector.link(in: nil))
    }

    func testPasteButtonAcceptsAnyWebLink() {
        XCTAssertEqual(LinkDetector.link(in: "https://example.com/video", anyHost: true), "https://example.com/video")
        XCTAssertNil(LinkDetector.link(in: "not a link", anyHost: true))
    }
}

final class ClipboardSuggesterTests: XCTestCase {
    private let link = "https://www.youtube.com/watch?v=abc"

    func testSuggestsACopiedLinkOncePerCopy() {
        var suggester = ClipboardSuggester()
        XCTAssertEqual(suggester.suggestion(clipboard: link, changeCount: 1), link)
        XCTAssertNil(suggester.suggestion(clipboard: link, changeCount: 1), "same copy: the user may have emptied the field on purpose")
        XCTAssertEqual(suggester.suggestion(clipboard: link, changeCount: 2), link, "copied again")
    }

    func testNeverSuggestsAQueuedLink() {
        var suggester = ClipboardSuggester()
        XCTAssertEqual(suggester.suggestion(clipboard: link, changeCount: 1), link)
        suggester.didQueue(link + "\n")
        XCTAssertNil(suggester.suggestion(clipboard: link, changeCount: 2), "copied again after queuing it")
        XCTAssertEqual(suggester.suggestion(clipboard: "https://youtu.be/other", changeCount: 3), "https://youtu.be/other")
    }

    func testQueuedLinkPastedByHandIsNotSuggestedEither() {
        var suggester = ClipboardSuggester()
        suggester.didQueue(link)  // pasted with ⌘V, never suggested
        XCTAssertNil(suggester.suggestion(clipboard: link, changeCount: 7))
    }

    func testSkipsLinksAlreadyInTheQueue() {
        var suggester = ClipboardSuggester()
        XCTAssertNil(suggester.suggestion(clipboard: link, changeCount: 1, isQueued: { $0 == self.link }))
    }

    func testIgnoresNonMediaClipboardContent() {
        var suggester = ClipboardSuggester()
        XCTAssertNil(suggester.suggestion(clipboard: "hello", changeCount: 1))
        XCTAssertNil(suggester.suggestion(clipboard: nil, changeCount: 2))
    }
}

final class FriendlyErrorTests: XCTestCase {
    func testKnownErrors() {
        XCTAssertTrue(FriendlyError.message(for: "'not a link' is not a valid URL. Set --default-search").contains("isn't supported"))
        XCTAssertTrue(FriendlyError.message(for: "Unsupported URL: https://example.com").contains("isn't supported"))
        XCTAssertTrue(FriendlyError.message(for: "[youtube] xxx: Video unavailable").contains("isn't available"))
        XCTAssertTrue(FriendlyError.message(for: "[youtube] xxx: This video is unavailable").contains("isn't available"))
        XCTAssertTrue(FriendlyError.message(for: "[youtube] xxx: Private video. Sign in if…").contains("isn't available"))
        XCTAssertTrue(FriendlyError.message(for: "Unable to download webpage: <urlopen error>").contains("Couldn't connect"))
        XCTAssertTrue(FriendlyError.message(for: "[youtube] x: Sign in to confirm you're not a bot").contains("blocking"))
    }

    func testUnknownErrorsLoseTheTechnicalPrefix() {
        XCTAssertEqual(FriendlyError.message(for: "[youtube] abc123: Something odd happened"), "Something odd happened")
        XCTAssertEqual(FriendlyError.message(for: "Plain message"), "Plain message")
    }
}

final class PreferencesTests: XCTestCase {
    private func makePrefs() -> Preferences {
        let suite = "MediaDownloaderTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return Preferences(defaults: UserDefaults(suiteName: suite)!)
    }

    func testDefaults() {
        let prefs = makePrefs()
        XCTAssertEqual(prefs.mode, .audio)
        XCTAssertEqual(prefs.folder(for: .audio).lastPathComponent, "Downloads")
        XCTAssertEqual(prefs.folder(for: .video).lastPathComponent, "Downloads")
    }

    func testRemembersModeAndOneFolderPerMode() throws {
        let prefs = makePrefs()
        let music = try makeTempDir(self, "music"), movies = try makeTempDir(self, "movies")
        prefs.mode = .video
        prefs.setFolder(music, for: .audio)
        prefs.setFolder(movies, for: .video)
        XCTAssertEqual(prefs.mode, .video)
        XCTAssertEqual(prefs.folder(for: .audio).path, music.path)
        XCTAssertEqual(prefs.folder(for: .video).path, movies.path)
    }

    func testFallsBackToDownloadsWhenFolderIsGone() {
        let prefs = makePrefs()
        prefs.setFolder(URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)"), for: .audio)
        XCTAssertEqual(prefs.folder(for: .audio).lastPathComponent, "Downloads")
    }
}
