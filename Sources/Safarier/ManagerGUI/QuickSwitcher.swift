import AppKit
import Combine
import SwiftUI
import SafarierCore

/// Small panel to open an environment or bring it to the front by typing part of its name (⌥⌘K).
/// It belongs to the manager, because only the manager can start environments with all its checks. A browser window
/// asks for it through `ManagerWakeup` and gets the focus back on Esc.
@MainActor
final class QuickSwitcherController: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
        /// Esc with the focus outside the text field.
        var onCancel: () -> Void = {}
        override func cancelOperation(_ sender: Any?) { onCancel() }
    }

    private let model: ManagerModel
    /// Launch problems are shown by the main window, which may be closed.
    private let showMainWindow: () -> Void
    private var panel: Panel?
    private(set) var previousApplication: NSRunningApplication?
    private var messageObserver: AnyCancellable?
    private var launchObserver: AnyCancellable?
    private var shownAt = Date.distantPast

    init(model: ManagerModel, showMainWindow: @escaping () -> Void) {
        self.model = model
        self.showMainWindow = showMainWindow
    }

    var isVisible: Bool { panel?.isVisible == true }

    func toggle(returningTo requester: Int32? = nil) {
        if isVisible {
            dismiss(returning: true)
        } else {
            show(returningTo: requester)
        }
    }

    func show(returningTo requester: Int32? = nil) {
        guard !isVisible else {
            panel?.makeKeyAndOrderFront(nil)
            return
        }
        model.reload()
        // A manager that has just been started for this is in front already, so the browser says who it is.
        let previous = requester.flatMap { NSRunningApplication(processIdentifier: $0) } ?? NSWorkspace.shared.frontmostApplication
        previousApplication = previous?.processIdentifier == getpid() ? nil : previous

        let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                          styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        panel.title = L10n.text("快速切换环境")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.delegate = self
        panel.onCancel = { [weak self] in self?.dismiss(returning: true) }
        // A new view every time: the switcher always starts with an empty query.
        let content = NSHostingView(rootView: QuickSwitcherView(
            model: model,
            onOpen: { [weak self] in self?.open($0) },
            onCancel: { [weak self] in self?.dismiss(returning: true) }
        ))
        content.sizingOptions = []
        panel.contentView = content
        if let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2,
                                         y: frame.minY + (frame.height - panel.frame.height) * 0.65))
        }
        self.panel = panel
        shownAt = Date()
        // The panel first: becoming active without any window would bring up the main window.
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func open(_ profile: Profile) {
        dismiss(returning: false)
        messageObserver = model.$message.dropFirst().compactMap { $0 }.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.showMainWindow() }
        }
        model.openOrBringToFront(profile)
        // Later messages have nothing to do with this launch and must not bring up the main window.
        guard model.runState(profile.id) == .starting else { return stopObservingLaunch() }
        launchObserver = model.$starting.filter { !$0.contains(profile.id) }.sink { [weak self] _ in
            // The model clears the state first and reports the reason right after.
            DispatchQueue.main.async { [weak self] in self?.stopObservingLaunch() }
        }
    }

    private func stopObservingLaunch() {
        messageObserver = nil
        launchObserver = nil
    }

    private func dismiss(returning: Bool) {
        guard let panel else { return }
        self.panel = nil
        panel.delegate = nil
        panel.close()
        if returning { previousApplication?.activate(options: []) }
        previousApplication = nil
    }

    /// A click elsewhere: the user has moved on. While the manager is still becoming active, however, the system may
    /// prefer its main window for a moment.
    func windowDidResignKey(_ notification: Notification) {
        let isAppearing = Date().timeIntervalSince(shownAt) < 0.5
        DispatchQueue.main.async { [weak self] in
            guard let self, let panel = self.panel, !panel.isKeyWindow else { return }
            if isAppearing { panel.makeKeyAndOrderFront(nil) } else { self.dismiss(returning: false) }
        }
    }
}

struct QuickSwitcherView: View {
    @ObservedObject var model: ManagerModel
    let onOpen: (Profile) -> Void
    let onCancel: () -> Void
    @State private var query = ""
    @State private var selected: UUID?
    @State private var wantsFocus = true

    var body: some View {
        let hits = model.quickSwitcherHits(query)
        let ids = hits.map(\.id)
        let target = ResultNavigation.target(selected: selected, in: ids)
        VStack(spacing: 0) {
            ProfileSearchField(
                text: $query, prompt: L10n.text("搜索环境、账号或备注"), size: .large,
                wantsFocus: wantsFocus, onFocused: { wantsFocus = false }
            ) { command in
                switch command {
                case .next: selected = ResultNavigation.neighbor(of: target, in: ids, offset: 1)
                case .previous: selected = ResultNavigation.neighbor(of: target, in: ids, offset: -1)
                case .open:
                    if let hit = hits.first(where: { $0.id == target }) { onOpen(hit.profile) } else { NSSound.beep() }
                case .cancel: onCancel()
                }
                return true
            }
            .padding(12)
            Divider()
            if hits.isEmpty {
                Group {
                    if model.profiles.isEmpty {
                        Text("还没有环境").foregroundStyle(.secondary)
                    } else {
                        NoSearchResults(query: query)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                results(hits, target: target)
            }
            Divider()
            Text("↩ 打开或切换到环境 · ↑↓ 选择 · Esc 关闭")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The panel has a transparent title bar that would push the content down.
        .ignoresSafeArea()
        .onChange(of: query) { _, _ in selected = nil }
    }

    private func results(_ hits: [ProfileSearchHit], target: UUID?) -> some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(hits) { hit in
                        ProfileRow(profile: hit.profile, proxy: model.proxyBinding(for: hit.profile),
                                   state: model.runState(hit.id), match: hit.match, group: model.group(of: hit.profile))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .background(RoundedRectangle(cornerRadius: 7)
                                .fill(hit.id == target ? Color.accentColor.opacity(0.22) : Color.clear))
                            .contentShape(Rectangle())
                            .onTapGesture { onOpen(hit.profile) }
                            .accessibilityAddTraits(hit.id == target ? [.isButton, .isSelected] : .isButton)
                    }
                }
                .padding(6)
            }
            .onChange(of: target) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }
}
