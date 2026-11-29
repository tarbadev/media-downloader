import Foundation
import MediaDownloaderCore
import TestSupport
import XCTest

/// Checks the built .app itself, and that it launches and sets itself up. No network needed, and runs for
/// both architectures (Intel through Rosetta).
final class BundleTests: AppTestCase {
    private var info: [String: Any] {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
    }

    private var bin: URL { app.appendingPathComponent("Contents/Resources/bin") }

    private func archs(_ url: URL) throws -> [String] {
        try sh("/usr/bin/lipo", ["-archs", url.path]).output.split(separator: " ").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    func testInfoPlist() {
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "local.mediadownloader")
        XCTAssertEqual(info["CFBundleExecutable"] as? String, "MediaDownloader")
        XCTAssertEqual(info["LSMinimumSystemVersion"] as? String, "13.0")
        if let expected = TestEnv.env["EXPECTED_VERSION"] {
            XCTAssertEqual(info["CFBundleShortVersionString"] as? String, expected)
        }
        XCTAssertFalse((info["UpdateRepo"] as? String ?? "").isEmpty, "auto-update repo is set")
        let ats = info["NSAppTransportSecurity"] as? [String: Any]
        XCTAssertEqual(ats?["NSAllowsLocalNetworking"] as? Bool, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/Resources/AppIcon.icns").path))
    }

    func testBundledToolsAreThereForTheRightArchitecture() throws {
        let arch = AppUnderTest.arch
        XCTAssertEqual(try archs(app.appendingPathComponent("Contents/MacOS/MediaDownloader")).contains(arch), true)
        for tool in ["yt-dlp", "ffmpeg"] {
            let url = bin.appendingPathComponent(tool)
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: url.path), tool)
            XCTAssertTrue(try archs(url).contains(arch), "\(tool) runs on \(arch)")
        }
        let version = try String(contentsOf: bin.appendingPathComponent("yt-dlp.version"), encoding: .utf8)
        XCTAssertNotNil(version.range(of: #"^\d{4}\.\d{2}\.\d{2}"#, options: .regularExpression), version)

        let deno = bin.appendingPathComponent("deno")
        try TestEnv.require(FileManager.default.isExecutableFile(atPath: deno.path) || TestEnv.env["REQUIRE_DENO"] != "1",
                            "deno isn't bundled")
        if FileManager.default.isExecutableFile(atPath: deno.path) {
            XCTAssertTrue(try archs(deno).contains(arch), "deno runs on \(arch)")
        }
    }

    func testBundledToolsRun() throws {
        XCTAssertEqual(try sh(bin.appendingPathComponent("ffmpeg").path, ["-hide_banner", "-encoders"]).output.contains("hevc_videotoolbox"), true)
        let deno = bin.appendingPathComponent("deno")
        if FileManager.default.isExecutableFile(atPath: deno.path) {
            XCTAssertEqual(try sh(deno.path, ["--version"]).code, 0)
        }
    }

    func testCodeSignatureIsValid() throws {
        let result = try sh("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path])
        XCTAssertEqual(result.code, 0, result.output)
    }

    func testFirstLaunchInstallsYtdlpAndExplainsABadLink() async throws {
        let run = try await download("not a link", mode: .audio, timeout: 120)
        XCTAssertEqual(run.phase, "failed")
        XCTAssertEqual(run.error.map { $0.contains("isn't supported") }, true, run.error ?? run.log)
        let ytdlp = support.appendingPathComponent("yt-dlp")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: ytdlp.path), "yt-dlp installed into the support folder")
        XCTAssertEqual(try String(contentsOf: support.appendingPathComponent("yt-dlp.version"), encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                       try String(contentsOf: bin.appendingPathComponent("yt-dlp.version"), encoding: .utf8)
                        .trimmingCharacters(in: .whitespacesAndNewlines))
        XCTAssertEqual(try outputFiles(), [], "nothing written")
    }
}
