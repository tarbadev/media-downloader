import Foundation
import MediaDownloaderCore
import TestSupport
import XCTest

/// The built app under test: APP_PATH (absolute, or relative to the package root).
/// APP_ARCH is the architecture it was built for (default: this Mac's).
enum AppUnderTest {
    static func url() throws -> URL {
        let path = TestEnv.env["APP_PATH"] ?? ""
        try TestEnv.require(!path.isEmpty, "APP_PATH not set (point it at a built Media Downloader.app)")
        let url = path.hasPrefix("/") ? URL(fileURLWithPath: path) : TestEnv.packageRoot.appendingPathComponent(path)
        try TestEnv.require(FileManager.default.fileExists(atPath: url.path), "no app at \(url.path)")
        return url
    }

    static var arch: String { TestEnv.env["APP_ARCH"] ?? ReleaseInfo.currentArch }

    /// Whether this Mac can run the app's architecture (Intel builds run on Apple Silicon through Rosetta).
    static var canRun: Bool {
        arch == ReleaseInfo.currentArch || (try? sh("/usr/bin/arch", ["-x86_64", "/usr/bin/true"]).code) == 0
    }
}

/// One run of the app, driven through its test launch arguments (see TestHooks.swift in the app).
struct AppRun {
    var events: [[String: Any]] = []
    var log = ""
    var exitCode: Int32?

    var finished: [String: Any]? { events.last { $0["event"] as? String == "finished" } }
    var phase: String? { finished?["phase"] as? String }
    var files: [URL] { (finished?["files"] as? [String] ?? []).map { URL(fileURLWithPath: $0) } }
    var error: String? { finished?["error"] as? String }
    func updater(_ status: String) -> [String: Any]? {
        events.last { $0["event"] as? String == "updater" && $0["status"] as? String == status }
    }

    /// Launches `app` with `arguments` and waits until `done` is satisfied, the app exits, or `timeout`.
    static func launch(_ app: URL, _ arguments: [String], timeout: TimeInterval,
                       until done: @escaping (AppRun) -> Bool = { $0.finished != nil }) async throws -> AppRun {
        let p = Process()
        p.executableURL = app.appendingPathComponent("Contents/MacOS/MediaDownloader")
        p.arguments = arguments
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice

        let state = Locked(AppRun())
        try p.run()
        // Read the app's stderr on a background thread until it closes, line by line.
        let reader = DispatchGroup()
        reader.enter()
        DispatchQueue.global().async {
            let handle = err.fileHandleForReading
            var buffer = Data()
            while case let chunk = handle.availableData, !chunk.isEmpty {
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    state.mutate { run in
                        run.log += line + "\n"
                        if line.hasPrefix("E2E "),
                           let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(4).utf8)) as? [String: Any] {
                            run.events.append(json)
                        }
                    }
                }
            }
            reader.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning, Date() < deadline, !done(state.value) {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        // Give the app a moment to quit by itself (-quitWhenDone), then make sure it's gone.
        for _ in 0..<25 where p.isRunning { try await Task.sleep(nanoseconds: 200_000_000) }
        if p.isRunning { p.terminate() }
        for _ in 0..<25 where p.isRunning { try await Task.sleep(nanoseconds: 200_000_000) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        _ = reader.wait(timeout: .now() + 10)

        var run = state.value
        run.exitCode = p.isRunning ? nil : p.terminationStatus
        if !done(run) { XCTFail("app didn't finish within \(Int(timeout)) s. Log:\n\(run.log)") }
        return run
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value
    init(_ value: Value) { _value = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return _value }
    func mutate(_ body: (inout Value) -> Void) { lock.lock(); body(&_value); lock.unlock() }
}

/// Base class: a fresh output folder and support folder per test, and launch arguments that keep runs
/// isolated (no app update check, no yt-dlp self-update) unless a test asks otherwise.
class AppTestCase: XCTestCase {
    var app: URL!
    var output: URL!
    var support: URL!

    override func setUp() async throws {
        app = try AppUnderTest.url()
        try TestEnv.require(AppUnderTest.canRun, "can't run \(AppUnderTest.arch) apps on this Mac")
        output = try makeTempDir(self, "output")
        support = try makeTempDir(self, "support")
    }

    /// Tests that need the internet (GitHub). `E2E_NETWORK=0` skips them.
    func requireNetwork() throws {
        try TestEnv.skipIfDisabled("E2E_NETWORK", "network tests disabled")
    }

    /// Tests that download from YouTube. `E2E_YOUTUBE=0` skips them: YouTube blocks CI machines, so they run
    /// on a home connection instead (the pre-push hook).
    func requireYouTube() throws {
        try requireNetwork()
        try TestEnv.skipIfDisabled("E2E_YOUTUBE", "YouTube tests disabled")
    }

    func download(_ url: String, mode: Mode, extra: [String] = [], timeout: TimeInterval = 300) async throws -> AppRun {
        let run = try await AppRun.launch(app, [
            "-autostartURL", url, "-mode", mode.rawValue, "-folder.\(mode.rawValue)", output.path,
            "-supportDir", support.path, "-skipToolUpdate", "YES", "-noAppUpdate", "YES", "-quitWhenDone", "YES",
        ] + extra, timeout: timeout)
        if run.finished == nil { XCTFail("no result. Log:\n\(run.log)") }
        return run
    }

    /// All files under the output folder, relative to it, ignoring .DS_Store.
    func outputFiles() throws -> [String] {
        let enumerator = FileManager.default.enumerator(at: output, includingPropertiesForKeys: [.isRegularFileKey])
        var files: [String] = []
        while let url = enumerator?.nextObject() as? URL {
            if (try url.resourceValues(forKeys: [.isRegularFileKey])).isRegularFile == true, url.lastPathComponent != ".DS_Store" {
                files.append(String(url.resolvingSymlinksInPath().path.dropFirst(output.path.count + 1)))
            }
        }
        return files.sorted()
    }

    func assertFinished(_ run: AppRun, count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(run.phase, "finished", "error: \(run.error ?? "-")\nLog:\n\(run.log)", file: file, line: line)
        XCTAssertEqual(run.files.count, count, file: file, line: line)
        XCTAssertEqual(run.finished?["failed"] as? Int, 0, file: file, line: line)
        XCTAssertEqual(run.finished?["unconverted"] as? Int, 0, file: file, line: line)
    }
}
