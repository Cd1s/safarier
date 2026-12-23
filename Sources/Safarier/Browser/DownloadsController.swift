import AppKit
import SafarierCore
import SafarierWebKit
import WebKit

/// 一个环境（Runner 进程）里的下载：存到「下载」文件夹，重名自动加序号；走的是这个环境的网络（同一代理）。
@MainActor
final class DownloadsController: NSObject, WKDownloadDelegate {
    @MainActor
    final class Item {
        /// Counts up from 1 while the environment runs.
        let number: Int
        let download: WKDownload
        /// The tab it began in, while that is open.
        weak var tab: BrowserWindowController?
        var destination: URL?
        var finished = false
        var failure: String?
        var observation: NSKeyValueObservation?
        let options: Options?

        init(number: Int, download: WKDownload, options: Options?) {
            self.number = number
            self.download = download
            self.options = options
        }

        var name: String { destination?.lastPathComponent ?? download.originalRequest?.url?.lastPathComponent ?? L10n.text("下载") }
    }

    /// For downloads a userscript started.
    struct Options {
        /// Empty: the name the site suggests.
        let name: String
        /// Asks in this window where to save the file.
        let window: NSWindow?
        let allowsRedirect: @MainActor (URL) async -> Bool
        let onEvent: @MainActor (UserScriptDownloadEvent) -> Void
    }

    private(set) var items: [Item] = []
    /// 有新下载或进度变化时通知（窗口据此显示工具栏按钮、刷新列表）。
    var onChange: (() -> Void)?
    /// Tests save somewhere else.
    var directory: URL

    init(directory: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")) {
        self.directory = directory
    }

    func track(_ download: WKDownload, options: Options? = nil, from tab: BrowserWindowController? = nil) {
        download.delegate = self
        let item = Item(number: (items.first?.number ?? 0) + 1, download: download, options: options)
        item.tab = tab
        item.observation = download.progress.observe(\.fractionCompleted) { [weak self, weak item] progress, _ in
            let received = progress.completedUnitCount, total = progress.totalUnitCount
            DispatchQueue.main.async {
                self?.onChange?()
                if let item, !item.finished, item.failure == nil { item.options?.onEvent(.progress(received: received, total: total)) }
            }
        }
        items.insert(item, at: 0)
        onChange?()
    }

    func cancel(_ download: WKDownload) {
        download.cancel(nil)
        guard let item = item(for: download), !item.finished, item.failure == nil else { return }
        item.failure = L10n.text("已取消")
        onChange?()
        item.options?.onEvent(.failed(URLError(.cancelled)))
    }

    private func item(for download: WKDownload) -> Item? {
        items.first { $0.download === download }
    }

    // MARK: - WKDownloadDelegate

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let item = self.item(for: download)
        let name = Self.fileName(item?.options?.name ?? "") ?? (suggestedFilename.isEmpty ? "download" : suggestedFilename)
        var url = uniqueDestination(for: name)
        if let window = item?.options?.window {
            let panel = NSSavePanel()
            panel.directoryURL = directory
            panel.nameFieldStringValue = url.lastPathComponent
            guard await panel.beginSheetModal(for: window) == .OK, let chosen = panel.url else {
                cancel(download)
                return nil
            }
            url = chosen
            if FileManager.default.fileExists(atPath: chosen.path) {
                // The user agreed to replace it, but WebKit only writes to a new file, and this download can still fail.
                do {
                    try FileManager.default.trashItem(at: chosen, resultingItemURL: nil)
                } catch {
                    url = uniqueDestination(for: chosen.lastPathComponent, in: chosen.deletingLastPathComponent())
                }
            }
        }
        item?.destination = url
        onChange?()
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let item = item(for: download) else { return }
        if let destination = item.destination {
            DownloadQuarantine.apply(to: destination)
        }
        item.finished = true
        onChange?()
        item.options?.onEvent(.finished)
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        guard let options = item(for: download)?.options else { return decisionHandler(.allow) }
        guard let url = request.url else { return decisionHandler(.cancel) }
        Task { @MainActor in decisionHandler(await options.allowsRedirect(url) ? .allow : .cancel) }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        guard let item = item(for: download), item.failure == nil else { return }
        item.failure = error.localizedDescription
        onChange?()
        item.options?.onEvent(.failed(error))
    }

    /// A server or a script chooses this name. No path separators, no hidden files, no characters that turn `gpj.exe` around on
    /// screen, and short enough for the file system together with a number. `nil` when nothing is left.
    private static func cleanName(_ text: String) -> String? {
        var name = PromptText.visible(text).replacingOccurrences(of: "/", with: "-")
        name = String(name.drop { $0 == "." || $0.isWhitespace })
        let ext = (name as NSString).pathExtension
        while name.utf8.count > 200 {
            var base = (name as NSString).deletingPathExtension
            guard !ext.isEmpty, ext.utf8.count < 40, base.count > 1 else { name.removeLast(); continue }
            base.removeLast()
            name = "\(base).\(ext)"
        }
        return name.isEmpty ? nil : name
    }

    static func safeName(_ suggested: String) -> String { cleanName(suggested) ?? "download" }

    /// The name a script chose, or `nil` when the site's own name has to do.
    static func fileName(_ name: String) -> String? { cleanName(name.replacingOccurrences(of: ":", with: "-")) }

    private func uniqueDestination(for filename: String, in folder: URL? = nil) -> URL {
        let directory = folder ?? self.directory
        let safe = Self.safeName(filename)
        var candidate = directory.appendingPathComponent(safe)
        let base = (safe as NSString).deletingPathExtension
        let ext = (safe as NSString).pathExtension
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent(ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)")
            index += 1
        }
        return candidate
    }

    // MARK: - 弹出列表

    func makePopoverContent() -> NSViewController {
        let controller = NSViewController()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let title = NSTextField(labelWithString: L10n.text("下载"))
        title.font = .boldSystemFont(ofSize: 13)
        stack.addArrangedSubview(title)
        for item in items.prefix(12) {
            stack.addArrangedSubview(row(for: item))
        }
        if items.isEmpty {
            stack.addArrangedSubview(NSTextField(labelWithString: L10n.text("没有下载")))
        }
        stack.frame = NSRect(x: 0, y: 0, width: 340, height: stack.fittingSize.height)
        controller.view = stack
        controller.preferredContentSize = NSSize(width: 340, height: stack.fittingSize.height)
        return controller
    }

    private func row(for item: Item) -> NSView {
        let name = NSTextField(labelWithString: item.name)
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 12, weight: .medium)
        let status: String
        if let failure = item.failure {
            status = L10n.text("失败：%@", failure)
        } else if item.finished {
            status = L10n.text("已完成")
        } else {
            let progress = item.download.progress
            status = progress.totalUnitCount > 0
                ? "\(ByteCountFormatter.string(fromByteCount: progress.completedUnitCount, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: progress.totalUnitCount, countStyle: .file))"
                : L10n.text("正在下载…")
        }
        let detail = NSTextField(labelWithString: status)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = item.failure == nil ? .secondaryLabelColor : .systemRed
        let text = NSStackView(views: [name, detail])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        var views: [NSView] = [text]
        if !item.finished, item.failure == nil {
            let bar = NSProgressIndicator()
            bar.isIndeterminate = item.download.progress.totalUnitCount <= 0
            bar.doubleValue = item.download.progress.fractionCompleted * 100
            bar.style = .bar
            bar.controlSize = .small
            bar.widthAnchor.constraint(equalToConstant: 80).isActive = true
            if bar.isIndeterminate { bar.startAnimation(nil) }
            views.append(bar)
        } else if let destination = item.destination, item.finished {
            let reveal = NSButton(image: NSImage(systemSymbolName: "magnifyingglass.circle.fill", accessibilityDescription: L10n.text("在访达中显示"))!, target: nil, action: nil)
            reveal.isBordered = false
            reveal.toolTip = L10n.text("在访达中显示")
            let action = RevealAction(url: destination)
            reveal.target = action
            reveal.action = #selector(RevealAction.reveal)
            objc_setAssociatedObject(reveal, &RevealAction.key, action, .OBJC_ASSOCIATION_RETAIN)
            views.append(reveal)
        }
        let row = NSStackView(views: views)
        row.spacing = 8
        row.widthAnchor.constraint(equalToConstant: 316).isActive = true
        text.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return row
    }
}

private final class RevealAction: NSObject {
    nonisolated(unsafe) static var key = 0
    let url: URL
    init(url: URL) { self.url = url }
    @objc func reveal() { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}
