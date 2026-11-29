import AppKit
import MediaDownloaderCore
import SwiftUI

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
            if let url = TestHooks.autostartURL {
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
                Label("Done! \(model.mode.count(files.count)) saved.", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                if failed > 0 {
                    Text("\(model.mode.count(failed)) couldn't be downloaded.")
                        .foregroundStyle(.secondary)
                }
                if unconverted > 0 {
                    Text("\(model.mode.count(unconverted)) couldn't be converted for Mac and may need VLC to play.")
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
                if model.updatingTools {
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
