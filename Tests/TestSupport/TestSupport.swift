import AVFoundation
import Foundation
import XCTest

public enum TestEnv {
    public static var env: [String: String] { ProcessInfo.processInfo.environment }

    /// Root of the Swift package (this file is Tests/TestSupport/TestSupport.swift).
    public static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    /// In CI (REQUIRE_ALL_TESTS=1) a missing prerequisite fails the test instead of skipping it, so nothing
    /// is silently left untested before a release.
    public static func require(_ condition: Bool, _ message: String) throws {
        guard !condition else { return }
        if env["REQUIRE_ALL_TESTS"] == "1" { throw RequirementError(message: message) }
        throw XCTSkip(message)
    }

    /// Tests switched off on purpose (e.g. `E2E_YOUTUBE=0` in CI, where YouTube blocks the machines) are
    /// skipped even under REQUIRE_ALL_TESTS.
    public static func skipIfDisabled(_ flag: String, _ message: String) throws {
        if env[flag] == "0" { throw XCTSkip("\(message) (\(flag)=0)") }
    }

    struct RequirementError: Error, CustomStringConvertible {
        let message: String
        var description: String { "Missing test prerequisite (REQUIRE_ALL_TESTS=1): \(message)" }
    }

    /// ffmpeg for integration tests: $FFMPEG_PATH, or the copy build.sh downloads into vendor/.
    public static func ffmpeg() throws -> URL {
        let arch = ProcessInfo.processInfo.machineHardwareName == "arm64" ? "arm64" : "amd64"
        let path = env["FFMPEG_PATH"] ?? packageRoot.appendingPathComponent("vendor/ff-\(arch)/ffmpeg").path
        try require(FileManager.default.isExecutableFile(atPath: path), "ffmpeg not found at \(path) (run ./build.sh)")
        return URL(fileURLWithPath: path)
    }
}

extension ProcessInfo {
    public var machineHardwareName: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// A fresh temporary folder, deleted when the test ends.
public func makeTempDir(_ test: XCTestCase, _ name: String = "test") throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("MediaDownloaderTests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir.resolvingSymlinksInPath()
}

/// Runs a command synchronously; returns (exit code, stdout + stderr).
@discardableResult
public func sh(_ exe: String, _ args: [String]) throws -> (code: Int32, output: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    // A termination handler rather than waitUntilExit(), which can hang when called off the main thread.
    let exited = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in exited.signal() }
    try p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    exited.wait()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

/// What Apple's own media framework (the one QuickTime uses) sees in a file.
public struct MediaInfo {
    public var codecs: [String] = []        // FourCCs of all tracks, e.g. "hvc1", "aac ", ".mp3", "jpeg"
    public var isPlayable = false
    public var duration: Double = 0
    public var width = 0
    public var height = 0
    public var audioBitrate: Double = 0     // bits per second
    public var title: String?
    public var artist: String?
    public var album: String?
    public var trackNumber: String?
    public var hasArtwork = false

    public static func probe(_ url: URL) async throws -> MediaInfo {
        let asset = AVURLAsset(url: url)
        var info = MediaInfo()
        info.isPlayable = try await asset.load(.isPlayable)
        info.duration = try await asset.load(.duration).seconds
        for track in try await asset.load(.tracks) {
            let formats = try await track.load(.formatDescriptions)
            info.codecs += formats.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) }
            if track.mediaType == .video, info.width == 0, !formats.contains(where: { fourCC(CMFormatDescriptionGetMediaSubType($0)) == "jpeg" }) {
                let size = try await track.load(.naturalSize)
                info.width = Int(size.width)
                info.height = Int(size.height)
            }
            if track.mediaType == .audio { info.audioBitrate = Double(try await track.load(.estimatedDataRate)) }
        }
        let metadata = try await asset.load(.commonMetadata)
        func string(_ id: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first else { return nil }
            return try? await item.load(.stringValue)
        }
        info.title = await string(.commonIdentifierTitle, in: metadata)
        info.artist = await string(.commonIdentifierArtist, in: metadata)
        info.album = await string(.commonIdentifierAlbumName, in: metadata)
        info.hasArtwork = !AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).isEmpty
            || info.codecs.contains("jpeg")
        let all = try await asset.load(.metadata)
        info.trackNumber = await string(.id3MetadataTrackNumber, in: all)
        return info
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        String(decoding: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }, as: UTF8.self)
    }
}
