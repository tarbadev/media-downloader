import AppKit
import SwiftUI

@main
struct MediaDownloaderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @StateObject private var updater = AppUpdater()

    var body: some Scene {
        Window("Media Downloader", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.queue)
                .environmentObject(updater)
                .task { await updater.run(isBusy: { model.queue.isBusy }) }
        }
        .defaultSize(width: 780, height: 600)
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var sigterm: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `kill` (or a logout) quits like ⌘Q, so running downloads get stopped instead of left behind.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        sigterm = source
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
