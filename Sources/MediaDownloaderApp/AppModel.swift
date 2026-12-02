import AppKit
import MediaDownloaderCore
import SwiftUI

/// The window's state: the "add" bar (link, mode, folder) and the download queue.
@MainActor
final class AppModel: ObservableObject {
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

    let queue: DownloadQueue
    let tools: ToolPaths
    private let prefs = Preferences()
    private var clipboardSuggester = ClipboardSuggester()
    private var hooksStarted = false

    init() {
        let tools = ToolPaths(bundledBin: Bundle.main.resourceURL!.appendingPathComponent("bin", isDirectory: true),
                              supportDir: TestHooks.supportDir ?? ToolPaths.defaultSupportDir)
        self.tools = tools
        mode = prefs.mode
        folder = prefs.folder(for: prefs.mode)

        let savedParallel = UserDefaults.standard.integer(forKey: "parallel")
        queue = DownloadQueue(environment: JobEnvironment(tools: tools, playlistItems: TestHooks.playlistItems),
                              maxParallel: savedParallel > 0 ? savedParallel : 1,
                              storeURL: tools.supportDir.appendingPathComponent("queue.json"),
                              setup: {
                                  do {
                                      try tools.install()
                                  } catch {
                                      return "The app couldn't set itself up: \(error.localizedDescription)"
                                  }
                                  if !TestHooks.skipToolUpdate { await tools.selfUpdate() }
                                  return nil
                              })
        queue.onItemStarted = { item in
            TestHooks.report(["event": "started", "id": item.id.uuidString, "url": item.url, "mode": item.mode.rawValue,
                              "time": Date().timeIntervalSince1970])
        }
        queue.onItemFinished = { [weak self] item in
            self?.report(item)
            if !NSApp.isActive, item.state == .done { NSApp.requestUserAttention(.informationalRequest) }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                               queue: .main) { [queue] _ in
            MainActor.assumeIsolated { queue.stopForQuit() }
        }
        queue.onIdle = { [weak self] in
            guard let self, self.hooksStarted else { return }
            TestHooks.report(["event": "idle"])
            if TestHooks.quitWhenDone { NSApp.terminate(nil) }
        }
    }

    var parallel: Int {
        get { queue.maxParallel }
        set {
            queue.maxParallel = newValue
            UserDefaults.standard.set(queue.maxParallel, forKey: "parallel")
            objectWillChange.send()
        }
    }

    var canAdd: Bool { !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Adds the link in the field to the queue with the chosen mode and folder, and empties the field.
    func add() {
        guard canAdd else { return }
        add(url: link)
        link = ""
    }

    /// Adds a link to the queue with the chosen mode and folder.
    func add(url: String) {
        queue.add(url: url, mode: mode, folder: folder)
        clipboardSuggester.didQueue(url)
    }

    /// Pre-fills the empty link field with a newly copied media link that hasn't been queued yet.
    /// `force` (the Paste button) takes any web link on the clipboard, even into a filled field.
    func fillFromClipboard(force: Bool = false) {
        let pasteboard = TestHooks.pasteboard
        let clipboard = pasteboard.string(forType: .string)
        if force {
            if let text = LinkDetector.link(in: clipboard, anyHost: true) { link = text }
        } else if link.isEmpty, let text = clipboardSuggester.suggestion(
            clipboard: clipboard, changeCount: pasteboard.changeCount,
            isQueued: { [queue] url in queue.items.contains { $0.url == url } }) {
            link = text
        }
    }

    func chooseFolder() {
        if let url = Self.pickFolder(startingAt: folder) { folder = url }
    }

    static func pickFolder(startingAt folder: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        return panel.runModal() == .OK ? panel.url : nil
    }

    func reveal(_ item: QueueItem) {
        let existing = item.files.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(existing)
        } else {
            NSWorkspace.shared.open(item.location)
        }
    }

    func copyLink(_ item: QueueItem) {
        TestHooks.pasteboard.clearContents()
        TestHooks.pasteboard.setString(item.url, forType: .string)
    }

    // MARK: Test hooks

    /// Queues what the test launch arguments ask for (see TestHooks).
    func runTestHooks() {
        guard !hooksStarted else { return }
        if let path = TestHooks.snapshotPath {
            NSApp.appearance = NSAppearance(named: .aqua)  // offscreen rendering drops dark-mode materials
            DispatchQueue.main.asyncAfter(deadline: .now() + TestHooks.snapshotDelay) { TestHooks.snapshotWindow(to: path) }
        }
        if let parallel = TestHooks.parallel { queue.maxParallel = parallel }
        var added = false
        if let url = TestHooks.autostartURL {
            queue.add(url: url, mode: mode, folder: folder)
            added = true
        }
        for entry in TestHooks.queueEntries {
            queue.add(url: entry.url, mode: entry.mode, folder: entry.folder)
            added = true
        }
        hooksStarted = added
        if let links = TestHooks.linkFieldScenario?.split(separator: " ").map(String.init), links.count == 2 {
            Task { await runLinkFieldScenario(first: links[0], second: links[1]) }
        }
        if added, let delay = TestHooks.cancelAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.queue.cancelAll() }
        }
    }

    /// See `TestHooks.linkFieldScenario`.
    private func runLinkFieldScenario(first: String, second: String) async {
        let pasteboard = TestHooks.pasteboard
        func copy(_ text: String) {
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
        }
        func switchBackToApp() {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        }
        func report(_ step: String) async {
            try? await Task.sleep(nanoseconds: 500_000_000)
            let field = TestHooks.linkField()
            TestHooks.report(["event": "linkField", "step": step, "queued": queue.items.count,
                              "value": field.map { $0.currentEditor()?.string ?? $0.stringValue } ?? NSNull()])
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        copy(first)
        switchBackToApp()
        await report("copied")
        TestHooks.pressReturnInLinkField()
        await report("added")
        switchBackToApp()
        await report("cameBack")
        for item in queue.items { queue.remove(item.id) }
        switchBackToApp()
        await report("listCleared")
        copy(second)
        switchBackToApp()
        await report("copiedAnother")
    }

    private func report(_ item: QueueItem) {
        var event: [String: Any] = [
            "event": "finished", "id": item.id.uuidString, "url": item.url, "mode": item.mode.rawValue,
            "cancelled": item.state == .cancelled, "files": item.files.map(\.path), "failed": item.failed,
            "unconverted": item.unconverted, "time": Date().timeIntervalSince1970,
        ]
        switch item.state {
        case .done: event["phase"] = "finished"
        case .failed: event["phase"] = "failed"; event["error"] = item.error ?? item.status
        default: event["phase"] = item.files.isEmpty ? "idle" : "finished"
        }
        TestHooks.report(event)
    }
}
