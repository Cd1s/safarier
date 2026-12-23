import XCTest
import WebKit
@testable import SafarierWebKit

@MainActor
final class WebPageFramesTests: XCTestCase {
    private final class Loader: NSObject, WKNavigationDelegate {
        var finished: (() -> Void)?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished?() }
    }

    func testListsNestedFramesParentsFirst() throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let loader = Loader()
        webView.navigationDelegate = loader
        let loaded = expectation(description: "loaded")
        loader.finished = { loaded.fulfill() }
        webView.loadHTMLString("<iframe srcdoc='<iframe srcdoc=deep></iframe>'></iframe><iframe></iframe>", baseURL: nil)
        wait(for: [loaded], timeout: 20)

        func list() throws -> [WebPageFrame] {
            var result: [WebPageFrame]?
            let listed = expectation(description: "listed")
            WebPageFrames.list(in: webView) { result = $0; listed.fulfill() }
            wait(for: [listed], timeout: 10)
            return try XCTUnwrap(result, "this WebKit no longer has the frame list")
        }
        let frames = try list()
        XCTAssertEqual(frames.map(\.parent), [nil, 0, 0, 1])
        XCTAssertEqual(frames.map(\.info.isMainFrame), [true, false, false, false])
        XCTAssertTrue(zip(frames, try list()).allSatisfy { $0.handle.isEqual($1.handle) }, "a frame is recognized again")
        XCTAssertFalse(frames[1].handle.isEqual(frames[2].handle))
    }

    func testUnknownInterfaceGivesNoList() {
        XCTAssertNil(WebPageFrames.flatten(NSObject()))
        XCTAssertNil(WebPageFrames.flatten(nil))
        guard case .failure(.missingSelector) = SPIRuntimeBridge.callWithObjectCompletion(WebPageFrames.framesSelector, on: NSObject(), completion: { _ in }) else {
            return XCTFail("must not call an object without the method")
        }
    }
}
