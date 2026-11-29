import Foundation

/// The bundled command-line tools. yt-dlp is copied to `supportDir` so it can update itself without
/// touching the (signed) app bundle; ffmpeg and deno are used straight from the bundle.
public struct ToolPaths: Sendable {
    public let bundledBin: URL
    public let supportDir: URL

    public init(bundledBin: URL, supportDir: URL) {
        self.bundledBin = bundledBin
        self.supportDir = supportDir
    }

    public static var defaultSupportDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Media Downloader", isDirectory: true)
    }

    public var ytdlp: URL { supportDir.appendingPathComponent("yt-dlp") }
    public var ffmpeg: URL { bundledBin.appendingPathComponent("ffmpeg") }
    public var deno: URL? {
        let url = bundledBin.appendingPathComponent("deno")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private var installedVersionFile: URL { supportDir.appendingPathComponent("yt-dlp.version") }

    private static func readVersion(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    public var bundledVersion: String { Self.readVersion(bundledBin.appendingPathComponent("yt-dlp.version")) }
    public var installedVersion: String { Self.readVersion(installedVersionFile) }

    /// Copies the bundled yt-dlp into `supportDir` if it's missing or older than the bundled one
    /// (e.g. right after the app itself was updated).
    public func install() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        if !fm.isExecutableFile(atPath: ytdlp.path) || Versions.isNewer(bundledVersion, than: installedVersion) {
            try? fm.removeItem(at: ytdlp)
            try fm.copyItem(at: bundledBin.appendingPathComponent("yt-dlp"), to: ytdlp)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ytdlp.path)
            try bundledVersion.write(to: installedVersionFile, atomically: true, encoding: .utf8)
        }
        removexattr(ytdlp.path, "com.apple.quarantine", 0)
    }

    /// Asks yt-dlp to update itself (`-U`), then records the version it reports.
    public func selfUpdate(timeout: TimeInterval = 120) async {
        _ = await ProcessRunner.capture(ytdlp, ["-U"], timeout: timeout)
        if let out = await ProcessRunner.capture(ytdlp, ["--version"], timeout: 60)?
            .trimmingCharacters(in: .whitespacesAndNewlines), !out.isEmpty {
            try? out.write(to: installedVersionFile, atomically: true, encoding: .utf8)
        }
    }
}
