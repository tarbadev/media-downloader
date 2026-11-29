import Foundation

public enum Versions {
    /// Numeric comparison: "1.10.0" is newer than "1.9.3", "2026.11.23" than "2026.08.19".
    public static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }
}

/// The parts of a GitHub "latest release" API response the updater needs.
public struct ReleaseInfo: Decodable, Equatable, Sendable {
    public struct Asset: Decodable, Equatable, Sendable {
        public let name: String
        public let url: URL

        enum CodingKeys: String, CodingKey {
            case name
            case url = "browser_download_url"
        }

        public init(name: String, url: URL) {
            self.name = name
            self.url = url
        }
    }

    public let tag: String
    public let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case tag = "tag_name"
        case assets
    }

    public init(tag: String, assets: [Asset]) {
        self.tag = tag
        self.assets = assets
    }

    /// "v1.2.3" → "1.2.3"
    public var version: String { tag.hasPrefix("v") ? String(tag.dropFirst()) : tag }

    public func asset(named name: String) -> Asset? { assets.first { $0.name == name } }

    public static func latestURL(repo: String) -> URL {
        URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    }

    /// Name of the release zip for a CPU architecture ("arm64" or "x86_64").
    public static func assetName(arch: String) -> String { "Media-Downloader-\(arch).zip" }

    public static var currentArch: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

public struct UpdateError: Error, CustomStringConvertible, Equatable {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Replaces an installed .app with the one inside a downloaded release zip, after checking it.
public enum UpdateInstaller {
    /// Whether the app at `appURL` can be replaced: its folder must be writable, and it must not be running
    /// from the read-only "translocated" copy macOS uses for quarantined apps.
    public static func canReplace(_ appURL: URL) -> Bool {
        FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path)
            && !appURL.path.contains("/AppTranslocation/")
    }

    /// Unzips `zip`, checks the app inside (same bundle identifier, the expected version, intact code
    /// signature) and swaps it in place of `appURL`. On any failure `appURL` is left untouched.
    public static func install(zip: URL, replacing appURL: URL, expectedVersion: String,
                               bundleIdentifier: String?) async throws {
        let fm = FileManager.default
        // Staged next to the app so the swap is a rename on the same volume, not a copy.
        let staging = appURL.deletingLastPathComponent()
            .appendingPathComponent(".\(appURL.deletingPathExtension().lastPathComponent) update \(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        try await tool("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
        guard let newApp = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }) else { throw UpdateError("no app in the zip") }

        let bundle = Bundle(url: newApp)
        guard bundle?.bundleIdentifier == bundleIdentifier else { throw UpdateError("wrong bundle identifier") }
        let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        guard version == expectedVersion else {
            throw UpdateError("version mismatch: expected \(expectedVersion), got \(version ?? "none")")
        }
        do {
            try await tool("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
        } catch {
            throw UpdateError("invalid code signature")
        }
        try? await tool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])

        _ = try fm.replaceItemAt(appURL, withItemAt: newApp)
    }

    private static func tool(_ path: String, _ args: [String]) async throws {
        let code = await ProcessRunner().run(URL(fileURLWithPath: path), args, queue: DispatchQueue(label: "tool"))
        if code != 0 { throw UpdateError("\((path as NSString).lastPathComponent) failed (\(code))") }
    }
}
