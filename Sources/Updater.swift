import AppKit

/// Keeps the app itself up to date from the GitHub Releases of the repo named in Info.plist (`UpdateRepo`).
///
/// At launch it fetches the latest release; if it's newer than this app, it downloads the zip matching this
/// Mac's architecture, checks it, and swaps it in place of the running app once no download is in progress.
/// The new version is used the next time the app opens (or right away via `relaunch()`).
@MainActor
final class AppUpdater: ObservableObject {
    enum State: Equatable {
        case idle
        case downloading(version: String)
        case installed(version: String)
    }

    @Published private(set) var state: State = .idle

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let assets: [Asset]
    }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static var repo: String? {
        (Bundle.main.object(forInfoDictionaryKey: "UpdateRepo") as? String).flatMap { $0.isEmpty ? nil : $0 }
    }

    private static var assetName: String {
        #if arch(arm64)
        return "Media-Downloader-arm64.zip"
        #else
        return "Media-Downloader-x86_64.zip"
        #endif
    }

    private func log(_ message: String) {
        FileHandle.standardError.write(Data("updater: \(message)\n".utf8))
    }

    /// Checks for, downloads and installs an update. `isBusy` tells whether a download is running.
    func run(isBusy: @escaping @MainActor () -> Bool) async {
        guard let repo = Self.repo else { return }
        let fm = FileManager.default
        let appURL = Bundle.main.bundleURL
        let parent = appURL.deletingLastPathComponent()
        // Can't replace an app we can't write to (e.g. a standard user in /Applications, or a quarantined
        // app macOS runs from a read-only "translocated" copy).
        guard fm.isWritableFile(atPath: parent.path), !appURL.path.contains("/AppTranslocation/") else {
            log("app location not writable, skipping")
            return
        }

        // Staged next to the app so the final swap is on the same volume (a rename, not a copy).
        let staging = parent.appendingPathComponent(".Media Downloader update \(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }

        do {
            var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                log("no release found (\((response as? HTTPURLResponse)?.statusCode ?? 0))")
                return
            }
            let release = try JSONDecoder().decode(Release.self, from: data)
            let latest = release.tag_name.hasPrefix("v") ? String(release.tag_name.dropFirst()) : release.tag_name
            guard latest.compare(Self.currentVersion, options: .numeric) == .orderedDescending else {
                log("up to date (\(Self.currentVersion))")
                return
            }
            guard let asset = release.assets.first(where: { $0.name == Self.assetName }) else {
                log("release \(latest) has no \(Self.assetName)")
                return
            }

            log("downloading \(latest)")
            state = .downloading(version: latest)
            let (zip, zipResponse) = try await URLSession.shared.download(from: asset.browser_download_url)
            defer { try? fm.removeItem(at: zip) }
            guard (zipResponse as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("download failed") }

            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            try await Self.tool("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
            guard let newApp = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" }) else { throw UpdateError("no app in zip") }

            // Sanity checks: same app, the version we expect, and an intact code signature.
            let info = Bundle(url: newApp)
            guard info?.bundleIdentifier == Bundle.main.bundleIdentifier else { throw UpdateError("wrong bundle id") }
            guard info?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String == latest else {
                throw UpdateError("version mismatch")
            }
            try await Self.tool("/usr/bin/codesign", ["--verify", "--deep", "--strict", newApp.path])
            try? await Self.tool("/usr/bin/xattr", ["-dr", "com.apple.quarantine", newApp.path])

            // Don't swap the app (and its bundled ffmpeg) out from under a running download.
            while isBusy() { try await Task.sleep(nanoseconds: 3_000_000_000) }

            _ = try fm.replaceItemAt(appURL, withItemAt: newApp)
            log("installed \(latest)")
            state = .installed(version: latest)
        } catch {
            log("update failed: \(error)")
            state = .idle
        }
    }

    /// Quits and reopens the app so the freshly installed version runs.
    func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                       Bundle.main.bundleURL.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    private struct UpdateError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func tool(_ path: String, _ args: [String]) async throws {
        let code: Int32 = await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            p.terminationHandler = { cont.resume(returning: $0.terminationStatus) }
            do { try p.run() } catch { cont.resume(returning: -1) }
        }
        if code != 0 { throw UpdateError("\((path as NSString).lastPathComponent) failed (\(code))") }
    }
}
