import XCTest
@testable import Safarier

/// 启动页签等扩展载入，但扩展一直不就绪时也只等到超时。
@MainActor
final class ExtensionStartupTests: XCTestCase {
    func testTimeoutStartsEvenWhenExtensionsNeverSettle() async throws {
        var runs = 0
        BrowserSession.runOnce(after: { await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in } }, timeout: 0.1) { runs += 1 }
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(runs, 1)
    }

    func testReadyStartsOnceBeforeTimeout() async throws {
        var runs = 0
        BrowserSession.runOnce(after: {}, timeout: 0.3) { runs += 1 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(runs, 1)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(runs, 1, "the timeout must not start a second time")
    }
}
