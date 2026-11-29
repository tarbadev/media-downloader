import AppKit
import SwiftUI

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
