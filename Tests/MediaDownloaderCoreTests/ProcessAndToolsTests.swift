import MediaDownloaderCore
import TestSupport
import XCTest

final class ProcessRunnerTests: XCTestCase {
    let queue = DispatchQueue(label: "runner-tests")

    func testDeliversEveryLineInOrderBeforeReturning() async {
        var lines: [String] = []
        let code = await ProcessRunner().run(URL(fileURLWithPath: "/usr/bin/seq"), ["1", "5000"], queue: queue,
                                             onStdout: { lines.append($0) })
        XCTAssertEqual(code, 0)
        XCTAssertEqual(lines, (1...5000).map(String.init))
    }

    func testSeparatesStdoutAndStderrAndReturnsExitCode() async {
        var out: [String] = [], err: [String] = []
        let code = await ProcessRunner().run(URL(fileURLWithPath: "/bin/sh"), ["-c", "echo out; echo err >&2; printf tail; exit 3"],
                                             queue: queue, onStdout: { out.append($0) }, onStderr: { err.append($0) })
        XCTAssertEqual(code, 3)
        XCTAssertEqual(out, ["out", "tail"], "last line without newline is delivered too")
        XCTAssertEqual(err, ["err"])
    }

    func testRunsInGivenDirectory() async throws {
        let dir = try makeTempDir(self)
        var out: [String] = []
        _ = await ProcessRunner().run(URL(fileURLWithPath: "/bin/pwd"), [], currentDirectory: dir, queue: queue,
                                      onStdout: { out.append($0) })
        XCTAssertEqual(out.first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }, dir.path)
    }

    func testMissingExecutableReportsAnError() async {
        var err: [String] = []
        let code = await ProcessRunner().run(URL(fileURLWithPath: "/nonexistent/tool"), [], queue: queue,
                                             onStderr: { err.append($0) })
        XCTAssertEqual(code, -1)
        XCTAssertEqual(err.count, 1)
        XCTAssertTrue(err[0].hasPrefix("ERROR:"))
    }

    func testInterruptStopsTheRunningCommand() async {
        let runner = ProcessRunner()
        let start = Date()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { runner.interrupt() }
        let code = await runner.run(URL(fileURLWithPath: "/bin/sleep"), ["30"], queue: queue)
        XCTAssertNotEqual(code, 0)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertFalse(runner.isRunning)
    }

    func testInterruptAlsoStopsWhatTheCommandStarted() async throws {
        let dir = try makeTempDir(self)
        let marker = dir.appendingPathComponent("child.pid")
        let runner = ProcessRunner()
        // A parent that ignores Ctrl-C and starts a long-running child (like yt-dlp running ffmpeg).
        let script = "trap '' INT; /bin/sleep 300 & echo $! > '\(marker.path)'; wait"
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { runner.interrupt() }
        let start = Date()
        _ = await runner.run(URL(fileURLWithPath: "/bin/bash"), ["-c", script], queue: queue)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8, "parent killed after the grace period")
        let child = try XCTUnwrap(Int32(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotEqual(kill(child, 0), 0, "child process was stopped too")
    }

    func testStopForQuitStopsTheWholeTreeBeforeReturning() async throws {
        let dir = try makeTempDir(self)
        let marker = dir.appendingPathComponent("child.pid")
        let runner = ProcessRunner()
        let task = Task { await runner.run(URL(fileURLWithPath: "/bin/bash"),
                                           ["-c", "/bin/sleep 300 & echo $! > '\(marker.path)'; wait"], queue: queue) }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(nanoseconds: 50_000_000) }
        let child = try XCTUnwrap(Int32(try String(contentsOf: marker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        runner.stop(timeout: 2)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNotEqual(kill(child, 0), 0, "child stopped")
        _ = await task.value
    }

    func testCaptureReturnsOutputOrNilOnFailureOrTimeout() async {
        let echo = await ProcessRunner.capture(URL(fileURLWithPath: "/bin/echo"), ["hi"], timeout: 10)
        XCTAssertEqual(echo, "hi\n")
        let failing = await ProcessRunner.capture(URL(fileURLWithPath: "/usr/bin/false"), [], timeout: 10)
        XCTAssertNil(failing)
        let start = Date()
        let slow = await ProcessRunner.capture(URL(fileURLWithPath: "/bin/sleep"), ["30"], timeout: 0.5)
        XCTAssertNil(slow)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }
}

final class ToolPathsTests: XCTestCase {
    /// A fake bundle "bin" folder with a yt-dlp stand-in that reports `updatedVersion` after `-U`.
    private func makeBundledBin(version: String, marker: String, updatedVersion: String = "2099.01.01") throws -> URL {
        let bin = try makeTempDir(self, "bin")
        let script = """
        #!/bin/sh
        # \(marker)
        case "$1" in
          --version) echo \(updatedVersion) ;;
          -U) exit 0 ;;
        esac
        """
        let ytdlp = bin.appendingPathComponent("yt-dlp")
        try script.write(to: ytdlp, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ytdlp.path)
        try version.write(to: bin.appendingPathComponent("yt-dlp.version"), atomically: true, encoding: .utf8)
        return bin
    }

    private func installedScript(_ tools: ToolPaths) throws -> String {
        try String(contentsOf: tools.ytdlp, encoding: .utf8)
    }

    func testFirstInstallCopiesBundledYtdlp() throws {
        let tools = ToolPaths(bundledBin: try makeBundledBin(version: "2026.01.01", marker: "v1"),
                              supportDir: try makeTempDir(self, "support").appendingPathComponent("nested"))
        try tools.install()
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: tools.ytdlp.path))
        XCTAssertEqual(tools.installedVersion, "2026.01.01")
        XCTAssertTrue(try installedScript(tools).contains("v1"))
    }

    func testNewerBundledVersionReplacesInstalledCopy() throws {
        let support = try makeTempDir(self, "support")
        try ToolPaths(bundledBin: try makeBundledBin(version: "2026.01.01", marker: "v1"), supportDir: support).install()
        let newer = ToolPaths(bundledBin: try makeBundledBin(version: "2026.02.01", marker: "v2"), supportDir: support)
        try newer.install()
        XCTAssertEqual(newer.installedVersion, "2026.02.01")
        XCTAssertTrue(try installedScript(newer).contains("v2"))
    }

    func testSelfUpdatedCopyIsKeptOverOlderBundledVersion() async throws {
        let support = try makeTempDir(self, "support")
        let tools = ToolPaths(bundledBin: try makeBundledBin(version: "2026.01.01", marker: "v1"), supportDir: support)
        try tools.install()
        await tools.selfUpdate()
        XCTAssertEqual(tools.installedVersion, "2099.01.01", "version reported after -U is recorded")
        try tools.install()
        XCTAssertEqual(tools.installedVersion, "2099.01.01", "not downgraded to the bundled copy")
    }

    func testQuarantineFlagIsRemoved() throws {
        let bin = try makeBundledBin(version: "2026.01.01", marker: "v1")
        let flag = "0081;00000000;Test;"
        XCTAssertEqual(setxattr(bin.appendingPathComponent("yt-dlp").path, "com.apple.quarantine", flag, flag.utf8.count, 0, 0), 0)
        let tools = ToolPaths(bundledBin: bin, supportDir: try makeTempDir(self, "support"))
        try tools.install()
        XCTAssertEqual(getxattr(tools.ytdlp.path, "com.apple.quarantine", nil, 0, 0, 0), -1)
    }

    func testFfmpegAndOptionalDenoComeFromTheBundle() throws {
        let bin = try makeBundledBin(version: "1", marker: "x")
        let tools = ToolPaths(bundledBin: bin, supportDir: try makeTempDir(self, "support"))
        XCTAssertEqual(tools.ffmpeg, bin.appendingPathComponent("ffmpeg"))
        XCTAssertNil(tools.deno, "no deno bundled")
        let deno = bin.appendingPathComponent("deno")
        try "#!/bin/sh\n".write(to: deno, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: deno.path)
        XCTAssertEqual(tools.deno, deno)
    }
}
