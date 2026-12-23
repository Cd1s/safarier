import XCTest
import AppKit
import SafarierCore
@testable import SafarierWebKit
@testable import Safarier

@MainActor
final class UserScriptPromptTests: XCTestCase {
    private func alert(isLocal: Bool = false, offersAllHosts: Bool = false) -> (NSAlert, [UserScriptConnectAnswer]) {
        let request = UserScriptConnectRequest(
            scriptID: UUID(), scriptName: "Helper@1.0", host: "api.example.com", pageHost: "example.com",
            isLocal: isLocal, offersAllHosts: offersAllHosts, webView: nil
        )
        return UserScriptPrompts.connectAlert(request, profileName: "Work")
    }

    func testConnectQuestionNamesScriptHostAndPage() {
        let (question, answers) = alert()
        for text in ["Helper@1.0", "api.example.com"] { XCTAssertTrue(question.messageText.contains(text), question.messageText) }
        for text in ["Work", "example.com"] { XCTAssertTrue(question.informativeText.contains(text), question.informativeText) }
        XCTAssertEqual(answers, [.allowOnce, .allowAlways, .deny])
        XCTAssertEqual(question.buttons.count, answers.count)
        XCTAssertNotEqual(alert(isLocal: true).0.informativeText, question.informativeText)
        XCTAssertEqual(alert(offersAllHosts: true).1, [.allowOnce, .allowAlways, .allowAllHosts, .deny])
    }

    /// The question can appear while the user types into the page.
    func testReturnKeyGrantsNothing() {
        let (question, answers) = alert(offersAllHosts: true)
        for (button, answer) in zip(question.buttons, answers) {
            XCTAssertEqual(button.keyEquivalent, answer == .deny ? "\u{1b}" : "")
        }
    }
}
