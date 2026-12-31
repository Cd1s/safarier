import XCTest
@testable import SafarierCore

final class ProfileTests: XCTestCase {
    func testValidProfilePasses() throws {
        let profile = Profile(
            name: "Work",
            mode: .persistent,
            languages: ["en-US", "en"],
            timeZoneIdentifier: "America/Los_Angeles",
            startURL: URL(string: "https://example.com"),
            notes: "note"
        )
        XCTAssertNoThrow(try profile.validate())
    }

    func testEmptyNameThrows() {
        let profile = Profile(name: "   ", mode: .ephemeral)
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .emptyName)
        }
    }

    func testNameTooLongThrows() {
        let name = String(repeating: "a", count: 65)
        let profile = Profile(name: name, mode: .ephemeral)
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .nameTooLong(65))
        }
    }

    func testInvalidLanguageTagThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, languages: ["en_US"])
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidLanguageTag("en_US"))
        }
    }

    func testUnknownTimeZoneThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, timeZoneIdentifier: "Mars/Phobos")
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .unknownTimeZone("Mars/Phobos"))
        }
    }

    func testUnsupportedStartURLSchemeThrows() {
        let profile = Profile(name: "P", mode: .ephemeral, startURL: URL(string: "ftp://example.com"))
        XCTAssertThrowsError(try profile.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .unsupportedStartURLScheme("ftp"))
        }
    }

    func testLegacyJSONDecodesWithDefaults() throws {
        let json = """
        {
            "id": "11111111-2222-3333-4444-555555555555",
            "name": "Legacy",
            "mode": "persistent",
            "createdAt": 0
        }
        """
        let profile = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
        XCTAssertEqual(profile.name, "Legacy")
        XCTAssertTrue(profile.hideApplePayCardStatus)
        XCTAssertEqual(profile.mode, .persistent)
        XCTAssertNil(profile.proxyID)
        XCTAssertEqual(profile.languages, [])
        XCTAssertNil(profile.timeZoneIdentifier)
        XCTAssertNil(profile.startURL)
        XCTAssertEqual(profile.notes, "")
        XCTAssertEqual(profile.spi, [], "旧记录没有 spi 字段时保持关闭，不因默认值变化而改变已有环境")
        XCTAssertFalse(profile.followProxyLanguages)
        XCTAssertFalse(profile.followProxyTimeZone)
        XCTAssertFalse(profile.bypassSystemProxy)
        XCTAssertFalse(profile.disableTrackingPrevention)
        XCTAssertTrue(profile.allowAutomaticPopups)
        XCTAssertFalse(profile.ignoreGlobalExtensions)
    }

    func testStrictSignupCompatibilityFlagsRoundTripAndClone() throws {
        let defaults = Profile(name: "Default", mode: .persistent)
        XCTAssertFalse(defaults.disableTrackingPrevention)
        XCTAssertTrue(defaults.allowAutomaticPopups)
        XCTAssertFalse(defaults.ignoreGlobalExtensions)

        let profile = Profile(
            name: "OracleSignup",
            mode: .persistent,
            disableTrackingPrevention: true,
            allowAutomaticPopups: false,
            ignoreGlobalExtensions: true
        )
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertTrue(decoded.disableTrackingPrevention)
        XCTAssertFalse(decoded.allowAutomaticPopups)
        XCTAssertTrue(decoded.ignoreGlobalExtensions)

        let copy = decoded.duplicated(name: "Copy")
        XCTAssertTrue(copy.disableTrackingPrevention)
        XCTAssertFalse(copy.allowAutomaticPopups)
        XCTAssertTrue(copy.ignoreGlobalExtensions)
    }

    func testApplePayCardStatusSettingRoundTripsAndClones() throws {
        XCTAssertTrue(Profile(name: "Default", mode: .persistent).hideApplePayCardStatus)
        let profile = Profile(name: "Opt out", mode: .persistent, hideApplePayCardStatus: false)
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertFalse(decoded.hideApplePayCardStatus)
        XCTAssertFalse(decoded.duplicated(name: "Copy").hideApplePayCardStatus)
    }

    func testLocalNetworkAccessSettingRoundTripsAndClones() throws {
        XCTAssertFalse(Profile(name: "Default", mode: .persistent).allowsLocalNetworkAccess)
        let profile = Profile(name: "LAN", mode: .persistent, allowsLocalNetworkAccess: true)
        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(profile))
        XCTAssertTrue(decoded.allowsLocalNetworkAccess)
        XCTAssertTrue(decoded.duplicated(name: "Copy").allowsLocalNetworkAccess)
    }

    func testFollowProxyFieldsRoundTrip() throws {
        let profile = Profile(name: "Follow", mode: .persistent, followProxyLanguages: true, followProxyTimeZone: true)
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertTrue(decoded.followProxyLanguages)
        XCTAssertTrue(decoded.followProxyTimeZone)
        XCTAssertEqual(decoded, profile)
        XCTAssertNoThrow(try decoded.validate())
    }

    func testDuplicateNameAddsIncrementingSuffix() {
        XCTAssertEqual(Profile.duplicateName(for: "美国-工作", existing: []), "美国-工作 副本")
        XCTAssertEqual(Profile.duplicateName(for: "美国-工作", existing: ["美国-工作", "美国-工作 副本"]), "美国-工作 副本 2")
        XCTAssertEqual(
            Profile.duplicateName(for: "美国-工作", existing: ["美国-工作 副本", "美国-工作 副本 2", "美国-工作 副本 3"]),
            "美国-工作 副本 4"
        )
        XCTAssertEqual(Profile.duplicateName(for: "  A  ", existing: []), "A 副本")
    }

    func testDuplicateNameStaysWithinMaxLength() throws {
        let long = String(repeating: "长", count: 64)
        let first = Profile.duplicateName(for: long, existing: [])
        XCTAssertEqual(first.count, Profile.maxNameLength)
        XCTAssertTrue(first.hasSuffix(" 副本"))
        let second = Profile.duplicateName(for: long, existing: [first])
        XCTAssertEqual(second.count, Profile.maxNameLength)
        XCTAssertTrue(second.hasSuffix(" 副本 2"))
        XCTAssertNoThrow(try Profile(name: second, mode: .persistent).validate())
    }

    func testDuplicatedCopiesSettingsWithNewID() {
        let original = Profile(
            name: "原环境", mode: .ephemeral, proxyID: UUID(),
            createdAt: Date(timeIntervalSince1970: 100),
            languages: ["th-TH", "th"], timeZoneIdentifier: "Asia/Bangkok",
            followProxyLanguages: true, followProxyTimeZone: false,
            startURL: URL(string: "https://example.com"), notes: "备注",
            spi: [.fingerprintingProtections, .disableWebRTC],
            subscriptionID: UUID(), nodeName: "🇹🇭 Bangkok 01", deviceModel: "macbook-air-13-m2"
        )
        let copy = original.duplicated(name: "原环境 副本")
        XCTAssertNotEqual(copy.id, original.id)
        XCTAssertEqual(copy.name, "原环境 副本")
        XCTAssertGreaterThan(copy.createdAt, original.createdAt)
        XCTAssertEqual(copy.mode, original.mode)
        XCTAssertEqual(copy.proxyID, original.proxyID)
        XCTAssertEqual(copy.languages, original.languages)
        XCTAssertEqual(copy.timeZoneIdentifier, original.timeZoneIdentifier)
        XCTAssertEqual(copy.followProxyLanguages, original.followProxyLanguages)
        XCTAssertEqual(copy.followProxyTimeZone, original.followProxyTimeZone)
        XCTAssertEqual(copy.startURL, original.startURL)
        XCTAssertEqual(copy.notes, original.notes)
        XCTAssertEqual(copy.spi, original.spi)
        XCTAssertEqual(copy.subscriptionID, original.subscriptionID)
        XCTAssertEqual(copy.nodeName, original.nodeName)
        XCTAssertEqual(copy.deviceModel, original.deviceModel)
    }

    func testEncodeDecodeRoundTrip() throws {
        let profile = Profile(
            name: "RoundTrip",
            mode: .ephemeral,
            proxyID: UUID(),
            languages: ["ja-JP"],
            timeZoneIdentifier: "Asia/Tokyo",
            startURL: URL(string: "https://example.org/start"),
            notes: "hello"
        )
        let data = try JSONEncoder().encode(profile)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        XCTAssertEqual(decoded, profile)
    }

    func testBypassSystemProxyRoundTripsClonesAndRejectsConflictingOutbound() throws {
        let localDirect = Profile(name: "LocalDirect", mode: .persistent, bypassSystemProxy: true)
        XCTAssertNoThrow(try localDirect.validate())
        XCTAssertFalse(localDirect.hasOutboundProxy, "本机网络直连不视作远程代理")
        XCTAssertFalse(localDirect.spi.contains(.disableWebRTC), "直连默认不强制关闭 WebRTC")

        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(localDirect))
        XCTAssertTrue(decoded.bypassSystemProxy)
        XCTAssertTrue(decoded.duplicated(name: "LocalDirect 副本").bypassSystemProxy)

        let conflicts: [Profile] = [
            Profile(name: "WithProxy", mode: .persistent, proxyID: UUID(), bypassSystemProxy: true),
            Profile(name: "WithSub", mode: .persistent, subscriptionID: UUID(), nodeName: "node", bypassSystemProxy: true),
            Profile(name: "WithCustom", mode: .persistent, customOutboundJSON: "{\"type\":\"socks\"}", bypassSystemProxy: true),
        ]
        for conflict in conflicts {
            XCTAssertThrowsError(try conflict.validate()) { error in
                XCTAssertEqual(error as? ProfileValidationError, .conflictingOutbound)
            }
        }
    }

    func testOutboundAtomicSwitchingClearsMutuallyExclusiveFieldsAndReportsSingboxRequirement() throws {
        var profile = Profile(name: "Switch", mode: .persistent)
        XCTAssertEqual(profile.outbound, .direct(bypassSystemProxy: false))
        XCTAssertFalse(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))

        profile.setOutbound(.direct(bypassSystemProxy: true))
        XCTAssertEqual(profile.outbound, .direct(bypassSystemProxy: true))
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())

        let proxyID = UUID()
        profile.setOutbound(.proxy(proxyID))
        XCTAssertEqual(profile.outbound, .proxy(proxyID))
        XCTAssertFalse(profile.bypassSystemProxy)
        XCTAssertFalse(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { $0 == proxyID }))
        XCTAssertNoThrow(try profile.validate())

        let subID = UUID()
        profile.setOutbound(.subscriptionNode(subscriptionID: subID, nodeName: "node-1"))
        XCTAssertEqual(profile.outbound, .subscriptionNode(subscriptionID: subID, nodeName: "node-1"))
        XCTAssertNil(profile.proxyID)
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())

        profile.setOutbound(.customSingbox("{\"type\":\"socks\"}"))
        XCTAssertEqual(profile.outbound, .customSingbox("{\"type\":\"socks\"}"))
        XCTAssertNil(profile.subscriptionID)
        XCTAssertNil(profile.nodeName)
        XCTAssertTrue(profile.requiresSingbox(hasUpstreamProxy: { _ in false }))
        XCTAssertNoThrow(try profile.validate())
    }

    func testLocalNetworkInterfacePinBackwardCompatibilityDuplicationAndValidation() throws {
        // S1：旧版 profiles.json 缺失 bypassSystemProxy / localNetworkInterface 字段时默认 false / nil
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "旧版环境",
          "mode": "persistent",
          "createdAt": 0
        }
        """
        let decodedLegacy = try JSONDecoder().decode(Profile.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.bypassSystemProxy)
        XCTAssertNil(decodedLegacy.localNetworkInterface)
        XCTAssertEqual(decodedLegacy.outbound, .direct(bypassSystemProxy: false, localInterface: nil))

        let legacyBypassJSON = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "旧版强制本机",
          "mode": "persistent",
          "createdAt": 0,
          "bypassSystemProxy": true
        }
        """
        let decodedBypass = try JSONDecoder().decode(Profile.self, from: Data(legacyBypassJSON.utf8))
        XCTAssertTrue(decodedBypass.bypassSystemProxy)
        XCTAssertNil(decodedBypass.localNetworkInterface)

        // S2 + S4：持久化、复制保留、不触发代理专用默认策略
        let pin = LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "en0")
        var profile = Profile(
            name: "热点环境",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: pin
        )
        XCTAssertFalse(profile.hasOutboundProxy)
        XCTAssertFalse(profile.spi.contains(.disableWebRTC))
        XCTAssertNoThrow(try profile.validate())

        let encoded = try JSONEncoder().encode(profile)
        let roundTrip = try JSONDecoder().decode(Profile.self, from: encoded)
        XCTAssertEqual(roundTrip.localNetworkInterface, pin)

        let copy = profile.duplicated(name: "热点环境 副本")
        XCTAssertNotEqual(copy.id, profile.id)
        XCTAssertTrue(copy.bypassSystemProxy)
        XCTAssertEqual(copy.localNetworkInterface, pin)

        // S3：关闭 bypassSystemProxy 或切出直连时自动清零；非法组合校验失败
        profile.setOutbound(.direct(bypassSystemProxy: false, localInterface: pin))
        XCTAssertNil(profile.localNetworkInterface)

        var orphanPin = Profile(name: "冲突1", mode: .persistent, bypassSystemProxy: false, localNetworkInterface: pin)
        XCTAssertThrowsError(try orphanPin.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .conflictingOutbound)
        }
        orphanPin.bypassSystemProxy = true
        orphanPin.proxyID = UUID()
        XCTAssertThrowsError(try orphanPin.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .conflictingOutbound)
        }

        let blankPin = Profile(
            name: "空白网卡",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(serviceID: " ", displayName: "Wi-Fi", interfaceName: "en0")
        )
        XCTAssertThrowsError(try blankPin.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidLocalNetworkInterface)
        }

        let blankIfPin = Profile(
            name: "空白接口名",
            mode: .persistent,
            bypassSystemProxy: true,
            localNetworkInterface: LocalNetworkInterfacePin(serviceID: "svc-wifi", displayName: "Wi-Fi", interfaceName: "")
        )
        XCTAssertThrowsError(try blankIfPin.validate()) { error in
            XCTAssertEqual(error as? ProfileValidationError, .invalidLocalNetworkInterface)
        }

        profile.setOutbound(.direct(bypassSystemProxy: true, localInterface: pin))
        profile.setOutbound(.proxy(UUID()))
        XCTAssertFalse(profile.bypassSystemProxy)
        XCTAssertNil(profile.localNetworkInterface)
    }

    func testCleanDisposableAndFollowExitRegion() throws {
        // 默认值及临时模式强制清零 cleanDisposable
        let normal = Profile(name: "Normal", mode: .persistent)
        XCTAssertFalse(normal.cleanDisposable)
        XCTAssertFalse(normal.isCleanDisposablePersistent)
        XCTAssertTrue(normal.supportsFollowExitRegion, "普通直连走本机网络/TUN 也支持按出口 IP 自动匹配语言与时区")

        let ephemeral = Profile(name: "Eph", mode: .ephemeral, cleanDisposable: true)
        XCTAssertFalse(ephemeral.cleanDisposable, "临时模式不启用洁净持久试用标记")
        XCTAssertFalse(ephemeral.isCleanDisposablePersistent)

        let trial = Profile(
            name: "OracleTrial",
            mode: .persistent,
            followProxyLanguages: true,
            followProxyTimeZone: true,
            bypassSystemProxy: true,
            cleanDisposable: true
        )
        XCTAssertTrue(trial.cleanDisposable)
        XCTAssertTrue(trial.isCleanDisposablePersistent)
        XCTAssertTrue(trial.supportsFollowExitRegion, "开启本机直连时支持按出口 IP 匹配语言与时区")

        let decoded = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(trial))
        XCTAssertTrue(decoded.cleanDisposable)
        XCTAssertTrue(decoded.isCleanDisposablePersistent)
        XCTAssertTrue(decoded.duplicated(name: "OracleTrial 副本").cleanDisposable)
    }

    func testAllowsLocalNetworkAccessDefaultsBackwardCompatibilityAndDuplication() throws {
        let defaultProfile = Profile(name: "Default", mode: .persistent)
        XCTAssertFalse(defaultProfile.allowsLocalNetworkAccess)

        let legacyJSON = """
        {
          "id": "33333333-3333-3333-3333-333333333333",
          "name": "Legacy",
          "mode": "persistent",
          "createdAt": 0
        }
        """
        let decodedLegacy = try JSONDecoder().decode(Profile.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(decodedLegacy.allowsLocalNetworkAccess)

        let allowed = Profile(name: "OAuthCallback", mode: .persistent, allowsLocalNetworkAccess: true)
        let roundTrip = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(allowed))
        XCTAssertTrue(roundTrip.allowsLocalNetworkAccess)
        XCTAssertTrue(roundTrip.duplicated(name: "OAuthCallback 副本").allowsLocalNetworkAccess)
    }
}
