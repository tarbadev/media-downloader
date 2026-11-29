import MediaDownloaderCore
import TestSupport
import XCTest

final class VersionsTests: XCTestCase {
    func testNumericComparison() {
        XCTAssertTrue(Versions.isNewer("1.0.1", than: "1.0.0"))
        XCTAssertTrue(Versions.isNewer("1.10.0", than: "1.9.9"))
        XCTAssertTrue(Versions.isNewer("2.0.0", than: "1.99.99"))
        XCTAssertTrue(Versions.isNewer("2026.11.23", than: "2026.08.19"))
        XCTAssertTrue(Versions.isNewer("1.0.0", than: "0.0.0"))
        XCTAssertFalse(Versions.isNewer("1.0.0", than: "1.0.0"))
        XCTAssertFalse(Versions.isNewer("1.0.0", than: "1.0.1"))
    }
}

final class ReleaseInfoTests: XCTestCase {
    func testDecodesGitHubLatestReleaseResponse() throws {
        let json = """
        {"url": "https://api.github.com/...", "tag_name": "v1.2.3", "name": "v1.2.3", "draft": false,
         "assets": [
           {"name": "Media-Downloader-arm64.zip", "size": 1, "browser_download_url": "https://github.com/o/r/releases/download/v1.2.3/Media-Downloader-arm64.zip"},
           {"name": "Media-Downloader-x86_64.zip", "size": 1, "browser_download_url": "https://github.com/o/r/releases/download/v1.2.3/Media-Downloader-x86_64.zip"}
         ]}
        """
        let release = try JSONDecoder().decode(ReleaseInfo.self, from: Data(json.utf8))
        XCTAssertEqual(release.version, "1.2.3")
        XCTAssertEqual(release.asset(named: ReleaseInfo.assetName(arch: "arm64"))?.url.lastPathComponent, "Media-Downloader-arm64.zip")
        XCTAssertEqual(release.asset(named: ReleaseInfo.assetName(arch: "x86_64"))?.url.lastPathComponent, "Media-Downloader-x86_64.zip")
        XCTAssertNil(release.asset(named: "other.zip"))
    }

    func testVersionWithoutPrefixAndURLs() {
        XCTAssertEqual(ReleaseInfo(tag: "1.0.0", assets: []).version, "1.0.0")
        XCTAssertEqual(ReleaseInfo.latestURL(repo: "o/r").absoluteString, "https://api.github.com/repos/o/r/releases/latest")
        XCTAssertEqual(ReleaseInfo.assetName(arch: ReleaseInfo.currentArch),
                       ProcessInfo.processInfo.machineHardwareName == "arm64" ? "Media-Downloader-arm64.zip" : "Media-Downloader-x86_64.zip")
    }
}

/// Installs real (tiny, ad-hoc signed) app bundles from zips, the way the updater does.
final class UpdateInstallerTests: XCTestCase {
    let bundleID = "test.mediadownloader"

    /// Builds "Media Downloader.app" with a real Mach-O executable, signs it, and returns its URL.
    private func makeApp(in dir: URL, version: String, bundleID: String? = nil, sign: Bool = true) throws -> URL {
        let app = dir.appendingPathComponent("Media Downloader.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID ?? self.bundleID, "CFBundleShortVersionString": version,
                                    "CFBundleExecutable": "MediaDownloader", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: contents.appendingPathComponent("MacOS/MediaDownloader").path)
        try "v\(version)".write(to: contents.appendingPathComponent("Resources/version.txt"), atomically: true, encoding: .utf8)
        if sign {
            let result = try sh("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            XCTAssertEqual(result.code, 0, result.output)
        }
        return app
    }

    private func zip(_ app: URL, in dir: URL) throws -> URL {
        let zip = dir.appendingPathComponent("update.zip")
        XCTAssertEqual(try sh("/usr/bin/ditto", ["-c", "-k", "--keepParent", app.path, zip.path]).code, 0)
        return zip
    }

    private func installedVersion(_ app: URL) throws -> String {
        try String(contentsOf: app.appendingPathComponent("Contents/Resources/version.txt"), encoding: .utf8)
    }

    /// The installed app (v1.0.0) and an "Applications" folder holding only it.
    private func setUpInstalled() throws -> (app: URL, applications: URL) {
        let applications = try makeTempDir(self, "Applications")
        return (try makeApp(in: applications, version: "1.0.0"), applications)
    }

    private func assertUntouched(_ installed: (app: URL, applications: URL)) throws {
        XCTAssertEqual(try installedVersion(installed.app), "v1.0.0")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.applications.path), ["Media Downloader.app"],
                       "no staging folder left behind")
    }

    func testInstallsNewerVersionInPlace() async throws {
        let installed = try setUpInstalled()
        let update = try makeApp(in: try makeTempDir(self, "release"), version: "1.1.0")
        try await UpdateInstaller.install(zip: try zip(update, in: try makeTempDir(self, "dl")), replacing: installed.app,
                                          expectedVersion: "1.1.0", bundleIdentifier: bundleID)
        XCTAssertEqual(try installedVersion(installed.app), "v1.1.0")
        XCTAssertEqual(try sh("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.app.path]).code, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.applications.path), ["Media Downloader.app"])
    }

    func testRejectsADifferentApp() async throws {
        let installed = try setUpInstalled()
        let other = try makeApp(in: try makeTempDir(self, "release"), version: "1.1.0", bundleID: "com.example.other")
        await XCTAssertThrowsAsync(try await UpdateInstaller.install(zip: try zip(other, in: try makeTempDir(self, "dl")),
                                                                     replacing: installed.app, expectedVersion: "1.1.0",
                                                                     bundleIdentifier: bundleID))
        try assertUntouched(installed)
    }

    func testRejectsUnexpectedVersion() async throws {
        let installed = try setUpInstalled()
        let update = try makeApp(in: try makeTempDir(self, "release"), version: "1.0.5")
        await XCTAssertThrowsAsync(try await UpdateInstaller.install(zip: try zip(update, in: try makeTempDir(self, "dl")),
                                                                     replacing: installed.app, expectedVersion: "1.1.0",
                                                                     bundleIdentifier: bundleID))
        try assertUntouched(installed)
    }

    func testRejectsTamperedApp() async throws {
        let installed = try setUpInstalled()
        let update = try makeApp(in: try makeTempDir(self, "release"), version: "1.1.0")
        try "evil".write(to: update.appendingPathComponent("Contents/Resources/version.txt"), atomically: true, encoding: .utf8)
        await XCTAssertThrowsAsync(try await UpdateInstaller.install(zip: try zip(update, in: try makeTempDir(self, "dl")),
                                                                     replacing: installed.app, expectedVersion: "1.1.0",
                                                                     bundleIdentifier: bundleID))
        try assertUntouched(installed)
    }

    func testRejectsZipWithoutApp() async throws {
        let installed = try setUpInstalled()
        let dl = try makeTempDir(self, "dl")
        let junk = dl.appendingPathComponent("readme.txt")
        try "hi".write(to: junk, atomically: true, encoding: .utf8)
        let zip = dl.appendingPathComponent("update.zip")
        XCTAssertEqual(try sh("/usr/bin/ditto", ["-c", "-k", junk.path, zip.path]).code, 0)
        await XCTAssertThrowsAsync(try await UpdateInstaller.install(zip: zip, replacing: installed.app, expectedVersion: "1.1.0",
                                                                     bundleIdentifier: bundleID))
        try assertUntouched(installed)
    }

    func testCanReplaceOnlyWritableNonTranslocatedApps() throws {
        let installed = try setUpInstalled()
        XCTAssertTrue(UpdateInstaller.canReplace(installed.app))
        XCTAssertFalse(UpdateInstaller.canReplace(URL(fileURLWithPath: "/private/var/folders/x/AppTranslocation/ABC/d/Media Downloader.app")))
        XCTAssertFalse(UpdateInstaller.canReplace(URL(fileURLWithPath: "/System/Applications/Media Downloader.app")))
    }
}

func XCTAssertThrowsAsync<T>(_ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
