import SwiftUI
import XCTest
@testable import OpticCue

final class UIAndNotificationTests: XCTestCase {
    func testNotificationCopyForFinishAndPause() {
        let done = AutomationNotifier.content(for: .finished(answered: 12), modeName: "Auto-MCQ")
        XCTAssertEqual(done.title, "Auto-MCQ finished")
        XCTAssertTrue(done.body.contains("12 questions"))
        XCTAssertTrue(AutomationNotifier.content(for: .finished(answered: 1), modeName: "Auto-MCQ").body.contains("1 question."))

        let paused = AutomationNotifier.content(for: .needsAttention(reason: "Paused: Protected button detected (Submit)"), modeName: "Auto-Input")
        XCTAssertEqual(paused.title, "Auto-Input paused — needs you")
        XCTAssertEqual(paused.body, "Protected button detected (Submit)")
    }

    func testEverySettingsPaneIsDescribed() {
        XCTAssertEqual(SettingsPane.allCases.first, .overview)
        for pane in SettingsPane.allCases {
            XCTAssertFalse(pane.title.isEmpty)
            XCTAssertFalse(pane.subtitle.isEmpty)
            XCTAssertFalse(pane.icon.isEmpty)
            XCTAssertEqual(SettingsPane(rawValue: pane.rawValue), pane, "pane must round-trip through AppStorage")
        }
        XCTAssertEqual(Set(SettingsPane.allCases.map(\.title)).count, SettingsPane.allCases.count)
    }

    func testEveryModeHasDistinctIdentity() {
        let modes = AppState.AssistanceMode.allCases
        XCTAssertEqual(Set(modes.map { OC.icon(for: $0) }).count, modes.count)
        XCTAssertEqual(Set(modes.map { OC.blurb(for: $0) }).count, modes.count)
    }

    func testConfidenceColorBands() {
        XCTAssertEqual(OC.confidenceColor(0.95), OC.mint)
        XCTAssertEqual(OC.confidenceColor(0.75), OC.cyan)
        XCTAssertEqual(OC.confidenceColor(0.40), OC.amber)
    }
}
