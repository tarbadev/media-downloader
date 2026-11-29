import Foundation

/// The tools a download needs.
public struct JobEnvironment: Sendable {
    public var ytdlp: URL
    public var ffmpeg: URL
    public var deno: URL?
    /// yt-dlp `-I` selection applied to every job (tests use it to keep playlists short).
    public var playlistItems: String?

    public init(ytdlp: URL, ffmpeg: URL, deno: URL? = nil, playlistItems: String? = nil) {
        self.ytdlp = ytdlp
        self.ffmpeg = ffmpeg
        self.deno = deno
        self.playlistItems = playlistItems
    }

    public init(tools: ToolPaths, playlistItems: String? = nil) {
        self.init(ytdlp: tools.ytdlp, ffmpeg: tools.ffmpeg, deno: tools.deno, playlistItems: playlistItems)
    }
}

/// Live state of a running job.
public struct JobProgress: Equatable, Sendable {
    public enum Stage: String, Codable, Sendable { case starting, downloading, converting }
    public var stage: Stage = .starting
    public var status = "Getting ready…"
    public var fraction: Double?     // nil = indeterminate
    public var title: String?
    public var playlistTitle: String?

    public init() {}
}

public struct JobResult: Equatable, Sendable {
    public var files: [URL] = []
    public var failed = 0           // items yt-dlp couldn't download
    public var unconverted = 0      // videos that couldn't be made Mac-playable
    public var error: String?       // set when nothing could be downloaded
    public var cancelled = false
}

/// Downloads one link (a video, song, album or playlist) and, for videos, converts what Macs can't play.
@MainActor
public final class DownloadJob {
    public let request: DownloadRequest
    private let environment: JobEnvironment
    private let runner = ProcessRunner()
    private let onProgress: (JobProgress) -> Void

    private var progress = JobProgress() { didSet { onProgress(progress) } }
    private var cancelled = false
    private var index: Int?
    private var total: Int?
    private var saved: [SavedFile] = []
    private var errors: [String] = []

    public init(url: String, mode: Mode, folder: URL, environment: JobEnvironment,
                onProgress: @escaping (JobProgress) -> Void = { _ in }) {
        self.environment = environment
        self.onProgress = onProgress
        request = DownloadRequest(url: url, mode: mode, folder: folder, ffmpeg: environment.ffmpeg,
                                  deno: environment.deno, playlistItems: environment.playlistItems)
    }

    public func cancel() {
        cancelled = true
        progress.status = "Stopping…"
        runner.interrupt()
    }

    /// Stops the job's process for app quit, without treating it as cancelled: partial downloads are kept so
    /// the item can resume next launch.
    public func stopForQuit() {
        runner.stop()
    }

    public func run() async -> JobResult {
        let startedAt = Date()
        try? FileManager.default.createDirectory(at: request.folder, withIntermediateDirectories: true)
        progress = JobProgress()

        var code: Int32 = 0
        if !cancelled {
            code = await runner.run(environment.ytdlp, request.arguments, currentDirectory: request.folder,
                                    onStdout: { line in MainActor.assumeIsolated { self.handle(line: line) } },
                                    onStderr: { line in
                                        MainActor.assumeIsolated {
                                            if let e = DownloaderEvent.errorMessage(fromStderr: line) { self.errors.append(e) }
                                        }
                                    })
        }
        var unconverted = 0
        if request.mode == .video && !cancelled { unconverted = await convertForMac() }

        var result = JobResult(files: saved.map(\.url), unconverted: unconverted, cancelled: cancelled)
        if cancelled {
            PartialFiles.clean(folder: request.folder, since: startedAt, keep: result.files)
        } else if result.files.isEmpty {
            result.error = errors.first.map(FriendlyError.message(for:)) ?? "Something went wrong (code \(code))."
        } else {
            result.failed = errors.count
        }
        return result
    }

    private func handle(line: String) {
        guard !cancelled, let event = DownloaderEvent.parse(line) else { return }
        switch event {
        case .item(let index, let total, let playlist, let title):
            self.index = index
            self.total = total
            if (total ?? 0) > 1, let playlist { progress.playlistTitle = playlist }
            progress.stage = .downloading
            progress.title = progress.title ?? title
            progress.status = ProgressMath.status(mode: request.mode, index: index, total: total, title: title)
            progress.fraction = ProgressMath.overall(index: index, total: total, item: 0)
        case .progress(let isAudioStream, let fraction):
            progress.stage = .downloading
            let item = ProgressMath.item(mode: request.mode, isAudioStream: isAudioStream, fraction: fraction)
            progress.fraction = ProgressMath.overall(index: index, total: total, item: item)
            if (total ?? 0) <= 1 { progress.status = "Downloading · \(Int(item * 100))%" }
        case .saved(let file):
            saved.append(file)
        }
    }

    /// Re-encodes VP9/AV1 videos (and non-AAC audio) so they play in QuickTime, Photos and over AirPlay.
    /// Returns how many couldn't be converted.
    private func convertForMac() async -> Int {
        let todo = saved.filter(\.needsConversion)
        let converter = Converter(ffmpeg: environment.ffmpeg)
        var failures = 0
        for (i, file) in todo.enumerated() {
            if cancelled { break }
            let name = file.url.deletingPathExtension().lastPathComponent
            progress.stage = .converting
            progress.status = todo.count > 1 ? "Converting for Mac (\(i + 1) of \(todo.count)) · \(name)" : "Converting for Mac · \(name)"
            progress.fraction = ProgressMath.overall(index: i + 1, total: todo.count, item: 0)
            let ok = await converter.convert(file, runner: runner) { item in
                MainActor.assumeIsolated {
                    self.progress.fraction = ProgressMath.overall(index: i + 1, total: todo.count, item: item)
                }
            }
            if !ok && !cancelled { failures += 1 }
        }
        return failures
    }
}
