import AppKit
import WebKit
import SafarierCore
import SafarierWebKit

/// An error whose text goes to the agent as it is.
struct AgentPageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// The page's scripts stand still: an `alert`, `confirm`, `prompt` or `beforeunload` question is open.
struct AgentDialogError: LocalizedError {
    let dialog: AgentDialog
    /// The dialog opened while the script ran, so the script did start.
    let openedByScript: Bool

    var errorDescription: String? {
        (openedByScript ? "The page opened a dialog before the script ended: " : "The page is waiting for an answer to a dialog: ")
            + dialog.summary + ". Answer it with: agent dialog PROFILE accept|dismiss"
    }
}

extension PageQuestion {
    var agentDialog: AgentDialog {
        AgentDialog(kind: kind.rawValue, message: String(message.prefix(4000)), host: host, defaultText: defaultText, needsPerson: kind.needsPerson)
    }
}

/// The names (`f1`, `f2`, …) of the frames of one tab. A frame keeps its name as long as it exists.
@MainActor
final class AgentFrameNames {
    private var handles: [Int: NSObject] = [:]

    func update(_ frames: [WebPageFrame]) {
        let current = frames.filter { $0.parent != nil }.map(\.handle)
        handles = handles.filter { _, handle in current.contains { $0.isEqual(handle) } }
        for handle in current where number(of: handle) == nil {
            var number = 1
            while handles[number] != nil { number += 1 }
            handles[number] = handle
        }
    }

    func name(of frame: WebPageFrame) -> String? {
        frame.parent == nil ? nil : number(of: frame.handle).map { "f\($0)" }
    }

    private func number(of handle: NSObject) -> Int? {
        handles.first { $0.value.isEqual(handle) }?.key
    }
}

/// What the bridge keeps about a tab between commands.
@MainActor
final class AgentTab {
    private weak var webView: WKWebView?
    private(set) var names = AgentFrameNames()
    private(set) var network: WebPageNetworkMonitor

    init(webView: WKWebView) {
        self.webView = webView
        network = WebPageNetworkMonitor(webView: webView)
    }

    /// A tab changes its web view when it goes to an extension's page or back. Frames and requests belong to the web view.
    func follow(_ current: WKWebView) {
        guard current !== webView else { return }
        webView = current
        names = AgentFrameNames()
        network = WebPageNetworkMonitor(webView: current)
    }
}

/// The page ended while a script ran in it: the tab went to an extension's page or back, which takes another web view.
struct AgentPageReplacedError: LocalizedError {
    var errorDescription: String? { "The tab went to another page; take a new snapshot" }
}

/// A frame that hangs. It may answer later.
struct AgentNoAnswerError: LocalizedError {
    let seconds: Int
    var errorDescription: String? { "The page did not answer within \(seconds) seconds" }
}

/// The frame a reference or `--frame` names does not exist any more.
struct AgentFrameGoneError: LocalizedError {
    let name: String
    var errorDescription: String? { "Frame \(name) is no longer in the page; take a new snapshot" }
}

/// What an agent command does in the page of one tab, in the main frame and in embedded ones.
@MainActor
struct AgentPage {
    let controller: BrowserWindowController
    private let kept: AgentTab

    init(controller: BrowserWindowController, tab: AgentTab) {
        self.controller = controller
        kept = tab
    }

    /// Asked for again at every step: a wait goes on while the tab changes its web view.
    var tab: AgentTab {
        kept.follow(controller.webView)
        return kept
    }

    var webView: WKWebView { controller.webView }
    private var names: AgentFrameNames { tab.names }

    /// A place to run a script: a frame (nil is the main one) and the target as the helpers in that frame know it.
    struct Place {
        var frame: WebPageFrame?
        var name: String?
        var target: String

        /// The target as the agent wrote it, with the frame when a search found it there.
        var label: String { name.map { target.hasPrefix($0) ? target : "\(target) in frame \($0)" } ?? target }
    }

    // MARK: - Scripts

    /// `limit` is for scripts that only look at the page: a frame that hangs must not hold up the others.
    func run(
        _ script: String, _ arguments: [String: Any] = [:], in frame: WebPageFrame? = nil,
        world: WKContentWorld? = nil, limit: TimeInterval? = nil
    ) async throws -> String {
        try await firstResult(limit: limit) { finish in
            webView.callAsyncJavaScript(script, arguments: arguments, in: frame?.info, in: world ?? .defaultClient) { result in
                finish(result.mapError(Self.describe).map(Self.text))
            }
        }
    }

    /// Runs one expression that uses the helpers, and returns its value as JSON.
    func helper(_ expression: String, _ arguments: [String: Any] = [:], in frame: WebPageFrame? = nil, limit: TimeInterval? = nil) async throws -> String {
        try await run("\(AgentPageScript.helpers)\nreturn JSON.stringify(await (\(expression)) ?? null);", arguments, in: frame, limit: limit)
    }

    nonisolated private static func text(_ value: Any) -> String {
        if let string = value as? String { return string }
        if JSONSerialization.isValidJSONObject(value), let data = try? JSONSerialization.data(withJSONObject: value) {
            return String(decoding: data, as: UTF8.self)
        }
        return String(describing: value)
    }

    /// WebKit's own text is only "A JavaScript exception occurred"; the reason is in the user info.
    nonisolated private static func describe(_ error: Error) -> Error {
        if let message = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String {
            return AgentPageError(message.hasPrefix("Error: ") ? String(message.dropFirst(7)) : message)
        }
        if (error as? WKError)?.code == .javaScriptInvalidFrameTarget {
            return AgentPageError("The frame is no longer in the page; take a new snapshot")
        }
        return error
    }

    private var blockingQuestion: PageQuestion? { controller.pageQuestions.first { $0.kind.blocksScripts } }

    /// Waits for `start` to report, for a dialog that stops the page, or for the time limit. Later reports are ignored.
    /// A script that opened a dialog goes on when it is answered; its result is lost.
    /// Cancelling the task ends it as well; WebKit cannot stop a script, but nothing here waits for it any longer.
    func firstResult<T>(limit: TimeInterval?, _ start: (@escaping (Result<T, Error>) -> Void) -> Void) async throws -> T {
        try Task.checkCancellation()
        if let question = blockingQuestion { throw AgentDialogError(dialog: question.agentDialog, openedByScript: false) }
        let once = Once<T>()
        let asked = webView
        let deadline = limit.map { Date().addingTimeInterval($0) }
        let watcher = Task { @MainActor in
            while !Task.isCancelled {
                if let question = blockingQuestion {
                    return once.finish(.failure(AgentDialogError(dialog: question.agentDialog, openedByScript: true)))
                }
                // The controller takes itself off the web view when its window closes; a running script may never answer then.
                if controller.webView !== asked { return once.finish(.failure(AgentPageReplacedError())) }
                if asked.uiDelegate == nil { return once.finish(.failure(AgentPageError("The tab was closed"))) }
                if let limit, let deadline, Date() >= deadline {
                    return once.finish(.failure(AgentNoAnswerError(seconds: Int(limit))))
                }
                try? await Task.sleep(nanoseconds: 30_000_000)
            }
        }
        defer { watcher.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.continuation = continuation
                start { once.finish($0) }
            }
        } onCancel: {
            Task { @MainActor in once.finish(.failure(CancellationError())) }
        }
    }

    @MainActor
    private final class Once<T> {
        var continuation: CheckedContinuation<T, Error>?

        func finish(_ result: Result<T, Error>) {
            continuation?.resume(with: result)
            continuation = nil
        }
    }

    // MARK: - Frames

    /// All frames, the main one first; nil when this WebKit cannot list them.
    func frames() async throws -> [WebPageFrame]? {
        let list: [WebPageFrame]? = try await firstResult(limit: 3) { finish in
            WebPageFrames.list(in: webView) { finish(.success($0)) }
        }
        if let list { names.update(list) }
        return list
    }

    private func frame(named name: String) async throws -> WebPageFrame {
        guard let frames = try await frames() else {
            throw AgentPageError("This version of macOS does not let Safarier look into frames")
        }
        guard let frame = frames.first(where: { names.name(of: $0) == name }) else {
            throw AgentFrameGoneError(name: name)
        }
        return frame
    }

    /// `f2e5` and `--frame f2` name the frame; without either it is the main one.
    func place(_ target: String, frame requested: String?) async throws -> Place {
        let requested = requested.flatMap { $0.isEmpty ? nil : $0 }
        let named = Self.frameName(inReference: target)
        if let named, let requested, named != requested {
            throw AgentPageError("\(target) is not in frame \(requested)")
        }
        guard let name = named ?? requested, name != "main" else { return Place(frame: nil, name: nil, target: target) }
        return Place(frame: try await frame(named: name), name: name, target: target)
    }

    private struct Match: Decodable {
        var usable: Bool
        var file: Bool
        var text: String
    }

    /// Where to click or type. The element and its frame must be visible, as in a snapshot; only a file input may be hidden.
    /// A selector without a frame means the main frame, or else the only other frame that has a visible match: acting on
    /// one of several would be a guess.
    func actionPlace(_ target: String, frame requested: String?) async throws -> Place {
        let main = try await place(target, frame: requested)
        if let frame = main.frame {
            if try await isShown(frame) { return main }
            let found = try await match(target, in: frame)
            if let found, found.file { return main }
            throw AgentPageError("Frame \(main.name ?? "") is hidden" + (found.map { "; \(target) is \($0.text) in it" } ?? ""))
        }
        // The helper itself refuses a hidden element here and names it.
        if requested == "main" || Self.isReference(target) { return main }
        var hidden: [String] = []
        if let found = try await match(target, in: nil) {
            if found.usable { return main }
            hidden.append(found.text)
        }
        var matches: [Place] = []
        for frame in try await frames() ?? [] where frame.parent != nil {
            guard let name = names.name(of: frame), let found = try? await match(target, in: frame) else { continue }
            let shown = found.file ? true : found.usable ? (try? await isShown(frame)) == true : false
            if shown {
                matches.append(Place(frame: frame, name: name, target: target))
            } else {
                hidden.append("\(found.text) in frame \(name)")
            }
        }
        if matches.count > 1 {
            throw AgentPageError("\(target) matches in several frames (\(matches.compactMap(\.name).joined(separator: ", "))); choose one with --frame")
        }
        if let only = matches.first { return only }
        if !hidden.isEmpty { throw AgentPageError("\(target) matches only what is hidden: \(hidden.prefix(5).joined(separator: ", "))") }
        return main
    }

    /// Whether a person can see the frame: its element, and every frame around it. A document does not know that by itself.
    func isShown(_ frame: WebPageFrame) async throws -> Bool {
        let frames = try await frames() ?? []
        var next = frames.firstIndex { $0.handle.isEqual(frame.handle) }
        while let index = next {
            guard let parent = frames[index].parent else { return true }
            let siblings = frames.indices.filter { frames[$0].parent == parent }
            var identities: [Int: FrameIdentity] = [:]
            for sibling in siblings {
                identities[sibling] = try? decode(FrameIdentity.self, try await helper("safarier.identify()", in: frames[sibling], limit: 3))
            }
            let container = parent == 0 ? nil : frames[parent]
            let placements = try decode([FramePlacement].self, try await helper("safarier.framePlacements()", in: container, limit: 3))
            guard Self.match(siblings, identities, placements).contains(where: { $0.child == index && !$0.mayBeHidden }) else { return false }
            next = parent
        }
        return false
    }

    /// The main frame and then every other one.
    func allPlaces(_ target: String) async throws -> [Place] {
        let embedded = (try await frames() ?? []).filter { $0.parent != nil }
        return [Place(frame: nil, name: nil, target: target)] + embedded.map { Place(frame: $0, name: names.name(of: $0), target: target) }
    }

    private func match(_ target: String, in frame: WebPageFrame?) async throws -> Match? {
        try decode(Match?.self, try await helper("safarier.match(target)", ["target": target], in: frame, limit: 3))
    }

    static func isReference(_ target: String) -> Bool {
        target.trimmingCharacters(in: .whitespaces).range(of: #"^(\[(ref=)?(f\d+)?e\d+\]|(f\d+)?e\d+)$"#, options: .regularExpression) != nil
    }

    static func frameName(inReference target: String) -> String? {
        guard isReference(target), let range = target.range(of: #"f\d+(?=e\d)"#, options: .regularExpression) else { return nil }
        return String(target[range])
    }

    // MARK: - Snapshot

    private struct FrameIdentity: Decodable {
        var index: Int
        var width: Double
        var height: Double
    }

    /// Where a frame lies in the viewport of the page; `clip` is the part that can be seen (left, top, right, bottom).
    private struct FrameView: Codable {
        var x: Double
        var y: Double
        var scaleX: Double
        var scaleY: Double
        var clip: [Double]
    }

    private struct FramePlacement: Decodable {
        var ref: String
        var index: Int
        var width: Double
        var height: Double
        var view: FrameView?
    }

    /// `child` is an index in the frame list. `mayBeHidden`: there are fewer visible places than frames of this size.
    private struct ShownFrame {
        var child: Int
        var placement: FramePlacement?
        var mayBeHidden: Bool
    }

    private struct FrameSnapshot: Decodable {
        var title: String
        var url: String
        var textSummary: String
        var elements: [AgentElementRef]
        var lines: [String]
        var frames: [FramePlacement]
    }

    /// A page with more frames than this gets a note; hidden frames do not count.
    private static let maximumFrames = 40

    static let defaultSnapshotLimit = 20000

    /// `limit` is about how many characters the text for the agent may have; elements in view are kept the longest.
    func snapshot(limit: Int? = nil) async throws -> AgentSnapshotPayload {
        let limit = limit ?? Self.defaultSnapshotLimit
        guard (1000...1_000_000).contains(limit) else { throw AgentPageError("The size limit must be between 1000 and 1000000 characters") }
        do {
            return try await readSnapshot(limit: limit)
        } catch let error as AgentDialogError {
            // The document cannot be read now, but the dialog is what the agent has to deal with first.
            let title = webView.title ?? "", url = controller.pageURL?.absoluteString ?? ""
            return AgentSnapshotPayload(
                title: title, url: url, textSummary: "", elements: [],
                formatted: "Title: \(title)\nURL: \(url)\nDialog: \(error.dialog.summary)\nElements:\n(not available until the dialog is answered)"
            )
        }
    }

    private func readSnapshot(limit: Int) async throws -> AgentSnapshotPayload {
        let frames = try await frames() ?? []
        let main = try decode(FrameSnapshot.self, try await helper("safarier.snapshot(options)", ["options": ["limit": limit]]))
        var payload = AgentSnapshotPayload(title: main.title, url: main.url, textSummary: main.textSummary, elements: main.elements, formatted: "")
        // A frame gets what is left, but always enough for a form: a login or a payment is often in there.
        var remaining = limit - main.lines.reduce(main.textSummary.count) { $0 + $1.count + 1 }
        var identities: [Int: FrameIdentity] = [:]
        for index in frames.indices.dropFirst() {
            identities[index] = try? decode(FrameIdentity.self, try await helper("safarier.identify()", in: frames[index], limit: 3))
        }

        var sections: [String] = []
        var infos: [AgentFrameInfo] = []
        var lines = [main.lines]
        // Parents come first, so the place of a frame is known before its children need it.
        var done: [(index: Int, snapshot: FrameSnapshot, section: Int)] = [(0, main, 0)]
        var next = 0
        while next < done.count {
            let parent = done[next]
            next += 1
            let children = frames.indices.filter { frames[$0].parent == parent.index }
            for shown in Self.match(children, identities, parent.snapshot.frames) {
                let child = shown.child, placement = shown.placement
                guard let name = names.name(of: frames[child]) else { continue }
                guard infos.count < Self.maximumFrames else {
                    sections.append("More frames are not listed; name one with --frame.")
                    next = done.count
                    break
                }
                var info = AgentFrameInfo(name: name, element: placement?.ref)
                if let ref = placement?.ref, let line = parent.snapshot.lines.firstIndex(where: { $0.hasPrefix("[\(ref)]") }) {
                    lines[parent.section][line] += " frame=\(name)"
                }
                let view: Any = placement?.view.flatMap { try? JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) } ?? NSNull()
                do {
                    let snapshot = try decode(FrameSnapshot.self, try await helper(
                        "safarier.snapshot(options)", ["options": ["frame": name, "view": view, "limit": max(remaining, 2000)] as [String: Any]], in: frames[child], limit: 3
                    ))
                    info.title = snapshot.title
                    info.url = snapshot.url
                    payload.elements += snapshot.elements
                    remaining -= snapshot.lines.reduce(snapshot.textSummary.count) { $0 + $1.count + 1 }
                    sections.append(Self.heading(info, text: snapshot.textSummary))
                    lines.append(snapshot.lines)
                    done.append((child, snapshot, lines.count - 1))
                } catch {
                    sections.append("Frame \(name): \(error.localizedDescription)")
                    lines.append([])
                }
                infos.append(info)
            }
        }
        payload.frames = infos.isEmpty ? nil : infos
        payload.formatted = "Title: \(main.title)\nURL: \(main.url)" + (main.textSummary.isEmpty ? "" : "\nText: \(main.textSummary)")
            + "\nElements:\n" + (lines[0].isEmpty ? "(none)" : lines[0].joined(separator: "\n"))
        for (index, section) in sections.enumerated() {
            payload.formatted += "\n\n" + section
            if lines.indices.contains(index + 1), !lines[index + 1].isEmpty { payload.formatted += "\n" + lines[index + 1].joined(separator: "\n") }
        }
        return payload
    }

    private static func heading(_ info: AgentFrameInfo, text: String) -> String {
        var heading = "Frame \(info.name)"
        if let element = info.element { heading += " in [\(element)]" } else { heading += " (position unknown: use references, not coordinates)" }
        if let title = info.title, !title.isEmpty { heading += "\nTitle: \(title)" }
        if let url = info.url { heading += "\nURL: \(url)" }
        return heading + (text.isEmpty ? "" : "\nText: \(text)")
    }

    /// Pairs frames with the elements that show them. `window.frames` does not list a frame inside a shadow tree, so those
    /// are paired by size, and only if that is unambiguous: a wrong pair would give wrong coordinates.
    /// Frames that cannot be seen are left out.
    private static func match(
        _ children: [Int], _ identities: [Int: FrameIdentity], _ placements: [FramePlacement]
    ) -> [ShownFrame] {
        children.compactMap { child -> ShownFrame? in
            guard let identity = identities[child] else {
                // It did not answer: list it, so that the agent knows something is there.
                return placements.count == children.count ? ShownFrame(child: child, placement: nil, mayBeHidden: true) : nil
            }
            guard identity.width > 1, identity.height > 1 else { return nil }
            if identity.index >= 0 {
                return placements.first { $0.index == identity.index }.map { ShownFrame(child: child, placement: $0, mayBeHidden: false) }
            }
            func fits(_ placement: FramePlacement) -> Bool {
                placement.index < 0 && abs(placement.width - identity.width) <= 1 && abs(placement.height - identity.height) <= 1
            }
            let twins = children.filter { other in
                identities[other].map { $0.index < 0 && abs($0.width - identity.width) <= 1 && abs($0.height - identity.height) <= 1 } ?? false
            }
            let candidates = placements.filter(fits)
            guard !candidates.isEmpty else { return nil }
            let only = twins.count == 1 && candidates.count == 1 ? candidates[0] : nil
            return ShownFrame(child: child, placement: only, mayBeHidden: candidates.count < twins.count)
        }
    }

    func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }
}
