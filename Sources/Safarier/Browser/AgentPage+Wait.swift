import Foundation
import SafarierCore

/// What `safarier agent wait` can wait for.
enum AgentWaitCondition: String {
    case visible, gone, enabled, load, url
    case networkIdle = "network-idle"

    var needsTarget: Bool { self != .load && self != .networkIdle }
}

extension AgentPage {
    private enum Check {
        case met(String)
        /// Not yet, and why.
        case notYet(String)
    }

    /// A page is loaded when it stays so for a moment: a click starts the next load a little later, and redirects follow each other.
    private static let settledAfterLoad: TimeInterval = 0.3
    private static let quietNetwork: TimeInterval = 0.5

    /// Looks again and again from here, not inside one long script: a script ends when its frame navigates.
    func wait(for condition: AgentWaitCondition, _ target: String, frame requested: String?, milliseconds: Double) async throws -> String {
        guard milliseconds.isFinite, (0...60000).contains(milliseconds) else {
            throw AgentPageError("The time limit must be between 0 and 60000 milliseconds")
        }
        if condition.needsTarget, target.isEmpty { throw AgentPageError("Missing target") }
        let deadline = Date().addingTimeInterval(milliseconds / 1000)
        var reason = ""
        var metSince: Date?
        while true {
            do {
                switch try await check(condition, target, frame: requested) {
                case .met(let result):
                    let since = metSince ?? Date()
                    metSince = since
                    if condition != .load || Date().timeIntervalSince(since) >= Self.settledAfterLoad { return result }
                    reason = "it only just finished loading"
                case .notYet(let why):
                    metSince = nil
                    reason = why
                }
            } catch let error as AgentDialogError {
                throw error
            } catch {
                // A page that is being replaced cannot answer; the next one can.
                metSince = nil
                reason = error.localizedDescription
            }
            if Date() >= deadline { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let goal = condition.needsTarget ? "\(condition.rawValue) \(target)" : condition.rawValue
        throw AgentPageError("Timed out after \(Int(milliseconds)) ms waiting for \(goal): \(reason). \(await describe())")
    }

    private func check(_ condition: AgentWaitCondition, _ target: String, frame: String?) async throws -> Check {
        switch condition {
        case .visible:
            guard let found = try await find(target, frame: frame) else { return .notYet("nothing visible matches") }
            return .met(found.json)
        case .enabled:
            guard let found = try await find(target, frame: frame) else { return .notYet("nothing visible matches") }
            return found.enabled ? .met(found.json) : .notYet("it is disabled")
        case .gone:
            do {
                let places = frame != nil || Self.isReference(target) ? [try await place(target, frame: frame)] : try await allPlaces(target)
                for place in places {
                    let gone = try await answer(of: place, searching: places.count > 1) {
                        try await helper("safarier.gone(target)", ["target": target], in: place.frame, limit: 3)
                    }
                    // What is left in a hidden frame is as good as gone.
                    if gone == "false" {
                        if let frame = place.frame, try await !isShown(frame) { continue }
                        return .notYet("it is still there")
                    }
                }
                return .met(Self.json(["gone": target]))
            } catch is AgentFrameGoneError {
                return .met(Self.json(["gone": target]))
            }
        case .load:
            guard !controller.isPageLoading else { return .notYet("it is still loading") }
            let page = try await pageState()
            return page.state == "complete" ? .met(Self.json(["url": page.url, "title": page.title])) : .notYet("the document is not complete")
        case .url:
            let page = try await pageState()
            return Self.matches(page.url, pattern: target) ? .met(Self.json(["url": page.url])) : .notYet("the address is \(page.url)")
        case .networkIdle:
            guard !controller.isPageLoading else { return .notYet("it is still loading") }
            guard !tab.network.isActive else {
                let addresses = tab.network.pendingAddresses.prefix(3).map { String($0.prefix(200)) }
                return .notYet("requests are still running" + (addresses.isEmpty ? "" : ": " + addresses.joined(separator: ", ")))
            }
            guard Date().timeIntervalSince(tab.network.lastActivity) >= Self.quietNetwork else { return .notYet("a request just ended") }
            return .met(Self.json(["idle": tab.network.isAvailable ? "true" : "true (this macOS version reports only page loads)"]))
        }
    }

    // MARK: - Looking

    private struct Found: Decodable {
        var matched: String
        var tag: String
        var enabled: Bool
        var json: String { AgentPage.json(["matched": matched, "tag": tag]) }
    }

    /// A visible match in the named frame, or in any frame when none is named.
    private func find(_ target: String, frame requested: String?) async throws -> Found? {
        func look(in place: Place) async throws -> Found? {
            let found = try decode(Found?.self, try await helper("safarier.probe(target)", ["target": target], in: place.frame, limit: 3))
            if found != nil, let frame = place.frame, try await !isShown(frame) { return nil }
            return found
        }
        if requested != nil || Self.isReference(target) { return try await look(in: try await place(target, frame: requested)) }
        for place in try await allPlaces(target) {
            if let found = try await answer(of: place, searching: true, { try await look(in: place) }) ?? nil { return found }
        }
        return nil
    }

    /// Some frames never run a script, for example with `sandbox` and without `allow-scripts`. A search over all frames
    /// passes over them; a frame that hangs, or a dialog, still counts as "not known yet".
    private func answer<T>(of place: Place, searching: Bool, _ ask: () async throws -> T) async throws -> T? {
        do {
            return try await ask()
        } catch where searching && place.frame != nil && !(error is AgentDialogError) && !(error is AgentNoAnswerError) {
            return nil
        }
    }

    private struct PageState: Decodable {
        var title: String
        var url: String
        var state: String
        var text: String
    }

    private func pageState() async throws -> PageState {
        try decode(PageState.self, try await helper(
            "({ title: document.title, url: location.href, state: document.readyState, text: safarier.text().replace(/\\s+/g, ' ').slice(0, 300) })", limit: 3
        ))
    }

    /// What the page looked like when the time was up.
    private func describe() async -> String {
        guard let page = try? await pageState() else {
            return "The page does not answer: \(controller.pageURL?.absoluteString ?? "about:blank")\(controller.isPageLoading ? ", still loading" : "")"
        }
        return "Page: \"\(page.title)\" \(page.url)\(controller.isPageLoading ? ", still loading" : "")" + (page.text.isEmpty ? ", no text" : ", text: \(page.text)")
    }

    /// `*` stands for anything; without one the pattern may be any part of the address.
    nonisolated static func matches(_ url: String, pattern: String) -> Bool {
        guard pattern.contains("*") else { return url.contains(pattern) }
        let expression = pattern.components(separatedBy: "*").map(NSRegularExpression.escapedPattern(for:)).joined(separator: ".*")
        return url.range(of: "^" + expression + "$", options: .regularExpression) != nil
    }

    nonisolated private static func json(_ object: [String: String]) -> String {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
