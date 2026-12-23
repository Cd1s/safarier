import XCTest
import SafarierCore
import SafarierNetwork
@testable import Safarier

/// 命令行 `--lang` / `--tz` 的来源选项和自定义值。
@MainActor
final class ManagerCLITests: XCTestCase {
    func testLanguageOption() {
        for raw in ["proxy", "auto", "PROXY"] {
            let option = ManagerCLI.parseLanguageOption(raw)
            XCTAssertTrue(option.follow, raw)
            XCTAssertEqual(option.languages, [], raw)
        }
        for raw in ["timezone", "TIMEZONE", "system", "none"] {
            let option = ManagerCLI.parseLanguageOption(raw)
            XCTAssertFalse(option.follow, raw)
            XCTAssertEqual(option.languages, [], raw)
        }
        let custom = ManagerCLI.parseLanguageOption("th-TH, th")
        XCTAssertFalse(custom.follow)
        XCTAssertEqual(custom.languages, ["th-TH", "th"])
    }

    func testTimeZoneOption() {
        for raw in ["proxy", "auto"] {
            let option = ManagerCLI.parseTimeZoneOption(raw)
            XCTAssertTrue(option.follow, raw)
            XCTAssertNil(option.identifier, raw)
        }
        for raw in ["system", "none"] {
            let option = ManagerCLI.parseTimeZoneOption(raw)
            XCTAssertFalse(option.follow, raw)
            XCTAssertNil(option.identifier, raw)
        }
        let custom = ManagerCLI.parseTimeZoneOption("Asia/Bangkok")
        XCTAssertFalse(custom.follow)
        XCTAssertEqual(custom.identifier, "Asia/Bangkok")
    }

    func testCLIUpdatesAndClearsUpstreamAndProtectsReferences() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)
        let entry = ProxySettings(name: "Entry", kind: .socks5, host: "192.0.2.1", port: 1080)
        let exit = ProxySettings(name: "Exit", kind: .httpConnect, host: "192.0.2.2", port: 8080)
        try workspace.proxies.insert(entry)
        try workspace.proxies.insert(exit)
        XCTAssertEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", entry.id.uuidString]), 0)
        XCTAssertEqual(try workspace.proxies.record(id: exit.id)?.upstream, .proxy(entry.id))
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "delete", entry.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "update", entry.id.uuidString, "--upstream-proxy", exit.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", exit.id.uuidString]), 0)
        XCTAssertEqual(ManagerCLI.run(["proxy", "update", exit.id.uuidString, "--upstream-proxy", "none"]), 0)
        XCTAssertNil(try workspace.proxies.record(id: exit.id)?.upstream)
        XCTAssertEqual(ManagerCLI.run(["proxy", "add", "--name", "Chained", "--kind", "socks5", "--host", "192.0.2.3", "--port", "1080", "--upstream-proxy", entry.id.uuidString]), 0)
        XCTAssertEqual(try workspace.proxies.all().last?.upstream, .proxy(entry.id))
    }

    func testCLIProfileLocalNetworkAccessFlags() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)

        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "Guarded"]), 0)
        let guarded = try XCTUnwrap(workspace.profiles.all().first { $0.name == "Guarded" })
        XCTAssertFalse(guarded.allowsLocalNetworkAccess)
        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "LAN", "--allow-local-network"]), 0)
        XCTAssertEqual(try workspace.profiles.all().first { $0.name == "LAN" }?.allowsLocalNetworkAccess, true)

        XCTAssertEqual(ManagerCLI.run(["profile", "update", guarded.id.uuidString, "--allow-local-network"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: guarded.id)?.allowsLocalNetworkAccess, true)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", guarded.id.uuidString, "--allow-local-network", "--no-allow-local-network"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: guarded.id)?.allowsLocalNetworkAccess, true)
        XCTAssertEqual(ManagerCLI.run(["profile", "update", guarded.id.uuidString, "--no-allow-local-network"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: guarded.id)?.allowsLocalNetworkAccess, false)
    }

    func testCLIProfileCreateUpdateAndConflictsForBypassSystemProxy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }
        let workspace = SafarierWorkspace(root: root)
        let proxy = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.proxies.insert(proxy)

        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "LocalOnly", "--bypass-system-proxy"]), 0)
        let created = try XCTUnwrap(workspace.profiles.all().first { $0.name == "LocalOnly" })
        XCTAssertTrue(created.bypassSystemProxy)
        XCTAssertFalse(created.hasOutboundProxy)
        XCTAssertEqual(ManagerCLI.run(["profile", "list"]), 0)

        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "Conflict", "--bypass-system-proxy", "--proxy", proxy.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--bypass-system-proxy", "--no-bypass-system-proxy"]), 0)

        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--no-bypass-system-proxy"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.bypassSystemProxy, false)

        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--proxy", proxy.id.uuidString]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--bypass-system-proxy"]), 0, "未显式解绑代理时应拒绝直接开启本机直连")
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--node", "none", "--bypass-system-proxy"]), 0, "仅传 --node none 时仍保留独立代理，必须拒绝开启本机直连")
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.proxyID, proxy.id, "失败后原独立代理必须保持完整不被清空")
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--proxy", "none", "--bypass-system-proxy"]), 0)
        let updated = try XCTUnwrap(workspace.profiles.record(id: created.id))
        XCTAssertNil(updated.proxyID)
        XCTAssertTrue(updated.bypassSystemProxy)

        // Direct environments (including local-network direct) may follow the exit IP of the current network.
        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "FollowExit", "--bypass-system-proxy", "--lang", "proxy", "--tz", "auto"]), 0)
        let follower = try XCTUnwrap(workspace.profiles.all().first { $0.name == "FollowExit" })
        XCTAssertTrue(follower.followProxyLanguages)
        XCTAssertTrue(follower.followProxyTimeZone)
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--tz", "proxy"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.followProxyTimeZone, true)
    }

    func testCLIProfileLocalInterfaceSelectionAndValidation() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let previous = ProcessInfo.processInfo.environment["SAFARIER_HOME"]
        setenv("SAFARIER_HOME", root.path, 1)
        defer { if let previous { setenv("SAFARIER_HOME", previous, 1) } else { unsetenv("SAFARIER_HOME") } }

        let previousProvider = ManagerCLI.localNetworkSnapshotProvider
        defer { ManagerCLI.localNetworkSnapshotProvider = previousProvider }
        ManagerCLI.localNetworkSnapshotProvider = {
            NetworkStateSnapshot(
                primaryInterface: "en5",
                primaryServiceID: "svc-eth",
                serviceOrder: ["svc-eth", "svc-wifi", "svc-apple-usb", "svc-dup1", "svc-dup2"],
                services: [
                    NetworkServiceState(id: "svc-eth", interfaceName: "en5", displayName: "USB 10/100/1000 LAN", kind: .ethernet, ipv4Addresses: ["192.168.1.42"]),
                    NetworkServiceState(id: "svc-wifi", interfaceName: "en0", displayName: "Wi-Fi", kind: .wifi, ipv4Addresses: ["172.20.10.2"]),
                    NetworkServiceState(id: "svc-apple-usb", interfaceName: "en9", displayName: "Apple USB Ethernet Adapter", kind: .ethernet, ipv4Addresses: ["192.168.2.10"]),
                    NetworkServiceState(id: "svc-dup1", interfaceName: "en7", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: []),
                    NetworkServiceState(id: "svc-dup2", interfaceName: "en8", displayName: "USB LAN", kind: .ethernet, ipv4Addresses: []),
                ]
            )
        }

        let workspace = SafarierWorkspace(root: root)
        let proxy = ProxySettings(name: "P", kind: .socks5, host: "192.0.2.10", port: 1080)
        try workspace.proxies.insert(proxy)

        // 1. 合法创建：按接口名 en0 解析为完整 serviceID/displayName/interfaceName
        XCTAssertEqual(ManagerCLI.run(["profile", "create", "--name", "Hotspot", "--bypass-system-proxy", "--local-interface", "en0"]), 0)
        let created = try XCTUnwrap(workspace.profiles.all().first { $0.name == "Hotspot" })
        XCTAssertTrue(created.bypassSystemProxy)
        XCTAssertEqual(created.localNetworkInterface, LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "en0"))
        XCTAssertEqual(ManagerCLI.outboundLabel(created, proxies: [:], subscriptions: [:]), "direct(local:en0)")

        // 2. 更新：按服务 ID 切换网卡，再传 auto 切回自动主网
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--local-interface", "svc-eth"]), 0)
        let switched = try XCTUnwrap(workspace.profiles.record(id: created.id))
        XCTAssertEqual(switched.localNetworkInterface?.interfaceName, "en5")
        XCTAssertEqual(ManagerCLI.outboundLabel(switched, proxies: [:], subscriptions: [:]), "direct(local:en5)")

        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--local-interface", "auto"]), 0)
        let autoProfile = try XCTUnwrap(workspace.profiles.record(id: created.id))
        XCTAssertTrue(autoProfile.bypassSystemProxy)
        XCTAssertNil(autoProfile.localNetworkInterface)
        XCTAssertEqual(ManagerCLI.outboundLabel(autoProfile, proxies: [:], subscriptions: [:]), "direct(local)")

        // 3. 按展示名匹配唯一服务（含 "Apple USB Ethernet Adapter" 不被 "ap" 虚拟前缀误杀），且 --no-bypass-system-proxy 自动清空锁定
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--local-interface", "Apple USB Ethernet Adapter"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.localNetworkInterface?.serviceID, "svc-apple-usb")
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--local-interface", "Wi-Fi"]), 0)
        XCTAssertEqual(try workspace.profiles.record(id: created.id)?.localNetworkInterface?.serviceID, "svc-wifi")
        XCTAssertEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--no-bypass-system-proxy"]), 0)
        let cleared = try XCTUnwrap(workspace.profiles.record(id: created.id))
        XCTAssertFalse(cleared.bypassSystemProxy)
        XCTAssertNil(cleared.localNetworkInterface)

        // 4. 冲突与非法参数拦截：先做纯语法互斥（不触发系统快照），再校验虚拟/重名/不存在
        var snapshotCalls = 0
        let baseProvider = ManagerCLI.localNetworkSnapshotProvider
        ManagerCLI.localNetworkSnapshotProvider = {
            snapshotCalls += 1
            return baseProvider()
        }
        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "NoBypass", "--local-interface", "en0"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "WithProxy", "--proxy", proxy.id.uuidString, "--local-interface", "en0"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--proxy", proxy.id.uuidString, "--local-interface", "nonexistent"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--local-interface", "en0"]), 0, "未开启本机直连时不允许单独锁定网卡")
        XCTAssertNotEqual(ManagerCLI.run(["profile", "update", created.id.uuidString, "--no-bypass-system-proxy", "--local-interface", "en0"]), 0)
        XCTAssertEqual(snapshotCalls, 0, "参数语法互斥错误必须在采集系统网卡快照前拦截")

        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "Virt", "--bypass-system-proxy", "--local-interface", "utun4"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "Ambiguous", "--bypass-system-proxy", "--local-interface", "USB LAN"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "Missing", "--bypass-system-proxy", "--local-interface", "en99"]), 0)
        XCTAssertNotEqual(ManagerCLI.run(["profile", "create", "--name", "MissingAppleName", "--bypass-system-proxy", "--local-interface", "Apple LAN"]), 0)
    }
}
