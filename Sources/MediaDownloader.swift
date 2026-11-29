import AppKit
import SwiftUI

// MARK: - App

@main
struct MediaDownloaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = DownloadModel()
    @StateObject private var updater = AppUpdater()

    var body: some Scene {
        Window("Media Downloader", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(updater)
                .task { await updater.run(isBusy: { model.isRunning }) }
        }
        .windowResizability(.contentSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Bundled tools

enum Tools {
    static let fm = FileManager.default

    static var bundledBin: URL { Bundle.main.resourceURL!.appendingPathComponent("bin", isDirectory: true) }

    /// yt-dlp lives in Application Support so it can update itself (the app bundle stays untouched).
    static var supportDir: URL {
        fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Media Downloader", isDirectory: true)
    }

    static var ytdlp: URL { supportDir.appendingPathComponent("yt-dlp") }
    static var ffmpeg: URL { bundledBin.appendingPathComponent("ffmpeg") }
    static var deno: URL? {
        let url = bundledBin.appendingPathComponent("deno")
        return fm.isExecutableFile(atPath: url.path) ? url : nil
    }

    private static var bundledVersion: String {
        (try? String(contentsOf: bundledBin.appendingPathComponent("yt-dlp.version"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    private static var installedVersionFile: URL { supportDir.appendingPathComponent("yt-dlp.version") }

    private static var installedVersion: String {
        (try? String(contentsOf: installedVersionFile, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    /// Copies the bundled yt-dlp into Application Support if missing or older than the bundled one.
    static func install() throws {
        try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let exists = fm.isExecutableFile(atPath: ytdlp.path)
        if !exists || bundledVersion.compare(installedVersion, options: .numeric) == .orderedDescending {
            try? fm.removeItem(at: ytdlp)
            try fm.copyItem(at: bundledBin.appendingPathComponent("yt-dlp"), to: ytdlp)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ytdlp.path)
            try bundledVersion.write(to: installedVersionFile, atomically: true, encoding: .utf8)
        }
        removexattr(ytdlp.path, "com.apple.quarantine", 0)
    }

    /// Asks yt-dlp to update itself, then records the new version.
    static func selfUpdate() async {
        _ = await capture(ytdlp, ["-U"], timeout: 120)
        if let out = await capture(ytdlp, ["--version"], timeout: 60)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !out.isEmpty {
            try? out.write(to: installedVersionFile, atomically: true, encoding: .utf8)
        }
    }

    /// Runs a command and returns its stdout (nil on failure/timeout).
    private static func capture(_ exe: URL, _ args: [String], timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { cont in
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            let out = Pipe()
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { if p.isRunning { p.terminate() } }
            p.terminationHandler = { proc in
                let data = out.fileHandleForReading.readDataToEndOfFile()
                cont.resume(returning: proc.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil)
            }
            do { try p.run() } catch { cont.resume(returning: nil) }
        }
    }
}

// MARK: - Model

enum Mode: String, CaseIterable, Identifiable {
    case audio, video
    var id: String { rawValue }
    var label: String { self == .audio ? "Audio (MP3)" : "Video" }
    var noun: String { self == .audio ? "song" : "video" }
}

/// A file yt-dlp finished, with what's needed to decide whether it must be converted for Mac playback.
struct SavedFile: Equatable {
    var url: URL
    var vcodec: String
    var acodec: String
    var kbps: Double?
    var height: Int?
    var duration: Double?

    /// QuickTime/AirPlay play H.264 and HEVC; VP9 and AV1 (YouTube's 1440p/4K streams) need converting.
    var needsVideoConversion: Bool {
        let c = vcodec.lowercased()
        if c == "none" || c.isEmpty || c == "na" { return false }
        return !["avc", "h264", "hev", "hvc", "h265"].contains { c.hasPrefix($0) }
    }

    var needsAudioConversion: Bool {
        let c = acodec.lowercased()
        if c == "none" || c.isEmpty || c == "na" { return false }
        return !(c.hasPrefix("mp4a") || c.hasPrefix("aac"))
    }

    /// HEVC bitrate a bit above the source's, so the conversion is visually lossless.
    var targetVideoBitrate: Int {
        let factor = vcodec.lowercased().hasPrefix("av01") ? 1.6 : 1.25
        if let kbps, kbps > 0 { return min(Int(kbps * factor), 80_000) }
        switch height ?? 1080 {
        case 2160...: return 30_000
        case 1440...: return 16_000
        case 1080...: return 10_000
        default: return 6_000
        }
    }
}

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
            UserDefaults.standard.set(mode.rawValue, forKey: "mode")
            folder = Self.savedFolder(for: mode)
        }
    }
    @Published var folder: URL {
        didSet { UserDefaults.standard.set(folder.path, forKey: "folder.\(mode.rawValue)") }
    }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?  // nil = indeterminate
    @Published private(set) var updating = false

    private var process: Process?
    private var cancelled = false
    private var setupTask: Task<Void, Never>?
    private var setupError: String?

    // Bookkeeping for the current run.
    private var runMode: Mode = .audio
    private var index: Int?
    private var total: Int?
    private var saved: [SavedFile] = []
    private var errors: [String] = []
    private var unconverted = 0

    init() {
        let mode = Mode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .audio
        self.mode = mode
        self.folder = Self.savedFolder(for: mode)

        setupTask = Task {
            do {
                try Tools.install()
            } catch {
                setupError = "The app couldn't set itself up: \(error.localizedDescription)"
                return
            }
            updating = true
            await Tools.selfUpdate()
            updating = false
        }
    }

    private static func savedFolder(for mode: Mode) -> URL {
        if let path = UserDefaults.standard.string(forKey: "folder.\(mode.rawValue)"),
           FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
    }

    var isRunning: Bool { phase == .running }

    var canStart: Bool {
        !isRunning && !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Pre-fills the link field when the clipboard holds a link and the field is empty.
    func fillFromClipboard(force: Bool = false) {
        guard force || (link.isEmpty && !isRunning) else { return }
        guard let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: text), let scheme = url.scheme, scheme.hasPrefix("http") else { return }
        if force || Self.looksLikeMediaLink(url) { link = text }
    }

    private static func looksLikeMediaLink(_ url: URL) -> Bool {
        let host = url.host?.lowercased() ?? ""
        return ["youtube.com", "youtu.be", "vimeo.com", "soundcloud.com", "bandcamp.com"].contains { host.hasSuffix($0) }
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
        cancelled = true
        status = "Stopping…"
        guard let p = process, p.isRunning else { return }
        p.interrupt()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }

    func start() {
        guard canStart else { return }
        let url = link.trimmingCharacters(in: .whitespacesAndNewlines)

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

        Task {
            // Wait for first-launch setup / update check to finish.
            await setupTask?.value
            if let setupError { phase = .failed(setupError); return }
            if cancelled { phase = .idle; return }

            let code = await run(Tools.ytdlp, ytdlpArguments(for: url),
                                 onStdout: { self.handleDownloader(line: $0) },
                                 onStderr: { self.handleDownloader(error: $0) })

            if runMode == .video && !cancelled { await convertForMac() }
            finish(code: code)
        }
    }

    // MARK: Downloading

    private func ytdlpArguments(for url: String) -> [String] {
        var args = [
            "--ignore-config", "--no-update", "--no-warnings",
            "--newline", "--progress", "--no-simulate",
            "--embed-metadata", "--embed-thumbnail", "--convert-thumbnails", "jpg",
            "--parse-metadata", "%(playlist_index|)s:%(track_number)s",
            // A song/video link that also mentions a playlist downloads just that item.
            "--no-playlist",
            "--ignore-errors", "--no-mtime",
            "--ffmpeg-location", Tools.ffmpeg.path,
            "-P", folder.path,
            // Playlists/albums go into their own folder with numbered items.
            "-o", "%(playlist_title|.)s/%(playlist_index&{:02d} - |)s%(title)s.%(ext)s",
            "--print", "before_dl:ITEM\t%(playlist_index|)s\t%(n_entries|)s\t%(title)s",
            "--print", "after_move:SAVED\t%(vcodec|)s\t%(acodec|)s\t%(vbr,tbr|)s\t%(height|)s\t%(duration|)s\t%(filepath)s",
            "--progress-template", "download:PROGRESS\t%(info.vcodec)s\t%(progress._percent_str)s",
        ]
        switch runMode {
        case .audio:
            // Best audio, converted to the highest-quality MP3 setting.
            args += ["-f", "bestaudio/best", "-x", "--audio-format", "mp3", "--audio-quality", "0"]
        case .video:
            // Highest resolution & frame rate first; at equal resolution prefer SDR and Mac-native
            // H.264 + AAC (no conversion needed). Anything else is converted to HEVC afterwards.
            args += ["-f", "bv*+ba/b", "-S", "res,fps,+hdr,vcodec:h264,acodec:aac",
                     "--merge-output-format", "mp4", "--embed-chapters"]
        }
        if let deno = Tools.deno { args += ["--js-runtimes", "deno:\(deno.path)"] }
        args += ["--", url]
        return args
    }

    private func handleDownloader(line: String) {
        let parts = line.components(separatedBy: "\t")
        guard !cancelled else { return }
        switch parts[0] {
        case "ITEM" where parts.count >= 4:
            index = Int(parts[1])
            total = Int(parts[2])
            let title = parts[3...].joined(separator: "\t")
            if let index, let total, total > 1 {
                status = "\(runMode.noun.capitalized) \(index) of \(total) · \(title)"
            } else {
                status = title
            }
            updateProgress(item: 0)
        case "PROGRESS" where parts.count >= 3:
            let pct = (Double(parts[2].trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "%", with: "")) ?? 0) / 100
            // Videos come down as two streams: picture (~90% of the bytes), then sound.
            let isAudioStream = parts[1] == "none"
            updateProgress(item: runMode == .video ? (isAudioStream ? 0.9 + 0.1 * pct : 0.9 * pct) : pct)
        case "SAVED" where parts.count >= 7:
            saved.append(SavedFile(url: URL(fileURLWithPath: parts[6...].joined(separator: "\t")),
                                   vcodec: parts[1], acodec: parts[2], kbps: Double(parts[3]),
                                   height: Int(parts[4]), duration: Double(parts[5])))
        default:
            break
        }
    }

    private func handleDownloader(error line: String) {
        if line.hasPrefix("ERROR:") {
            errors.append(String(line.dropFirst("ERROR:".count)).trimmingCharacters(in: .whitespaces))
        }
    }

    private func updateProgress(item: Double) {
        if let index, let total, total > 1 {
            progress = (Double(index - 1) + item) / Double(total)
        } else {
            progress = item
        }
    }

    // MARK: Converting

    /// Re-encodes VP9/AV1 videos (and non-AAC audio) so they play in QuickTime, Photos and over AirPlay.
    private func convertForMac() async {
        let todo = saved.filter { $0.needsVideoConversion || $0.needsAudioConversion }
        for (i, file) in todo.enumerated() {
            if cancelled { return }
            let name = file.url.deletingPathExtension().lastPathComponent
            status = todo.count > 1
                ? "Converting for Mac (\(i + 1) of \(todo.count)) · \(name)"
                : "Converting for Mac · \(name)"
            progress = todo.count > 1 ? Double(i) / Double(todo.count) : 0

            let tmp = file.url.deletingPathExtension().appendingPathExtension("converting.mp4")
            var args = ["-hide_banner", "-loglevel", "error", "-nostats", "-y", "-i", file.url.path,
                        "-map", "0", "-map_metadata", "0", "-map_chapters", "0", "-c", "copy"]
            if file.needsVideoConversion {
                // Only the main picture is re-encoded; the embedded cover image is copied as-is.
                args += ["-c:v:0", "hevc_videotoolbox", "-b:v:0", "\(file.targetVideoBitrate)k",
                         "-tag:v:0", "hvc1", "-pix_fmt:v:0", "yuv420p"]
            }
            if file.needsAudioConversion {
                args += ["-c:a", "aac_at", "-b:a", "256k"]
            }
            args += ["-movflags", "+faststart", "-progress", "pipe:1", tmp.path]

            let duration = file.duration ?? 0
            let code = await run(Tools.ffmpeg, args, onStdout: { [weak self] line in
                guard let self, duration > 0, line.hasPrefix("out_time_us="),
                      let us = Double(line.dropFirst("out_time_us=".count)) else { return }
                let item = min(max(us / 1_000_000 / duration, 0), 1)
                self.progress = todo.count > 1 ? (Double(i) + item) / Double(todo.count) : item
            }, onStderr: { _ in })

            if code == 0 && !cancelled {
                _ = try? FileManager.default.replaceItemAt(file.url, withItemAt: tmp)
            } else {
                try? FileManager.default.removeItem(at: tmp)
                if !cancelled { unconverted += 1 }
            }
        }
    }

    // MARK: Running processes

    /// Runs a command, delivering its output line by line on the main thread, in order.
    private func run(_ exe: URL, _ args: [String],
                     onStdout: @escaping @MainActor (String) -> Void,
                     onStderr: @escaping @MainActor (String) -> Void) async -> Int32 {
        await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            let p = Process()
            p.executableURL = exe
            p.arguments = args
            p.currentDirectoryURL = folder
            let out = Pipe(), err = Pipe()
            p.standardOutput = out
            p.standardError = err
            do {
                try p.run()
            } catch {
                errors.append("Couldn't start \(exe.lastPathComponent): \(error.localizedDescription)")
                cont.resume(returning: -1)
                return
            }
            process = p

            let group = DispatchGroup()
            for (pipe, handler) in [(out, onStdout), (err, onStderr)] {
                group.enter()
                DispatchQueue.global().async {
                    let handle = pipe.fileHandleForReading
                    var buffer = Data()
                    func emit(_ bytes: Data) {
                        let line = String(decoding: bytes, as: UTF8.self)
                        DispatchQueue.main.async { MainActor.assumeIsolated { handler(line) } }
                    }
                    while case let chunk = handle.availableData, !chunk.isEmpty {
                        buffer.append(chunk)
                        while let nl = buffer.firstIndex(of: 0x0A) {
                            emit(buffer[buffer.startIndex..<nl])
                            buffer.removeSubrange(buffer.startIndex...nl)
                        }
                    }
                    if !buffer.isEmpty { emit(buffer) }
                    group.leave()
                }
            }
            group.notify(queue: .global()) {
                p.waitUntilExit()
                let code = p.terminationStatus
                DispatchQueue.main.async { cont.resume(returning: code) }
            }
        }
    }

    private func finish(code: Int32) {
        process = nil
        defer { FileHandle.standardError.write(Data("finished: \(phase)\n".utf8)) }
        let files = saved.map(\.url)
        if cancelled {
            phase = files.isEmpty ? .idle : .finished(files: files, failed: 0, unconverted: unconverted)
            return
        }
        if files.isEmpty {
            phase = .failed(Self.friendly(errors.first) ?? "Something went wrong (code \(code)).")
        } else {
            phase = .finished(files: files, failed: errors.count, unconverted: unconverted)
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private static func friendly(_ error: String?) -> String? {
        guard let error else { return nil }
        let e = error.lowercased()
        if e.contains("is not a valid url") || e.contains("unsupported url") {
            return "That link isn't supported. Copy the link of a video, song, album or playlist and try again."
        }
        if e.contains("private video") || e.contains("unavailable") || e.contains("not available") {
            return "This video isn't available (it may be private or removed)."
        }
        if e.contains("unable to download") || e.contains("nodename nor servname") || e.contains("timed out")
            || e.contains("network") {
            return "Couldn't connect. Check the internet connection and try again."
        }
        if e.contains("sign in to confirm") {
            return "YouTube is blocking downloads right now. Try again later."
        }
        // Drop yt-dlp's "[youtube] abc123: " prefix from anything else.
        return error.replacingOccurrences(of: #"^\[[^\]]+\] [^:]+: "#, with: "", options: .regularExpression)
    }
}

// MARK: - UI

struct ContentView: View {
    @EnvironmentObject private var model: DownloadModel
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            Picker("Download", selection: $model.mode) {
                ForEach(Mode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .disabled(model.isRunning)
            linkField
            folderField
            Divider()
            statusArea
                .frame(minHeight: 70, alignment: .top)
            footer
        }
        .padding(24)
        .frame(width: 520)
        .onAppear {
            // Test hook: `MediaDownloader -autostartURL <url> [-mode video] [-folder.video <dir>]`
            // starts a download right away.
            if let url = UserDefaults.standard.string(forKey: "autostartURL") {
                model.link = url
                model.start()
            } else {
                model.fillFromClipboard()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.fillFromClipboard()
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, !model.isRunning else { return false }
            model.link = url.absoluteString
            return true
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text("Media Downloader").font(.title2.bold())
                Text(model.mode == .audio
                     ? "Paste a link to a song, album or playlist. You'll get MP3 files."
                     : "Paste a link to a video or playlist. You'll get MP4 videos in the best quality.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var linkField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Link").font(.headline)
            HStack {
                TextField("https://www.youtube.com/…", text: $model.link)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit { model.start() }
                Button("Paste") { model.fillFromClipboard(force: true) }
                    .controlSize(.large)
            }
            .disabled(model.isRunning)
        }
    }

    private var folderField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Save to").font(.headline)
            HStack {
                HStack(spacing: 8) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: model.folder.path))
                        .resizable()
                        .frame(width: 20, height: 20)
                    Text(model.folder.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                .help(model.folder.path)
                Button("Change…") { model.chooseFolder() }
                    .controlSize(.large)
            }
            .disabled(model.isRunning)
        }
    }

    @ViewBuilder
    private var statusArea: some View {
        switch model.phase {
        case .idle:
            downloadButton

        case .running:
            VStack(alignment: .leading, spacing: 10) {
                Text(model.status)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let p = model.progress {
                    ProgressView(value: p)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { model.cancel() }
                }
            }

        case .finished(let files, let failed, let unconverted):
            VStack(alignment: .leading, spacing: 10) {
                Label("Done! \(count(files.count)) saved.", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                if failed > 0 {
                    Text("\(count(failed)) couldn't be downloaded.")
                        .foregroundStyle(.secondary)
                }
                if unconverted > 0 {
                    Text("\(count(unconverted)) couldn't be converted for Mac and may need VLC to play.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Show in Finder") { model.reveal() }
                        .controlSize(.large)
                    Spacer()
                    Button("Download another") { model.reset() }
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                }
            }

        case .failed(let message):
            VStack(alignment: .leading, spacing: 10) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                downloadButton
            }
        }
    }

    private func count(_ n: Int) -> String {
        let noun = model.mode.noun
        return n == 1 ? "1 \(noun)" : "\(n) \(noun)s"
    }

    private var downloadButton: some View {
        Button {
            model.start()
        } label: {
            Label("Download", systemImage: "arrow.down.circle.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .keyboardShortcut(.defaultAction)
        .disabled(!model.canStart)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Text("Version \(AppUpdater.currentVersion)")
            Spacer()
            switch updater.state {
            case .downloading(let version):
                ProgressView().controlSize(.small)
                Text("Downloading version \(version)…")
            case .installed(let version):
                Image(systemName: "sparkles")
                Text("Updated to version \(version).")
                if !model.isRunning {
                    Button("Restart now") { updater.relaunch() }
                        .buttonStyle(.link)
                }
            case .idle:
                if model.updating {
                    ProgressView().controlSize(.small)
                    Text("Checking for updates…")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(height: 14)
    }
}
