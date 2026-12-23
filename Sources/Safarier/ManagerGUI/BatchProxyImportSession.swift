import Foundation
import SafarierCore

/// The text of the batch import sheet and what it means. Kept out of the view so that loading, limits and the preview can be tested.
@MainActor
final class BatchProxyImportSession: ObservableObject {
    /// One line of the preview. It has no password on purpose; `hasLogin` only says that there is one.
    struct Row: Identifiable, Equatable {
        enum State: Equatable {
            case ready(name: String, detail: String, hasLogin: Bool)
            case duplicate(ofLine: Int)
            case rejected(ProxyParseFailure)
        }

        let id: Int
        let state: State
    }

    typealias Item = (proxy: ProxySettings, password: String?)

    /// Every login is one Keychain write on the main thread.
    nonisolated static let maxProxies = 2000
    /// Short lists are parsed at once, so that typing shows its result without a flicker.
    nonisolated static let maxImmediateBytes = 64 * 1024

    @Published private(set) var text = ""
    @Published private(set) var lines: [BatchProxyParseLine] = []
    @Published private(set) var isLoadingFile = false
    @Published private(set) var isParsing = false
    @Published var report: String?
    @Published var defaultKind: ProxyKind = .socks5

    private let readFile: @Sendable (URL) throws -> String
    /// Raised by everything that makes a running load or parse pointless.
    private var loadGeneration = 0
    private var parseGeneration = 0
    private(set) var loadTask: Task<Void, Never>?
    private var readTask: Task<String, Error>?
    private(set) var parseTask: Task<Void, Never>?

    init(readFile: @escaping @Sendable (URL) throws -> String = { try ManagerModel.readImportText(at: $0) }) {
        self.readFile = readFile
    }

    /// Typing, pasting and loaded files all come through here, so the size limit holds for each of them.
    func setText(_ newText: String) {
        guard newText != text else { return }
        guard newText.utf8.count <= ManagerModel.maxImportFileBytes else {
            report = L10n.text("文本超过 %lld MB 上限，没有粘贴。", ManagerModel.maxImportFileBytes / (1024 * 1024))
            return
        }
        cancelLoading()
        report = nil
        text = newText
        parseGeneration += 1
        guard newText.utf8.count > Self.maxImmediateBytes else {
            isParsing = false
            lines = ProxyStringParser.parseBatch(newText)
            return
        }
        lines = []
        isParsing = true
        let expected = parseGeneration
        parseTask = Task { [weak self] in
            let parsed = await Task.detached(priority: .userInitiated) { ProxyStringParser.parseBatch(newText) }.value
            guard let self, self.parseGeneration == expected else { return }
            self.lines = parsed
            self.isParsing = false
        }
    }

    func load(_ url: URL) {
        cancelLoading()
        report = nil
        isLoadingFile = true
        let expected = loadGeneration
        let read = readFile
        let reading = Task.detached(priority: .userInitiated) { try read(url) }
        readTask = reading
        loadTask = Task { [weak self] in
            let result = await reading.result
            guard let self, self.loadGeneration == expected else { return }
            self.isLoadingFile = false
            switch result {
            case .success(let content): self.setText(content)
            case .failure(let error): self.report = DisplayText.describe(error)
            }
        }
    }

    /// Stops a running load. The text that was there before stays.
    func cancelLoading() {
        readTask?.cancel()
        readTask = nil
        loadGeneration += 1
        isLoadingFile = false
    }

    // MARK: - Preview and import

    /// Lines that can be imported, without repeated ones.
    var candidates: [(line: Int, item: Item)] {
        var seen: Set<Connection> = []
        return lines.compactMap { line in
            guard let connection = connectionKey(line), seen.insert(connection).inserted, let parsed = line.parsed else { return nil }
            let proxy = ProxySettings(name: parsed.defaultDisplayName(fallbackKind: defaultKind), kind: parsed.kind ?? defaultKind,
                                      host: parsed.host, port: parsed.port, username: parsed.username)
            return (line: line.lineNumber, item: (proxy: proxy, password: parsed.password))
        }
    }

    func rows(existingNames: [String]) -> [Row] {
        let candidates = self.candidates
        let names = ManagerModel.resolveBatchProxyNames(draftNames: candidates.map { $0.item.proxy.name }, existingNames: existingNames)
        let nameByLine = Dictionary(uniqueKeysWithValues: zip(candidates.map { $0.line }, names))
        var firstLine: [Connection: Int] = [:]
        return lines.map { line in
            guard let connection = connectionKey(line), let parsed = line.parsed else {
                return Row(id: line.id, state: .rejected(line.failure ?? .unrecognized))
            }
            guard let name = nameByLine[line.lineNumber] else {
                return Row(id: line.id, state: .duplicate(ofLine: firstLine[connection] ?? line.lineNumber))
            }
            firstLine[connection] = line.lineNumber
            return Row(id: line.id, state: .ready(
                name: name,
                detail: "\(DisplayText.proxyKind(parsed.kind ?? defaultKind)) · \(parsed.endpoint)",
                hasLogin: parsed.username != nil
            ))
        }
    }

    private struct Connection: Hashable {
        let identity: ManagerModel.ProxyIdentity
        let password: String?
    }

    private func connectionKey(_ line: BatchProxyParseLine) -> Connection? {
        guard line.failure == nil, let parsed = line.parsed else { return nil }
        let proxy = ProxySettings(name: "", kind: parsed.kind ?? defaultKind, host: parsed.host, port: parsed.port, username: parsed.username)
        return Connection(identity: ManagerModel.ProxyIdentity(proxy), password: parsed.password)
    }

    /// Saves every usable line. Returns true when nothing is left that needs the user's attention.
    /// Otherwise the lines that are done disappear from the text and `report` says what happened.
    func importAll(into model: ManagerModel) -> Bool {
        guard !isLoadingFile, !isParsing else { return false }
        let candidates = self.candidates
        guard candidates.count <= Self.maxProxies else {
            report = L10n.text("一次最多导入 %lld 条代理，请分批导入。", Self.maxProxies)
            return false
        }
        let rejectedLines = Set(lines.filter { $0.failure != nil }.map(\.lineNumber))
        let result = model.importProxiesBatch(candidates.map { $0.item })
        if let error = result.transactionError {
            report = L10n.text("导入失败，没有保存任何代理：%@", error)
            return false
        }
        guard !rejectedLines.isEmpty || !result.skipped.isEmpty || result.cleanupError != nil else { return true }

        // Skipped lines are finished too: the proxy is already there. Only lines to correct stay.
        let done = Set(lines.map(\.lineNumber)).subtracting(rejectedLines)
        setText(Self.removingPhysicalLines(done, from: text))
        var parts = [L10n.text("已导入 %lld 条代理。", result.imported.count)]
        if !result.skipped.isEmpty {
            let details = result.skipped.prefix(3).map { L10n.text("%@：%@", $0.name, $0.reason) }.joined(separator: L10n.text("；"))
            parts.append(L10n.text("跳过 %lld 条（%@）", result.skipped.count, details))
        }
        if !rejectedLines.isEmpty { parts.append(L10n.text("剩下 %lld 行需要修改。", rejectedLines.count)) }
        if let error = result.cleanupError { parts.append(error) }
        report = parts.joined(separator: " ")
        return false
    }

    /// Uses the same line numbers as `ProxyStringParser.parseBatch`; comments stay.
    nonisolated static func removingPhysicalLines(_ numbers: Set<Int>, from raw: String) -> String {
        guard !numbers.isEmpty else { return raw }
        return ProxyStringParser.physicalLines(raw).enumerated()
            .filter { !numbers.contains($0.offset + 1) }
            .map { $0.element }
            .joined(separator: "\n")
    }
}
