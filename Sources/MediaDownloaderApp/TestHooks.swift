import AppKit
import Foundation
import MediaDownloaderCore

/// Launch arguments used by the end-to-end tests (read from UserDefaults' argument domain, e.g.
/// `MediaDownloader -autostartURL <url> -mode video -quitWhenDone YES`). None of them are set in normal use.
enum TestHooks {
    private static let defaults = UserDefaults.standard

    /// Queue this link (with the current/argument mode and folder) as soon as the window appears.
    static var autostartURL: String? { defaults.string(forKey: "autostartURL") }
    /// Quit once the queue has nothing left to do.
    static var quitWhenDone: Bool { defaults.bool(forKey: "quitWhenDone") }
    /// Cancel everything this many seconds after the test downloads were queued.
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

    /// Number of parallel downloads.
    static var parallel: Int? { defaults.object(forKey: "parallel") == nil ? nil : defaults.integer(forKey: "parallel") }

    /// Several downloads to queue at launch: path of a JSON file holding
    /// `[{"url": "…", "mode": "audio", "folder": "/path"}, …]`. (A file, because UserDefaults drops argument
    /// values that look like broken property lists, which JSON does.)
    static var queueEntries: [(url: String, mode: Mode, folder: URL)] {
        guard let path = defaults.string(forKey: "queueFile"), let data = FileManager.default.contents(atPath: path),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { return [] }
        return list.compactMap { entry in
            guard let url = entry["url"], let mode = Mode(rawValue: entry["mode"] ?? ""), let folder = entry["folder"] else { return nil }
            return (url, mode, URL(fileURLWithPath: folder, isDirectory: true))
        }
    }

    /// Save a PNG of the window here after `snapshotDelay` seconds (default 5), to check the UI without
    /// screen-recording permission.
    static var snapshotPath: String? { defaults.string(forKey: "snapshot") }
    static var snapshotDelay: Double { defaults.object(forKey: "snapshotDelay") == nil ? 5 : defaults.double(forKey: "snapshotDelay") }

    /// Renders the app's window into a PNG file.
    @MainActor
    static func snapshotWindow(to path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        report(["event": "snapshot", "path": path])
    }

    /// Writes a machine-readable event (`E2E {json}`) to stderr for the tests to pick up.
    static func report(_ event: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]) else { return }
        FileHandle.standardError.write(Data("E2E ".utf8) + data + Data("\n".utf8))
    }
}
