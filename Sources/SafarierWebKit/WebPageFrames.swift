import SafarierCore
import WebKit

/// One frame of a page. `WKFrameInfo` has no public identity, so the engine's frame handle is kept with it: two handles are
/// equal as long as the frame exists, also after it has navigated to another site.
@MainActor
public struct WebPageFrame {
    public let info: WKFrameInfo
    public let handle: NSObject
    /// Index of the parent in the list this frame came with; nil for the main frame.
    public let parent: Int?
}

/// The frame tree of a page. Public WebKit shows a frame only while it navigates, which misses `srcdoc` and blank frames,
/// so the list comes from the engine (signatures checked on macOS 15.7, WebKit 20621). Pages cannot notice it.
@MainActor
public enum WebPageFrames {
    /// Asks a web view for the root of its frame tree, through a block.
    static let framesSelector = SFRSymbolDecoder.decode([0x05, 0x3C, 0x28, 0x3B, 0x37, 0x3F, 0x29, 0x60])
    /// The public frame description of a tree node.
    static let infoGetter = SFRSymbolDecoder.decode([0x33, 0x34, 0x3C, 0x35])
    /// The nodes below a tree node.
    static let childrenGetter = SFRSymbolDecoder.decode([0x39, 0x32, 0x33, 0x36, 0x3E, 0x1C, 0x28, 0x3B, 0x37, 0x3F, 0x29])
    /// What identifies the frame of a frame description.
    static let handleGetter = SFRSymbolDecoder.decode([0x05, 0x32, 0x3B, 0x34, 0x3E, 0x36, 0x3F])

    /// Parents come before their children. `completion` gets nil when this WebKit does not have the interface; callers then
    /// work with the main frame only. It is not called while the page is blocked, for example by an open `alert`.
    public static func list(in webView: WKWebView, completion: @escaping @MainActor ([WebPageFrame]?) -> Void) {
        let result = SPIRuntimeBridge.callWithObjectCompletion(framesSelector, on: webView) { root in
            // WKWebView answers on the main thread.
            MainActor.assumeIsolated { completion(flatten(root as? NSObject)) }
        }
        if case .failure = result { completion(nil) }
    }

    static func flatten(_ root: NSObject?) -> [WebPageFrame]? {
        guard let root else { return nil }
        var frames: [WebPageFrame] = []
        var waiting: [(node: NSObject, parent: Int?)] = [(root, nil)]
        while !waiting.isEmpty {
            let (node, parent) = waiting.removeFirst()
            guard let info = object(infoGetter, of: node) as? WKFrameInfo,
                  let handle = Self.handle(of: info) else { return nil }
            frames.append(WebPageFrame(info: info, handle: handle, parent: parent))
            let children = object(childrenGetter, of: node) as? [NSObject] ?? []
            waiting += children.map { ($0, frames.count - 1) }
        }
        return frames
    }

    public static func handle(of info: WKFrameInfo) -> NSObject? {
        object(handleGetter, of: info) as? NSObject
    }

    private static func object(_ selector: String, of target: NSObject) -> AnyObject? {
        try? SPIRuntimeBridge.getObject(selector, on: target).get()
    }
}
