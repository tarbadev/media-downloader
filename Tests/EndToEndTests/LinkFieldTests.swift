import AppKit
import Foundation
import TestSupport
import XCTest

/// The link field: filled from the clipboard when the user comes back to the app, emptied once the link is
/// queued, and not filled again with a link that was already queued. Offline: the queued download is removed
/// before it gets anywhere.
final class LinkFieldTests: AppTestCase {
    func testLinkFieldIsEmptiedAfterQueuingAndNotRefilledWithTheSameLink() async throws {
        let first = "https://www.youtube.com/watch?v=xxxxxxxxxxx"
        let second = "https://www.youtube.com/watch?v=yyyyyyyyyyy"
        let pasteboard = "MediaDownloaderTests-\(UUID().uuidString)"
        addTeardownBlock { NSPasteboard(name: .init(pasteboard)).releaseGlobally() }

        let run = try await AppRun.launch(app, [
            "-linkFieldScenario", "\(first) \(second)", "-pasteboard", pasteboard,
            "-supportDir", support.path, "-skipToolUpdate", "YES", "-noAppUpdate", "YES",
        ], timeout: 60, until: { run in run.events.contains { $0["step"] as? String == "copiedAnother" } })

        var steps: [String: [String: Any]] = [:]
        for event in run.events where event["event"] as? String == "linkField" {
            if let step = event["step"] as? String { steps[step] = event }
        }
        func value(_ step: String) -> String? { steps[step]?["value"] as? String }

        XCTAssertEqual(value("copied"), first, "a copied link fills the field. Log:\n\(run.log)")
        XCTAssertEqual(steps["added"]?["queued"] as? Int, 1, "Return queues the link")
        XCTAssertEqual(value("added"), "", "the field is emptied once the link is queued")
        XCTAssertEqual(value("cameBack"), "", "coming back to the app doesn't put the queued link back")
        XCTAssertEqual(value("listCleared"), "", "nor does it after the link left the list")
        XCTAssertEqual(value("copiedAnother"), second, "a newly copied link still fills the field")
    }
}
