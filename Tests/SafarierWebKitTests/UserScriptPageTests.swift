import XCTest
import WebKit
import SafarierCore
@testable import SafarierWebKit

/// What a script shows, opens and stores: menu commands, notifications, tabs, downloads, values in several tabs.
@MainActor
final class UserScriptPageTests: UserScriptBridgeTestCase {
    // MARK: - Temporary environments

    /// A temporary environment promises that nothing remains, not even what version 1.7.0 left there.
    func testTemporaryEnvironmentsLeaveNothingBehind() async throws {
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("shared", isDirectory: true))
        let temporary = Profile(name: "temporary", mode: .ephemeral), persistent = Profile(name: "persistent", mode: .persistent)
        let script = UUID()
        let files = UserScriptValueStore(baseDirectory: workspace.userScriptStorageDirectory)
        for profile in [temporary, persistent] {
            files.setValue("old", profileID: profile.id, scriptID: script, key: "k")
            _ = try UserScriptSupport.attach(profile: profile, workspace: workspace, to: WKWebViewConfiguration())
        }
        XCTAssertNil(files.getValue(profileID: temporary.id, scriptID: script, key: "k"))
        XCTAssertEqual(files.getValue(profileID: persistent.id, scriptID: script, key: "k") as? String, "old", "persistent environments keep their values")

        for (mode, remains) in [(ProfileMode.ephemeral, false), (.persistent, true)] {
            let page = try await openPage(header: ["@grant GM_setValue", "@grant GM_getValue"], mode: mode)
            page.runtime.onConnectRequest = { _, answer in answer(.allowAlways) }
            _ = try await page.call("await GM.setValue('visited', 'secret-page'); return 1;")
            _ = try await page.request("http://visited.safarier.test/")
            page.runtime.refreshStoredValues()
            let next = try await page.openAnotherTab()
            let value = try await next.call("return GM_getValue('visited');") as? String
            XCTAssertEqual(value, "secret-page", "values last for the session")
            XCTAssertEqual(page.runtime.connectStore.decisions(profileID: page.runtime.profileID, scriptID: page.scriptID), ["visited.safarier.test": .allow])

            let written = try contents(of: page.runtime.workspace.root)
            XCTAssertEqual(written.contains { $0.contains("secret-page") }, remains, "\(mode)")
            XCTAssertEqual(written.contains { $0.contains("visited.safarier.test") }, remains, "\(mode)")
        }
    }

    private func contents(of directory: URL) throws -> [String] {
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
        return files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    func testTemporaryEnvironmentsLogNoWebsites() async throws {
        for (mode, isLogged) in [(ProfileMode.ephemeral, false), (.persistent, true)] {
            let page = try await openPage(mode: mode)
            var lines: [String] = []
            page.runtime.onLog = { lines.append($0) }
            _ = try await page.request("http://public.safarier.test/visited?token=1")
            _ = try await page.request("http://refused.safarier.test/")
            _ = try await page.call("GM_log('saw article-title'); return 1;")
            _ = try await page.openAnotherTab()
            try await wait("the next page is logged") { lines.contains { $0.contains("matched") } }
            let log = lines.joined(separator: "\n")
            XCTAssertTrue(log.contains("Probe@1.0.0"), log)
            for text in ["public.safarier.test", "refused.safarier.test", "article-title"] { XCTAssertEqual(log.contains(text), isLogged, "\(mode) \(text): \(log)") }
            XCTAssertFalse(log.contains("token"))
        }
    }

    // MARK: - Menu commands

    func testMenuCommands() async throws {
        server.reply = { $0.path == "/frame" ? "<!doctype html><title>frame</title>" : "{}" }
        server.head = { $0.path == "/frame" ? ("200 OK", ["Content-Type: text/html"]) : ("200 OK", []) }
        let register = """
        window.__ran = 0;
        GM_registerMenuCommand('Shared', () => { window.__ran++; });
        if (window.top !== window) GM_registerMenuCommand('Only in frame', () => {});
        """
        let page = try await openPage(
            header: ["@grant GM_registerMenuCommand"], body: register, html: "<!doctype html><title>main</title><iframe src='/frame'></iframe>"
        )
        func items() -> [UserScriptMenuItem] { page.runtime.menuItems(in: page.webView) }
        try await wait("both frames registered") { items().count == 2 && items()[0].targets.count == 2 }
        XCTAssertEqual(items().map(\.name), ["Shared", "Only in frame"], "one entry for the same command in two frames")

        page.runtime.run(items()[0])
        let ran = try await page.call("""
        for (let i = 0; i < 100 && !(window.__ran === 1); i++) await new Promise(r => setTimeout(r, 20));
        return window.__ran;
        """) as? Int
        XCTAssertEqual(ran, 1)

        // The same ID changes an entry, and scripts choose their own IDs.
        let ids = try await page.call("""
        const first = GM_registerMenuCommand('A\\n ' + 'x'.repeat(500), () => {}, { id: 'mine', title: 'Tip', accessKey: 'S', autoClose: false });
        const second = GM_registerMenuCommand('B', () => {}, 'b');
        GM_registerMenuCommand('B2', () => {}, { id: second });
        GM_registerMenuCommand('Gone', () => {}, { id: 'gone' });
        GM_unregisterMenuCommand('gone');
        await GM.registerMenuCommand('Last', () => {});
        return [first, typeof second];
        """) as? [String]
        XCTAssertEqual(ids, ["mine", "number"])
        try await wait("the entries arrived") { items().contains { $0.name == "Last" } }
        let named = Dictionary(uniqueKeysWithValues: items().map { ($0.name, $0) })
        XCTAssertNil(named["Gone"])
        XCTAssertNil(named["B"])
        XCTAssertNotNil(named["B2"])
        let long = try XCTUnwrap(items().first { $0.name.hasPrefix("A") })
        XCTAssertEqual(long.name.count, 80)
        XCTAssertFalse(long.name.contains("\n"))
        XCTAssertEqual([long.title, long.accessKey], ["Tip", "s"])
        XCTAssertFalse(long.closesPanel)

        _ = try await page.call("for (let i = 0; i < 200; i++) GM_registerMenuCommand('Many ' + i, () => {}); return 1;")
        try await wait("the limit holds") { items().count == UserScriptRuntime.maximumCommands }
        XCTAssertTrue(page.runtime.menuItems(in: WKWebView()).isEmpty, "commands belong to their tab")
        page.webView.loadHTMLString("<title>next</title>", baseURL: URL(string: "about:blank"))
        try await wait("leaving the page removes its commands") { items().isEmpty }
    }

    // MARK: - Notifications

    private final class Presenter: UserScriptNotificationPresenter {
        var posted: [UserScriptNotification] = []
        var events: [@MainActor (UserScriptNotificationEvent) -> Void] = []
        var withdrawn: [String] = []

        func post(_ notification: UserScriptNotification, onEvent: @escaping @MainActor (UserScriptNotificationEvent) -> Void) {
            posted.append(notification)
            events.append(onEvent)
        }

        func withdraw(_ ids: [String]) { withdrawn += ids }
    }

    func testNotifications() async throws {
        let page = try await openPage(header: ["@grant GM_notification"])
        let presenter = Presenter()
        page.runtime.notificationPresenter = presenter
        var opened: [String] = []
        page.runtime.onOpenTab = { opened.append($0.url.absoluteString); return nil }
        _ = try await page.call("""
        window.__seen = [];
        window.__note = (name, extra) => GM_notification(Object.assign({
          text: name, silent: true, onclick: e => { window.__seen.push('click ' + name); if (name === 'prevented') e.preventDefault(); }, ondone: c => window.__seen.push('done ' + name + ' ' + c)
        }, extra));
        window.__note('plain', { title: 'Title' });
        window.__note('link', { url: 'https://example.com/a' });
        window.__note('prevented', { url: 'https://example.com/b' });
        window.__note('file', { url: 'file:///etc/hosts' });
        window.__note('short', { timeout: 100 });
        window.__promise = GM.notification('text', 'Second').then(c => window.__seen.push('promise ' + c));
        return 1;
        """)
        XCTAssertEqual(presenter.posted.map(\.text), ["plain", "link", "prevented", "file", "short", "text"])
        XCTAssertEqual(presenter.posted.map(\.title), ["Title", "Probe", "Probe", "Probe", "Probe", "Second"])
        XCTAssertEqual(presenter.posted.map(\.scriptName), Array(repeating: "Probe", count: 6))
        XCTAssertEqual(presenter.posted.map(\.isSilent), [true, true, true, true, true, false])
        XCTAssertEqual(Set(presenter.posted.map(\.id)).count, 6)
        for index in [0, 1, 2, 3] { presenter.events[index](.clicked) }
        presenter.events[5](.closed)
        try await wait("the short one times out") { presenter.withdrawn.contains(presenter.posted[4].id) }
        try await wait("the address opens") { !opened.isEmpty }
        let seen = try await page.call("await new Promise(r => setTimeout(r, 200)); return window.__seen;") as? [String] ?? []
        XCTAssertEqual(Set(seen), [
            "click plain", "done plain true", "click link", "done link true", "click prevented", "done prevented true",
            "click file", "done file true", "done short false", "promise false",
        ])
        XCTAssertEqual(seen.count, 10, "every callback runs once")
        XCTAssertEqual(opened, ["https://example.com/a"])
    }

    func testNotificationLimitsAndRefusal() async throws {
        let page = try await openPage(header: ["@grant GM_notification"])
        let presenter = Presenter()
        page.runtime.notificationPresenter = presenter
        let done = try await page.call("""
        const results = [];
        for (let i = 0; i < 15; i++) results.push(GM.notification({ text: 'n' + i, tag: i < 2 ? 'same' : undefined }));
        await Promise.all(results.slice(10));
        return results.length;
        """) as? Int
        XCTAssertEqual(done, 15, "calls over the limit still end")
        XCTAssertEqual(presenter.posted.count, UserScriptRuntime.maximumNotificationsPerMinute)
        XCTAssertEqual(presenter.posted[0].id, presenter.posted[1].id, "a tag replaces the earlier one")

        presenter.events[5](.refused)
        XCTAssertTrue(page.runtime.notificationsRefused, "the panel can say so")
        page.webView.loadHTMLString("<title>next</title>", baseURL: URL(string: "about:blank"))
        try await wait("leaving the page removes its notifications") { presenter.withdrawn.contains(presenter.posted[9].id) }
        XCTAssertFalse(presenter.withdrawn.contains(presenter.posted[0].id), "one with a tag stays")
    }

    // MARK: - Values

    func testOtherTabsHearValueChanges() async throws {
        let page = try await openPage(header: ["@grant GM_setValue", "@grant GM_getValue", "@grant GM_deleteValue", "@grant GM_addValueChangeListener"])
        let other = try await page.openAnotherTab()
        let listen = """
        window.__changes = [];
        GM_addValueChangeListener('k', (key, before, after, remote) => window.__changes.push(JSON.stringify([key, before ?? null, after ?? null, remote])));
        return 1;
        """
        _ = try await page.call(listen)
        _ = try await other.call(listen)
        _ = try await page.call("await GM.setValue('k', { a: 1, b: [2] }); await GM.setValue('other', 1); await GM.setValue('k', { b: [2], a: 1 }); await GM.deleteValue('k'); return 1;")
        let remote = try await other.call("""
        for (let i = 0; i < 100 && window.__changes.length < 2; i++) await new Promise(r => setTimeout(r, 20));
        await new Promise(r => setTimeout(r, 100));
        return window.__changes.concat(String(GM_getValue('other')));
        """) as? [String]
        XCTAssertEqual(remote, [#"["k",null,{"a":1,"b":[2]},true]"#, #"["k",{"a":1,"b":[2]},null,true]"#, "1"], "equal values are no change")
        let own = try await page.call("return window.__changes;") as? [String] ?? []
        XCTAssertEqual(own.count, 3)
        XCTAssertTrue(own.allSatisfy { $0.hasSuffix(",false]") }, "\(own)")
    }

    // MARK: - Tabs

    func testOpenedTabs() async throws {
        let page = try await openPage()
        var requests: [UserScriptTabRequest] = []
        var views: [WKWebView] = [], closed: [WKWebView] = []
        page.runtime.onOpenTab = { request in
            requests.append(request)
            guard request.url.path != "/refused" else { return nil }
            views.append(WKWebView())
            return views.last
        }
        page.runtime.onCloseTab = { closed.append($0) }
        _ = try await page.call("""
        window.__closed = [];
        window.__open = (url, options) => { const tab = GM_openInTab(url, options); tab.onclose = () => window.__closed.push(url); return tab; };
        window.__a = window.__open('/a');
        window.__b = window.__open('/b', { active: true, insert: true, setParent: true });
        window.__c = window.__open('/c', false);
        window.__d = window.__open('/d', { loadInBackground: false, insert: 2 });
        window.__open('/refused');
        window.__open('/private', { incognito: true });
        window.__e = await GM.openInTab('/e');
        return 1;
        """)
        XCTAssertEqual(requests.map(\.url.path), ["/a", "/b", "/c", "/d", "/refused", "/e"])
        XCTAssertEqual(requests.map(\.isActive), [false, true, true, true, false, false])
        XCTAssertEqual(requests.map(\.position), [.end, .afterCurrent, .end, .index(2), .end, .end])
        XCTAssertEqual(requests.map(\.returnsToParent), [false, true, false, false, false, false])
        XCTAssertTrue(requests.allSatisfy { $0.webView === page.webView && $0.source.host == "public.safarier.test" })

        _ = try await page.call("window.__a.close(); return 1;")
        try await wait("the script closes its tab") { closed.count == 1 }
        XCTAssertTrue(closed.first === views[0])
        page.runtime.tabClosed(views[0])
        page.runtime.tabClosed(views[1])
        page.runtime.tabClosed(WKWebView())
        let state = try await page.call("""
        for (let i = 0; i < 100 && window.__closed.length < 4; i++) await new Promise(r => setTimeout(r, 20));
        return [window.__closed.slice().sort().join(), window.__a.closed, window.__b.closed, window.__c.closed, window.__e.closed].join(' ');
        """) as? String
        XCTAssertEqual(state, "/a,/b,/private,/refused true true false false")
    }

    // MARK: - Downloads

    func testDownloadsGoThroughTheBrowser() async throws {
        let page = try await openPage(header: ["@grant GM_download"])
        var files: [UserScriptDownload] = []
        var events: [@MainActor (UserScriptDownloadEvent) -> Void] = []
        var cancelled = 0
        page.runtime.onDownload = { file, onEvent in
            files.append(file)
            events.append(onEvent)
            return { cancelled += 1 }
        }
        _ = try await page.call("""
        window.__log = [];
        const note = name => ({
          onload: () => window.__log.push('load ' + name), onerror: e => window.__log.push('error ' + name + ' ' + e.error),
          ontimeout: () => window.__log.push('timeout ' + name), onprogress: e => window.__log.push('progress ' + name + ' ' + e.loaded + '/' + e.total)
        });
        GM_download(Object.assign({ url: 'http://127.0.0.1:1/x', name: 'local' }, note('local')));
        GM_download(Object.assign({ url: 'file:///etc/hosts', name: 'file' }, note('file')));
        GM_download(Object.assign({ url: '/one', name: 'one.txt', headers: { 'X-A': '1' } }, note('one')));
        await new Promise(r => setTimeout(r, 100));
        GM_download(Object.assign({ url: 'http://cdn.safarier.test/two', saveAs: true }, note('two')));
        await new Promise(r => setTimeout(r, 100));
        window.__three = GM_download(Object.assign({ url: '/three' }, note('three')));
        window.__four = GM.download('/four', 'four.txt').then(() => window.__log.push('resolved four'));
        return 1;
        """)
        try await wait("four files start") { files.count == 4 }
        XCTAssertEqual(files.map(\.request.url?.path), ["/one", "/two", "/three", "/four"], "another website needs no question: the script does not see the file")
        XCTAssertEqual(files.map(\.name), ["one.txt", "", "", "four.txt"])
        XCTAssertEqual(files.map(\.asksForLocation), [false, true, false, false])
        XCTAssertEqual(files[0].request.value(forHTTPHeaderField: "X-A"), "1")
        let toPublic = await files[0].allowsRedirect(try XCTUnwrap(URL(string: "http://cdn.safarier.test/x")))
        XCTAssertTrue(toPublic)

        events[0](.progress(received: 5, total: 10))
        events[0](.finished)
        events[1](.failed(URLError(.timedOut)))
        events[3](.finished)
        _ = try await page.call("window.__three.abort(); return 1;")
        try await wait("the download is cancelled") { cancelled == 1 }
        let log = try await page.call("""
        for (let i = 0; i < 100 && window.__log.length < 7; i++) await new Promise(r => setTimeout(r, 20));
        return window.__log.slice().sort();
        """) as? [String]
        XCTAssertEqual(log, [
            "error file not_succeeded", "error local not_succeeded", "error three not_succeeded",
            "load one", "progress one 5/10", "resolved four", "timeout two",
        ])

        _ = try await page.call("GM_download('/five', 'five'); return 1;")
        try await wait("the fifth starts") { files.count == 5 }
        let toLocal = await files[4].allowsRedirect(try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/x")))
        XCTAssertFalse(toLocal, "a redirect cannot reach the local network either")
    }
}
