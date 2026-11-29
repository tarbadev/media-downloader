import Foundation

/// Launch arguments used by the end-to-end tests (read from UserDefaults' argument domain, e.g.
/// `MediaDownloader -autostartURL <url> -mode video -quitWhenDone YES`). None of them are set in normal use.
enum TestHooks {
    private static let defaults = UserDefaults.standard

    /// Start downloading this link as soon as the window appears.
    static var autostartURL: String? { defaults.string(forKey: "autostartURL") }
    /// Quit after the download finishes (or fails).
    static var quitWhenDone: Bool { defaults.bool(forKey: "quitWhenDone") }
    /// Press Cancel this many seconds after the download starts.
    static var cancelAfter: Double? { defaults.object(forKey: "cancelAfter") == nil ? nil : defaults.double(forKey: "cancelAfter") }
    /// Only download these playlist items (yt-dlp `-I`), to keep tests short.
    static var playlistItems: String? { defaults.string(forKey: "playlistItems") }
    /// Use this folder instead of ~/Library/Application Support/Media Downloader.
    static var supportDir: URL? { defaults.string(forKey: "supportDir").map { URL(fileURLWithPath: $0, isDirectory: true) } }
    /// Don't run `yt-dlp -U` at launch.
    static var skipToolUpdate: Bool { defaults.bool(forKey: "skipToolUpdate") }
    /// Don't check for app updates.
    static var noAppUpdate: Bool { defaults.bool(forKey: "noAppUpdate") }
    /// Fetch the "latest release" JSON from here instead of the GitHub API.
    static var updateURL: URL? { defaults.string(forKey: "updateURL").flatMap(URL.init(string:)) }

    /// Writes a machine-readable event (`E2E {json}`) to stderr for the tests to pick up.
    static func report(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
        FileHandle.standardError.write(Data("E2E ".utf8) + data + Data("\n".utf8))
    }
}
