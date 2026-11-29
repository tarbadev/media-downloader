import AppKit
import MediaDownloaderCore

/// Keeps the app itself up to date from the GitHub Releases of the repo named in Info.plist (`UpdateRepo`).
///
/// At launch it fetches the latest release; if it's newer than this app, it downloads the zip for this Mac's
/// architecture and installs it in place of the running app once no download is in progress. The new
/// version is used the next time the app opens (or right away via `relaunch()`).
@MainActor
final class AppUpdater: ObservableObject {
    enum State: Equatable {
        case idle
        case downloading(version: String)
        case installed(version: String)
    }

    @Published private(set) var state: State = .idle

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static var releaseURL: URL? {
        if let url = TestHooks.updateURL { return url }
        guard let repo = Bundle.main.object(forInfoDictionaryKey: "UpdateRepo") as? String, !repo.isEmpty else { return nil }
        return ReleaseInfo.latestURL(repo: repo)
    }

    private func log(_ status: String, _ detail: String = "") {
        FileHandle.standardError.write(Data("updater: \(status) \(detail)\n".utf8))
        TestHooks.report(["event": "updater", "status": status, "detail": detail])
    }

    /// Checks for, downloads and installs an update. `isBusy` tells whether a download is running.
    func run(isBusy: @escaping @MainActor () -> Bool) async {
        guard !TestHooks.noAppUpdate, let releaseURL = Self.releaseURL else { return }
        let appURL = Bundle.main.bundleURL
        guard UpdateInstaller.canReplace(appURL) else {
            log("skipped", "app location not writable")
            return
        }

        do {
            var request = URLRequest(url: releaseURL)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                log("no-release", "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
                return
            }
            let release = try JSONDecoder().decode(ReleaseInfo.self, from: data)
            guard Versions.isNewer(release.version, than: Self.currentVersion) else {
                log("up-to-date", Self.currentVersion)
                return
            }
            let assetName = ReleaseInfo.assetName(arch: ReleaseInfo.currentArch)
            guard let asset = release.asset(named: assetName) else {
                log("failed", "release \(release.version) has no \(assetName)")
                return
            }

            log("downloading", release.version)
            state = .downloading(version: release.version)
            let (zip, zipResponse) = try await URLSession.shared.download(from: asset.url)
            defer { try? FileManager.default.removeItem(at: zip) }
            guard (zipResponse as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError("download failed") }

            // Don't swap the app (and its bundled ffmpeg) out from under a running download.
            while isBusy() { try await Task.sleep(nanoseconds: 3_000_000_000) }

            try await UpdateInstaller.install(zip: zip, replacing: appURL, expectedVersion: release.version,
                                              bundleIdentifier: Bundle.main.bundleIdentifier)
            log("installed", release.version)
            state = .installed(version: release.version)
        } catch {
            log("failed", "\(error)")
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
}
