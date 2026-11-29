import AppKit
import MediaDownloaderCore
import SwiftUI

/// The state behind the window: what to download, where, and how it's going.
@MainActor
final class DownloadModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case running
        case finished(files: [URL], failed: Int, unconverted: Int)
        case failed(String)
    }

    @Published var link = ""
    @Published var mode: Mode {
        didSet {
            prefs.mode = mode
            folder = prefs.folder(for: mode)
        }
    }
    @Published var folder: URL {
        didSet { prefs.setFolder(folder, for: mode) }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?  // nil = indeterminate
    @Published private(set) var updatingTools = false

    let tools: ToolPaths
    private let prefs = Preferences()
    private let runner = ProcessRunner()
    private var setupTask: Task<Void, Never>?
    private var setupError: String?

    // Bookkeeping for the current run.
    private var cancelled = false
    private var runMode: Mode = .audio
    private var index: Int?
    private var total: Int?
    private var saved: [SavedFile] = []
    private var errors: [String] = []
    private var unconverted = 0

    init() {
        tools = ToolPaths(bundledBin: Bundle.main.resourceURL!.appendingPathComponent("bin", isDirectory: true),
                          supportDir: TestHooks.supportDir ?? ToolPaths.defaultSupportDir)
        mode = prefs.mode
        folder = prefs.folder(for: prefs.mode)

        setupTask = Task { [tools] in
            do {
                try tools.install()
            } catch {
                setupError = "The app couldn't set itself up: \(error.localizedDescription)"
                return
            }
            guard !TestHooks.skipToolUpdate else { return }
            updatingTools = true
            await tools.selfUpdate()
            updatingTools = false
        }
    }

    var isRunning: Bool { phase == .running }

    var canStart: Bool {
        !isRunning && !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Pre-fills the link field when the clipboard holds a media link and the field is empty.
    func fillFromClipboard(force: Bool = false) {
        guard force || (link.isEmpty && !isRunning) else { return }
        if let text = LinkDetector.link(in: NSPasteboard.general.string(forType: .string), anyHost: force) {
            link = text
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { folder = url }
    }

    func reveal() {
        if case .finished(let files, _, _) = phase, !files.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(files)
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    func reset() {
        phase = .idle
        link = ""
    }

    func cancel() {
        guard isRunning else { return }
        cancelled = true
        status = "Stopping…"
        runner.interrupt()
    }

    func start() {
        guard canStart else { return }
        let request = DownloadRequest(url: link.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode,
                                      folder: folder, ffmpeg: tools.ffmpeg, deno: tools.deno,
                                      playlistItems: TestHooks.playlistItems)
        let startedAt = Date()

        phase = .running
        status = "Getting ready…"
        progress = nil
        runMode = mode
        index = nil
        total = nil
        saved = []
        errors = []
        unconverted = 0
        cancelled = false

        if let delay = TestHooks.cancelAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.cancel() }
        }

        Task {
            // First launch: wait for yt-dlp to be installed and updated.
            await setupTask?.value
            if let setupError { finish(failure: setupError); return }

            var code: Int32 = 0
            if !cancelled {
                code = await runner.run(tools.ytdlp, request.arguments, currentDirectory: folder,
                                        onStdout: { line in MainActor.assumeIsolated { self.handle(line: line) } },
                                        onStderr: { line in
                                            MainActor.assumeIsolated {
                                                if let e = DownloaderEvent.errorMessage(fromStderr: line) { self.errors.append(e) }
                                            }
                                        })
            }
            if runMode == .video && !cancelled { await convertForMac() }
            if cancelled { PartialFiles.clean(folder: request.folder, since: startedAt, keep: saved.map(\.url)) }
            finish(code: code)
        }
    }

    private func handle(line: String) {
        guard !cancelled, let event = DownloaderEvent.parse(line) else { return }
        switch event {
        case .item(let index, let total, let title):
            self.index = index
            self.total = total
            status = ProgressMath.status(mode: runMode, index: index, total: total, title: title)
            progress = ProgressMath.overall(index: index, total: total, item: 0)
        case .progress(let isAudioStream, let fraction):
            let item = ProgressMath.item(mode: runMode, isAudioStream: isAudioStream, fraction: fraction)
            progress = ProgressMath.overall(index: index, total: total, item: item)
        case .saved(let file):
            saved.append(file)
        }
    }

    /// Re-encodes VP9/AV1 videos (and non-AAC audio) so they play in QuickTime, Photos and over AirPlay.
    private func convertForMac() async {
        let todo = saved.filter(\.needsConversion)
        let converter = Converter(ffmpeg: tools.ffmpeg)
        for (i, file) in todo.enumerated() {
            if cancelled { return }
            let name = file.url.deletingPathExtension().lastPathComponent
            status = todo.count > 1 ? "Converting for Mac (\(i + 1) of \(todo.count)) · \(name)" : "Converting for Mac · \(name)"
            progress = ProgressMath.overall(index: i + 1, total: todo.count, item: 0)
            let ok = await converter.convert(file, runner: runner) { item in
                MainActor.assumeIsolated {
                    self.progress = ProgressMath.overall(index: i + 1, total: todo.count, item: item)
                }
            }
            if !ok && !cancelled { unconverted += 1 }
        }
    }

    private func finish(code: Int32 = 0, failure: String? = nil) {
        let files = saved.map(\.url)
        if let failure {
            phase = .failed(failure)
        } else if cancelled {
            phase = files.isEmpty ? .idle : .finished(files: files, failed: 0, unconverted: unconverted)
        } else if files.isEmpty {
            phase = .failed(errors.first.map(FriendlyError.message(for:)) ?? "Something went wrong (code \(code)).")
        } else {
            phase = .finished(files: files, failed: errors.count, unconverted: unconverted)
            NSApp.requestUserAttention(.informationalRequest)
        }
        report()
    }

    private func report() {
        var event: [String: Any] = ["event": "finished", "cancelled": cancelled]
        switch phase {
        case .idle: event["phase"] = "idle"
        case .running: event["phase"] = "running"
        case .failed(let message): event["phase"] = "failed"; event["error"] = message
        case .finished(let files, let failed, let unconverted):
            event["phase"] = "finished"
            event["files"] = files.map(\.path)
            event["failed"] = failed
            event["unconverted"] = unconverted
        }
        TestHooks.report(event)
        if TestHooks.quitWhenDone { NSApp.terminate(nil) }
    }
}
