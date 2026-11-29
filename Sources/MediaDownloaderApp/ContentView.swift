import AppKit
import MediaDownloaderCore
import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var queue: DownloadQueue
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        VStack(spacing: 0) {
            AddBar()
                .padding(20)
            Divider()
            if queue.items.isEmpty {
                EmptyQueue()
            } else {
                List {
                    ForEach(queue.items) { item in
                        QueueRow(item: item)
                            .listRowSeparator(.visible)
                    }
                }
                .listStyle(.inset(alternatesRowBackgrounds: false))
            }
            Divider()
            Footer()
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
        }
        .frame(minWidth: 680, minHeight: 460)
        .onAppear {
            model.runTestHooks()
            model.fillFromClipboard()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.fillFromClipboard()
        }
        .dropDestination(for: URL.self) { urls, _ in
            for url in urls where url.scheme?.hasPrefix("http") == true {
                queue.add(url: url.absoluteString, mode: model.mode, folder: model.folder)
            }
            return !urls.isEmpty
        }
    }
}

// MARK: - Add bar

private struct AddBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Media Downloader").font(.title3.bold())
                    Text("Paste a link to a video, song, album or playlist, choose what you want, and add it to the queue.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            HStack {
                TextField("https://www.youtube.com/…", text: $model.link)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .onSubmit { model.add() }
                Button("Paste") { model.fillFromClipboard(force: true) }
                    .controlSize(.large)
            }

            HStack(spacing: 12) {
                Picker("Download as", selection: $model.mode) {
                    ForEach(Mode.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)

                Button {
                    model.chooseFolder()
                } label: {
                    HStack(spacing: 6) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: model.folder.path))
                            .resizable()
                            .frame(width: 16, height: 16)
                        Text(model.folder.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .help("Save to: \(model.folder.path)")

                Spacer()

                Button {
                    model.add()
                } label: {
                    Label("Add to Queue", systemImage: "plus.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canAdd)
            }
            .controlSize(.large)
        }
    }
}

// MARK: - Queue

private struct EmptyQueue: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray.and.arrow.down")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Nothing in the queue yet").font(.headline)
            Text("Paste a link above and click Add to Queue.\nDownloads start right away.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct QueueRow: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var queue: DownloadQueue
    let item: QueueItem

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: item.mode == .audio ? "music.note" : "film")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(item.mode == .audio ? Color.pink : Color.indigo))

            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url)

                HStack(spacing: 10) {
                    Text(item.mode.label)
                    Label {
                        Text(item.location.lastPathComponent).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .help(item.location.path)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if item.state == .running {
                    if let p = item.progress {
                        ProgressView(value: p).controlSize(.small)
                    } else {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                statusLine
            }

            Spacer(minLength: 8)
            actions
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if item.state == .done { model.reveal(item) } }
        .contextMenu { menu }
    }

    private var statusLine: some View {
        HStack(spacing: 4) {
            switch item.state {
            case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
            case .running: EmptyView()
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .cancelled: Image(systemName: "xmark.circle").foregroundStyle(.secondary)
            }
            Text(item.status)
                .lineLimit(2)
                .foregroundStyle(item.state == .failed ? Color.orange : Color.secondary)
                .textSelection(.enabled)
        }
        .font(.caption)
    }

    @ViewBuilder
    private var actions: some View {
        HStack(spacing: 4) {
            switch item.state {
            case .waiting, .running:
                iconButton("xmark.circle.fill", "Cancel") { queue.cancel(item.id) }
            case .done:
                iconButton("magnifyingglass.circle.fill", "Show in Finder") { model.reveal(item) }
                iconButton("trash.circle", "Remove from list (files are kept)") { queue.remove(item.id) }
            case .failed, .cancelled:
                iconButton("arrow.clockwise.circle.fill", "Retry") { queue.retry(item.id) }
                iconButton("trash.circle", "Remove from list") { queue.remove(item.id) }
            }
        }
    }

    private func iconButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.title2)
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .help(help)
    }

    @ViewBuilder
    private var menu: some View {
        if !item.files.isEmpty || item.state == .done {
            Button("Show in Finder") { model.reveal(item) }
        }
        Button("Copy Link") { model.copyLink(item) }
        Divider()
        if item.state == .waiting || item.state == .running {
            Button("Cancel") { queue.cancel(item.id) }
        }
        if item.state == .failed || item.state == .cancelled {
            Button("Retry") { queue.retry(item.id) }
        }
        Button("Remove from List") { queue.remove(item.id) }
    }
}

// MARK: - Footer

private struct Footer: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var queue: DownloadQueue
    @EnvironmentObject private var updater: AppUpdater

    var body: some View {
        HStack(spacing: 16) {
            Text(summary)
                .foregroundStyle(.secondary)
            if queue.finishedCount > 0 {
                Button("Clear Finished") { queue.clearFinished() }
                    .buttonStyle(.link)
            }
            Spacer()
            Stepper(value: $model.parallel, in: DownloadQueue.parallelRange) {
                Text("Parallel downloads: \(model.parallel)")
            }
            .help("How many downloads run at the same time")
            Divider().frame(height: 14)
            updateStatus
        }
        .font(.callout)
    }

    private var summary: String {
        var parts: [String] = []
        if queue.runningCount > 0 { parts.append("\(queue.runningCount) downloading") }
        if queue.waitingCount > 0 { parts.append("\(queue.waitingCount) waiting") }
        if queue.finishedCount > 0 { parts.append("\(queue.finishedCount) finished") }
        return parts.isEmpty ? "Queue empty" : parts.joined(separator: " · ")
    }

    @ViewBuilder
    private var updateStatus: some View {
        HStack(spacing: 6) {
            switch updater.state {
            case .downloading(let version):
                ProgressView().controlSize(.small)
                Text("Downloading version \(version)…")
            case .installed(let version):
                Image(systemName: "sparkles")
                Text("Updated to \(version).")
                if !queue.isBusy {
                    Button("Restart now") { updater.relaunch() }
                        .buttonStyle(.link)
                }
            case .idle:
                if queue.preparing {
                    ProgressView().controlSize(.small)
                    Text("Checking for updates…")
                } else {
                    Text("Version \(AppUpdater.currentVersion)")
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
