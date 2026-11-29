import Foundation
import MediaDownloaderCore
import TestSupport
import XCTest

/// The app updating itself: against a local fake release server serving a copy of the build under test
/// (so the exact build being released is proven installable), and against the real GitHub release.
final class UpdateTests: AppTestCase {
    private var server: Process?

    override func tearDown() {
        server?.terminate()
        server?.waitUntilExit()
        super.tearDown()
    }

    /// Copies the app under test into `dir` with another version number, re-signed.
    private func copyApp(version: String, into dir: URL) throws -> URL {
        let copy = dir.appendingPathComponent(app.lastPathComponent)
        XCTAssertEqual(try sh("/usr/bin/ditto", [app.path, copy.path]).code, 0)
        XCTAssertEqual(try sh("/usr/bin/plutil", ["-replace", "CFBundleShortVersionString", "-string", version,
                                                  copy.appendingPathComponent("Contents/Info.plist").path]).code, 0)
        let signed = try sh("/usr/bin/codesign", ["--force", "--sign", "-", copy.path])
        XCTAssertEqual(signed.code, 0, signed.output)
        return copy
    }

    private func version(of app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }

    /// Serves `dir` on localhost, with a GitHub-style latest.json announcing `version` and its zip.
    private func serveRelease(version: String, zipName: String, from dir: URL) throws -> URL {
        let port = Int.random(in: 20_000...40_000)
        let release: [String: Any] = [
            "tag_name": "v\(version)",
            "assets": [["name": ReleaseInfo.assetName(arch: AppUnderTest.arch),
                        "browser_download_url": "http://127.0.0.1:\(port)/\(zipName)"]],
        ]
        try JSONSerialization.data(withJSONObject: release).write(to: dir.appendingPathComponent("latest.json"))
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = ["-m", "http.server", "\(port)", "--bind", "127.0.0.1", "--directory", dir.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        server = p
        for _ in 0..<50 where (try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/latest.json")!)) == nil {
            Thread.sleep(forTimeInterval: 0.1)
        }
        return URL(string: "http://127.0.0.1:\(port)/latest.json")!
    }

    private func runUpdater(_ app: URL, feed: URL) async throws -> AppRun {
        try await AppRun.launch(app, ["-updateURL", feed.absoluteString, "-supportDir", support.path, "-skipToolUpdate", "YES"],
                                timeout: 180, until: { run in
                                    ["installed", "up-to-date", "failed", "skipped", "no-release"].contains { run.updater($0) != nil }
                                })
    }

    func testAppReplacesItselfWithANewerRelease() async throws {
        let installed = try copyApp(version: "0.0.1", into: try makeTempDir(self, "Applications"))
        let releaseDir = try makeTempDir(self, "release")
        let newer = try copyApp(version: "9999.0.0", into: try makeTempDir(self, "build"))
        XCTAssertEqual(try sh("/usr/bin/ditto", ["-c", "-k", "--keepParent", newer.path,
                                                 releaseDir.appendingPathComponent("update.zip").path]).code, 0)
        let feed = try serveRelease(version: "9999.0.0", zipName: "update.zip", from: releaseDir)

        let run = try await runUpdater(installed, feed: feed)
        XCTAssertNotNil(run.updater("downloading"), run.log)
        XCTAssertNotNil(run.updater("installed"), run.log)
        XCTAssertEqual(version(of: installed), "9999.0.0", "the app on disk was replaced")
        XCTAssertEqual(try sh("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.path]).code, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path),
                       [installed.lastPathComponent], "no staging folder left behind")

        // The updated app starts and reports the new version as current.
        let second = try await runUpdater(installed, feed: feed)
        XCTAssertNotNil(second.updater("up-to-date"), second.log)
    }

    func testAppStaysPutWhenAlreadyUpToDate() async throws {
        let installed = try copyApp(version: "9999.0.0", into: try makeTempDir(self, "Applications"))
        let feed = try serveRelease(version: "9999.0.0", zipName: "none.zip", from: try makeTempDir(self, "release"))
        let run = try await runUpdater(installed, feed: feed)
        XCTAssertNotNil(run.updater("up-to-date"), run.log)
        XCTAssertNil(run.updater("downloading"))
        XCTAssertEqual(version(of: installed), "9999.0.0")
    }

    func testBrokenDownloadLeavesAppUntouched() async throws {
        let installed = try copyApp(version: "0.0.1", into: try makeTempDir(self, "Applications"))
        let releaseDir = try makeTempDir(self, "release")
        try Data("not a zip".utf8).write(to: releaseDir.appendingPathComponent("update.zip"))
        let feed = try serveRelease(version: "9999.0.0", zipName: "update.zip", from: releaseDir)
        let run = try await runUpdater(installed, feed: feed)
        XCTAssertNotNil(run.updater("failed"), run.log)
        XCTAssertEqual(version(of: installed), "0.0.1")
        XCTAssertEqual(try sh("/usr/bin/codesign", ["--verify", "--deep", "--strict", installed.path]).code, 0)
    }

    /// The real GitHub API answer for this repo decodes and offers a zip for both architectures.
    func testPublishedReleaseOffersBothArchitectures() async throws {
        try requireNetwork()
        let repo = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["UpdateRepo"] as? String ?? ""
        var request = URLRequest(url: ReleaseInfo.latestURL(repo: repo))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if let token = TestEnv.env["GH_TOKEN"], !token.isEmpty { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { throw XCTSkip("no release published yet") }
        XCTAssertEqual(status, 200, String(decoding: data, as: UTF8.self))
        let release = try JSONDecoder().decode(ReleaseInfo.self, from: data)
        for arch in ["arm64", "x86_64"] {
            let asset = try XCTUnwrap(release.asset(named: ReleaseInfo.assetName(arch: arch)), "\(arch) zip in \(release.tag)")
            var head = URLRequest(url: asset.url)
            head.httpMethod = "HEAD"
            let (_, assetResponse) = try await URLSession.shared.data(for: head)
            XCTAssertEqual((assetResponse as? HTTPURLResponse)?.statusCode, 200, asset.url.absoluteString)
        }
    }
}
