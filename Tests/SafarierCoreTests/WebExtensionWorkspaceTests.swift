import XCTest
@testable import SafarierCore

final class WebExtensionWorkspaceTests: XCTestCase {
    func testImportEnableDisableAndRemoveUnpackedExtension() throws {
        let root = try makeTempDirectory("extension-workspace")
        let source = root.appendingPathComponent("source", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Example Tools","version":"1.2.3","content_scripts":[{"matches":["https://example.com/*"],"js":["content.js"]}]}"#.utf8)
            .write(to: source.appendingPathComponent("manifest.json"))
        try Data("console.log('example');".utf8).write(to: source.appendingPathComponent("content.js"))

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let profileID = UUID()
        let record = try workspace.importExtension(from: source)
        XCTAssertEqual(record.name, "Example Tools")
        XCTAssertEqual(record.version, "1.2.3")
        XCTAssertEqual(record.manifestVersion, 3)
        XCTAssertEqual(
            workspace.extensionResourceURL(for: record.id),
            workspace.extensionsDirectory.appendingPathComponent(record.id.uuidString, isDirectory: true)
        )
        XCTAssertNotNil(record.revision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceDirectory(for: record).appendingPathComponent("manifest.json").path))
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)

        let summary = try workspace.extensionPermissions(for: record)
        try workspace.enableExtension(record.id, for: profileID, consentedTo: summary)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileID), [record.withProfile(profileID, consent: summary)])
        try workspace.disableExtension(record.id, for: profileID)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileID).isEmpty)
        XCTAssertEqual(try workspace.removeExtension(name: "example tools"), record)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    func testImportAppexResourcesAndRejectUnsupportedManifest() throws {
        let root = try makeTempDirectory("extension-appex")
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Demo.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"App Extension","version":"1"}"#.utf8).write(to: resources.appendingPathComponent("manifest.json"))
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let record = try workspace.importExtension(from: root.appendingPathComponent("Demo.appex"))
        XCTAssertEqual(record.manifestVersion, 2)

        let bad = root.appendingPathComponent("bad", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":1,"name":"Old","version":"1"}"#.utf8).write(to: bad.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importExtension(from: bad)) { error in
            guard case WorkspaceError.unsupportedExtensionManifestVersion(1) = error else {
                return XCTFail("非预期错误：\(error)")
            }
        }
    }

    func testImportZipArchiveFlatAndSingleNestedFolder() throws {
        let root = try makeTempDirectory("extension-zip")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 顶层直接包含 manifest.json 的普通 zip。
        let flatZIPData = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Flat Zip Ext","version":"1.0.0"}"#.utf8)),
            .file("background.js", Data("console.log('flat');".utf8)),
        ])
        let flatZIPURL = root.appendingPathComponent("flat.zip")
        try flatZIPData.write(to: flatZIPURL)

        let flatRecord = try workspace.importExtension(from: flatZIPURL)
        XCTAssertEqual(flatRecord.name, "Flat Zip Ext")
        XCTAssertEqual(flatRecord.version, "1.0.0")
        XCTAssertEqual(flatRecord.manifestVersion, 3)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceDirectory(for: flatRecord).appendingPathComponent("background.js").path))

        // 2. 顶层嵌套唯一文件夹且含 __MACOSX 与 .DS_Store 杂项的 zip。
        let nestedZIPData = makeStoredZIP([
            .file("__MACOSX/._my-ext", Data("junk".utf8)),
            .file(".DS_Store", Data("ds".utf8)),
            .file("my-ext/manifest.json", Data(#"{"manifest_version":3,"name":"Nested Zip Ext","version":"2.1.0"}"#.utf8)),
            .file("my-ext/content.js", Data("console.log('nested');".utf8)),
        ])
        let nestedZIPURL = root.appendingPathComponent("nested.zip")
        try nestedZIPData.write(to: nestedZIPURL)

        let nestedRecord = try workspace.importExtension(from: nestedZIPURL)
        XCTAssertEqual(nestedRecord.name, "Nested Zip Ext")
        XCTAssertEqual(nestedRecord.version, "2.1.0")
        let nestedResourceRoot = workspace.extensionResourceDirectory(for: nestedRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedResourceRoot.appendingPathComponent("manifest.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: nestedResourceRoot.appendingPathComponent("content.js").path))

        // 3. 使用系统 /usr/bin/zip 打包的真实 Deflate 压缩包（含单层目录）。
        let deflatedSourceDir = root.appendingPathComponent("real-pack/deflated-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: deflatedSourceDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Deflated Zip Ext","version":"3.2.1"}"#.utf8)
            .write(to: deflatedSourceDir.appendingPathComponent("manifest.json"))
        try Data(String(repeating: "console.log('deflate');\n", count: 50).utf8)
            .write(to: deflatedSourceDir.appendingPathComponent("main.js"))

        let deflatedZIPURL = root.appendingPathComponent("deflated.zip")
        let zipProcess = Process()
        zipProcess.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProcess.currentDirectoryURL = root.appendingPathComponent("real-pack", isDirectory: true)
        zipProcess.arguments = ["-qr", deflatedZIPURL.path, "deflated-ext"]
        try zipProcess.run()
        zipProcess.waitUntilExit()
        XCTAssertEqual(zipProcess.terminationStatus, 0)

        let deflatedRecord = try workspace.importExtension(from: deflatedZIPURL)
        XCTAssertEqual(deflatedRecord.name, "Deflated Zip Ext")
        XCTAssertEqual(deflatedRecord.version, "3.2.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceDirectory(for: deflatedRecord).appendingPathComponent("main.js").path))

        // 4. 顶层存在多个同级目录且顶层无 manifest.json 时应拒绝导入。
        let ambiguousZIPData = makeStoredZIP([
            .file("dir-a/manifest.json", Data(#"{"manifest_version":3,"name":"A","version":"1.0"}"#.utf8)),
            .file("dir-b/readme.txt", Data("extra".utf8)),
        ])
        let ambiguousZIPURL = root.appendingPathComponent("ambiguous.zip")
        try ambiguousZIPData.write(to: ambiguousZIPURL)
        XCTAssertThrowsError(try workspace.importExtension(from: ambiguousZIPURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
    }

    func testRejectCRXAndXPIArchivesAndKeepLegacyNonSafariRecordsRemovable() throws {
        let root = try makeTempDirectory("extension-safari-only-import")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 即使内部包含合法 ZIP 负载，.crx 与 .xpi 跨浏览器归档也应被拒绝导入。
        let payloadZIP = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Chromium Ext","version":"1.0.0"}"#.utf8)),
        ])
        let crxURL = root.appendingPathComponent("sample.crx")
        try makeCRX3(header: Data(repeating: 0xCC, count: 16), zipPayload: payloadZIP).write(to: crxURL)
        XCTAssertThrowsError(try workspace.importExtension(from: crxURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        let xpiURL = root.appendingPathComponent("sample.xpi")
        try payloadZIP.write(to: xpiURL)
        XCTAssertThrowsError(try workspace.importExtension(from: xpiURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)

        // 2. 历史遗留的非 Safari 扩展记录（例如 sourceKind = "crx"）仍应可安全解码与卸载。
        let legacyID = UUID()
        let legacyJSON = """
        {
          "version": 1,
          "records": [
            {
              "id": "\(legacyID.uuidString)",
              "name": "Legacy CRX Extension",
              "version": "1.0.0",
              "manifestVersion": 3,
              "enabledProfileIDs": [],
              "isEnabledGlobally": false,
              "disabledProfileIDs": [],
              "sourceKind": "crx"
            }
          ]
        }
        """
        try FileManager.default.createDirectory(at: workspace.root, withIntermediateDirectories: true)
        try Data(legacyJSON.utf8).write(to: workspace.extensionsStoreURL)

        let decoded = try workspace.extensionRecords()
        XCTAssertEqual(decoded.map(\.id), [legacyID])
        try workspace.removeExtension(id: legacyID)
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)
    }

    func testRejectZipSlipAndSymlinkEscapeWithoutResiduals() throws {
        let root = try makeTempDirectory("extension-zipslip")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 含 ../evil.txt 路径穿越的恶意 zip。
        let dotDotZIP = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Evil Ext","version":"1.0"}"#.utf8)),
            .file("../evil.txt", Data("escaped".utf8)),
        ])
        let dotDotURL = root.appendingPathComponent("dotdot.zip")
        try dotDotZIP.write(to: dotDotURL)

        XCTAssertThrowsError(try workspace.importExtension(from: dotDotURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 2. 含绝对路径条目的恶意 zip。
        let absolutePathZIP = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Abs Evil","version":"1.0"}"#.utf8)),
            .file("/tmp/safarier-abs-evil.txt", Data("escaped".utf8)),
        ])
        let absoluteURL = root.appendingPathComponent("absolute.zip")
        try absolutePathZIP.write(to: absoluteURL)

        XCTAssertThrowsError(try workspace.importExtension(from: absoluteURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 3. 含逃逸目标目录符号链接的恶意 zip。
        let symlinkEscapeZIP = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Symlink Evil","version":"1.0"}"#.utf8)),
            .symlink("escape_link", target: "../../outside_secret"),
        ])
        let symlinkURL = root.appendingPathComponent("symlink.zip")
        try symlinkEscapeZIP.write(to: symlinkURL)

        XCTAssertThrowsError(try workspace.importExtension(from: symlinkURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 确认工作区内无任何残留目录、无 extensions.json、未落盘 evil.txt。
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionsDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionsStoreURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("evil.txt").path))
        XCTAssertTrue(try workspace.extensionRecords().isEmpty)

        // 4. 直接验证解压后目录树的逃逸符号链接检查。
        let extractedDir = root.appendingPathComponent("post-check", isDirectory: true)
        try FileManager.default.createDirectory(at: extractedDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: extractedDir.appendingPathComponent("bad-link").path,
            withDestinationPath: "/etc/hosts"
        )
        XCTAssertThrowsError(try ExtensionArchiveExtractor.validateExtractedTree(at: extractedDir)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
    }

    func testResolveLocalizedManifestNameFromDefaultLocaleAndFallback() throws {
        let root = try makeTempDirectory("extension-i18n")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 优先解析 default_locale 对应的 messages.json（且兼容 UTF-8 BOM 与键名大小写不敏感）。
        let zhSource = root.appendingPathComponent("zh-ext", isDirectory: true)
        let zhLocaleDir = zhSource.appendingPathComponent("_locales/zh_CN", isDirectory: true)
        try FileManager.default.createDirectory(at: zhLocaleDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_extName__","version":"1.0","default_locale":"zh_CN"}"#.utf8)
            .write(to: zhSource.appendingPathComponent("manifest.json"))
        let bom = Data([0xEF, 0xBB, 0xBF])
        try (bom + Data(#"{"extname":{"message":"隐私护盾"}}"#.utf8))
            .write(to: zhLocaleDir.appendingPathComponent("messages.json"))

        let zhRecord = try workspace.importExtension(from: zhSource)
        XCTAssertEqual(zhRecord.name, "隐私护盾")

        // 2. 未设置 default_locale 时回退到 _locales/en/messages.json。
        let enSource = root.appendingPathComponent("en-ext", isDirectory: true)
        let enLocaleDir = enSource.appendingPathComponent("_locales/en", isDirectory: true)
        try FileManager.default.createDirectory(at: enLocaleDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_appTitle__","version":"1.0"}"#.utf8)
            .write(to: enSource.appendingPathComponent("manifest.json"))
        try Data(#"{"appTitle":{"message":"English Fallback Name"}}"#.utf8)
            .write(to: enLocaleDir.appendingPathComponent("messages.json"))

        let enRecord = try workspace.importExtension(from: enSource)
        XCTAssertEqual(enRecord.name, "English Fallback Name")

        // 3. 解析不到对应键时保留原始占位符。
        let rawSource = root.appendingPathComponent("raw-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: rawSource, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_missingKey__","version":"1.0"}"#.utf8)
            .write(to: rawSource.appendingPathComponent("manifest.json"))

        let rawRecord = try workspace.importExtension(from: rawSource)
        XCTAssertEqual(rawRecord.name, "__MSG_missingKey__")
    }

    func testRemoveExtensionByIDQueryMatchingAndProfileCleanup() throws {
        let root = try makeTempDirectory("extension-helpers")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 无任何扩展时清理环境残留，不应凭空创建 extensions.json。
        let unusedProfile = UUID()
        workspace.removeRunnerArtifacts(for: unusedProfile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionsStoreURL.path))

        // 导入两个扩展。
        let extAURL = root.appendingPathComponent("ext-a", isDirectory: true)
        let extBURL = root.appendingPathComponent("ext-b", isDirectory: true)
        try FileManager.default.createDirectory(at: extAURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extBURL, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Alpha Blocker","version":"1.0"}"#.utf8)
            .write(to: extAURL.appendingPathComponent("manifest.json"))
        try Data(#"{"manifest_version":3,"name":"Beta Helper","version":"2.0"}"#.utf8)
            .write(to: extBURL.appendingPathComponent("manifest.json"))

        let extA = try workspace.importExtension(from: extAURL)
        let extB = try workspace.importExtension(from: extBURL)

        // 按 UUID（含小写）与名称（大小写不敏感）匹配查询。
        XCTAssertEqual(try workspace.extensionRecord(matching: extA.id.uuidString)?.id, extA.id)
        XCTAssertEqual(try workspace.extensionRecord(matching: extA.id.uuidString.lowercased())?.id, extA.id)
        XCTAssertEqual(try workspace.extensionRecord(matching: "  alpha blocker  ")?.id, extA.id)
        XCTAssertNil(try workspace.extensionRecord(matching: ""))
        XCTAssertNil(try workspace.extensionRecord(matching: "NonExistent"))

        // 为两个环境启用扩展，然后删除 profileA 的残留产物，验证仅移除 profileA 的引用。
        let profileA = UUID()
        let profileB = UUID()
        try workspace.enableExtension(extA.id, for: profileA)
        try workspace.enableExtension(extA.id, for: profileB)
        try workspace.enableExtension(extB.id, for: profileA)

        workspace.removeRunnerArtifacts(for: profileA)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileA).isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileB).map(\.id), [extA.id])

        // 按 UUID 卸载扩展并校验资源目录已删除。
        let removed = try workspace.removeExtension(id: extA.id)
        XCTAssertEqual(removed.id, extA.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionResourceURL(for: extA.id).path))
        XCTAssertEqual(try workspace.extensionRecords().map(\.id), [extB.id])

        // 卸载不存在的 UUID 应抛出 extensionNotFound。
        let missingID = UUID()
        XCTAssertThrowsError(try workspace.removeExtension(id: missingID)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionNotFound(missingID))
        }
    }

    // MARK: - 测试构造辅助工具

    private func makeTempDirectory(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private struct ZIPEntrySpec {
        let name: String
        let content: Data
        let isSymlink: Bool

        static func file(_ name: String, _ content: Data) -> ZIPEntrySpec {
            ZIPEntrySpec(name: name, content: content, isSymlink: false)
        }

        static func symlink(_ name: String, target: String) -> ZIPEntrySpec {
            ZIPEntrySpec(name: name, content: Data(target.utf8), isSymlink: true)
        }
    }

    /// 构造标准无压缩（Store）ZIP 字节流，便于精确生成合法与恶意（路径穿越、符号链接）测试包。
    private func makeStoredZIP(_ entries: [ZIPEntrySpec]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let content = entry.content
            let crc = crc32(content)
            let localOffset = UInt32(archive.count)
            let size = UInt32(content.count)

            // 本地文件头（Local File Header）
            archive.append(uint32LE(0x04034b50))
            archive.append(uint16LE(20)) // version needed
            archive.append(uint16LE(0))  // flags
            archive.append(uint16LE(0))  // compression method: stored
            archive.append(uint16LE(0))  // mod time
            archive.append(uint16LE(0))  // mod date
            archive.append(uint32LE(crc))
            archive.append(uint32LE(size))
            archive.append(uint32LE(size))
            archive.append(uint16LE(UInt16(nameData.count)))
            archive.append(uint16LE(0))  // extra length
            archive.append(nameData)
            archive.append(content)

            // 中央目录文件头（Central Directory File Header）
            let versionMadeBy: UInt16 = (3 << 8) | 20 // Unix
            let unixMode: UInt32 = entry.isSymlink ? 0o120777 : 0o100644
            let externalAttrs: UInt32 = unixMode << 16

            centralDirectory.append(uint32LE(0x02014b50))
            centralDirectory.append(uint16LE(versionMadeBy))
            centralDirectory.append(uint16LE(20)) // version needed
            centralDirectory.append(uint16LE(0))  // flags
            centralDirectory.append(uint16LE(0))  // compression method: stored
            centralDirectory.append(uint16LE(0))  // mod time
            centralDirectory.append(uint16LE(0))  // mod date
            centralDirectory.append(uint32LE(crc))
            centralDirectory.append(uint32LE(size))
            centralDirectory.append(uint32LE(size))
            centralDirectory.append(uint16LE(UInt16(nameData.count)))
            centralDirectory.append(uint16LE(0))  // extra length
            centralDirectory.append(uint16LE(0))  // comment length
            centralDirectory.append(uint16LE(0))  // disk number
            centralDirectory.append(uint16LE(0))  // internal attrs
            centralDirectory.append(uint32LE(externalAttrs))
            centralDirectory.append(uint32LE(localOffset))
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // 中央目录结束记录（EOCD）
        archive.append(uint32LE(0x06054b50))
        archive.append(uint16LE(0)) // disk number
        archive.append(uint16LE(0)) // start disk
        archive.append(uint16LE(UInt16(entries.count)))
        archive.append(uint16LE(UInt16(entries.count)))
        archive.append(uint32LE(cdSize))
        archive.append(uint32LE(cdOffset))
        archive.append(uint16LE(0)) // comment length
        return archive
    }

    private func makeCRX2(publicKey: Data, signature: Data, zipPayload: Data) -> Data {
        var data = Data("Cr24".utf8)
        data.append(uint32LE(2))
        data.append(uint32LE(UInt32(publicKey.count)))
        data.append(uint32LE(UInt32(signature.count)))
        data.append(publicKey)
        data.append(signature)
        data.append(zipPayload)
        return data
    }

    private func makeCRX3(header: Data, zipPayload: Data) -> Data {
        var data = Data("Cr24".utf8)
        data.append(uint32LE(3))
        data.append(uint32LE(UInt32(header.count)))
        data.append(header)
        data.append(zipPayload)
        return data
    }

    private func uint16LE(_ value: UInt16) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }

    private func uint32LE(_ value: UInt32) -> Data {
        Data([
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF),
        ])
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB88320 & mask)
            }
        }
        return ~crc
    }

    func testRejectWhitespaceOnlyVersionAndDefaultLocaleTraversal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("extension-sec-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 纯空白 version 必须被拒绝
        let blankVersionDir = root.appendingPathComponent("blank-version", isDirectory: true)
        try FileManager.default.createDirectory(at: blankVersionDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Blank Version","version":"   \t\n "}"#.utf8)
            .write(to: blankVersionDir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importExtension(from: blankVersionDir)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 2. default_locale 含路径穿越字符绝不能读取 _locales 之外的 messages.json
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        try Data(#"{"appName":{"message":"LEAKED_OUTSIDE"}}"#.utf8)
            .write(to: outsideDir.appendingPathComponent("messages.json"))

        let extDir = root.appendingPathComponent("nested/ext", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir.appendingPathComponent("_locales", isDirectory: true), withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"__MSG_appName__","version":" 1.2.3 ","default_locale":"../../../outside"}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))

        let imported = try workspace.importExtension(from: extDir)
        XCTAssertEqual(imported.name, "__MSG_appName__", "恶意 default_locale 不应越出 _locales 目录读取外部文件")
        XCTAssertEqual(imported.version, "1.2.3", "version 应自动去除首尾空白")
    }

    func testDecodeLegacyExtensionsJSONWithoutGlobalFields() throws {
        let root = try makeTempDirectory("extension-legacy-json")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeRoot = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        let workspace = SafarierWorkspace(root: storeRoot)

        let extAID = UUID()
        let extBID = UUID()
        let profileA = UUID()
        let profileB = UUID()

        // 模拟升级前的旧版 extensions.json（含 JSONDocumentStore 顶层封装）：无 isEnabledGlobally 与 disabledProfileIDs 字段（含一条连 enabledProfileIDs 也缺省的记录）。
        let legacyJSON = """
        {
          "version": 1,
          "records": [
            {
              "id": "\(extAID.uuidString)",
              "name": "Legacy Blocker",
              "version": "1.0.0",
              "manifestVersion": 3,
              "enabledProfileIDs": ["\(profileA.uuidString)"]
            },
            {
              "id": "\(extBID.uuidString)",
              "name": "Legacy Minimal",
              "version": "2.0.0",
              "manifestVersion": 2
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: workspace.extensionsStoreURL)

        let records = try workspace.extensionRecords()
        XCTAssertEqual(records.count, 2)

        let extA = try XCTUnwrap(records.first { $0.id == extAID })
        XCTAssertFalse(extA.isEnabledGlobally)
        XCTAssertTrue(extA.disabledProfileIDs.isEmpty)
        XCTAssertEqual(extA.enabledProfileIDs, [profileA])
        XCTAssertTrue(extA.isEnabled(for: profileA))
        XCTAssertFalse(extA.isEnabled(for: profileB))
        XCTAssertEqual(extA.scopeState(for: profileA), .profileEnabled)
        XCTAssertEqual(extA.scopeState(for: profileB), .disabled)

        let extB = try XCTUnwrap(records.first { $0.id == extBID })
        XCTAssertFalse(extB.isEnabledGlobally)
        XCTAssertTrue(extB.disabledProfileIDs.isEmpty)
        XCTAssertTrue(extB.enabledProfileIDs.isEmpty)
        XCTAssertFalse(extB.isEnabled(for: profileA))
        XCTAssertEqual(extB.scopeState(for: profileA), .disabled)
    }

    func testGlobalExtensionScopeOverridesAndProfileCleanup() throws {
        let root = try makeTempDirectory("extension-global-scope")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let extGlobalDir = root.appendingPathComponent("ext-global", isDirectory: true)
        let extLocalDir = root.appendingPathComponent("ext-local", isDirectory: true)
        try FileManager.default.createDirectory(at: extGlobalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: extLocalDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Global Shield","version":"1.0"}"#.utf8)
            .write(to: extGlobalDir.appendingPathComponent("manifest.json"))
        try Data(#"{"manifest_version":3,"name":"Local Helper","version":"1.0"}"#.utf8)
            .write(to: extLocalDir.appendingPathComponent("manifest.json"))

        let extGlobal = try workspace.importExtension(from: extGlobalDir)
        let extLocal = try workspace.importExtension(from: extLocalDir)

        let profileA = UUID()
        let profileB = UUID()
        let profileC = UUID()

        // 1. 初始状态为非全局、全禁用；非全局扩展支持按单环境独立启用。
        XCTAssertFalse(extGlobal.isEnabledGlobally)
        XCTAssertTrue(extGlobal.disabledProfileIDs.isEmpty)
        try workspace.enableExtension(extLocal.id, for: profileA)
        try workspace.enableExtension(extGlobal.id, for: profileC)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileA).map(\.id), [extLocal.id])
        XCTAssertTrue(try workspace.enabledExtensions(for: profileB).isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileC).map(\.id), [extGlobal.id])

        // 2. 开启全局启用后，所有环境（含新建环境 B）均自动继承生效。
        try workspace.setGlobalExtension(extGlobal.id, enabled: true)
        let afterGlobalOn = try XCTUnwrap(workspace.extensionRecords().first { $0.id == extGlobal.id })
        XCTAssertTrue(afterGlobalOn.isEnabledGlobally)
        XCTAssertEqual(afterGlobalOn.scopeState(for: profileA), .globalInherited)
        XCTAssertEqual(afterGlobalOn.scopeState(for: profileB), .globalInherited)
        XCTAssertEqual(afterGlobalOn.scopeState(for: profileC), .globalInherited)
        XCTAssertEqual(Set(try workspace.enabledExtensions(for: profileA).map(\.id)), [extGlobal.id, extLocal.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: profileB).map(\.id), [extGlobal.id])

        // 3. 在环境 A 单独禁用全局扩展，仅影响环境 A，环境 B 与 C 保持继承启用。
        try workspace.disableExtension(extGlobal.id, for: profileA)
        let afterDisableA = try XCTUnwrap(workspace.extensionRecords().first { $0.id == extGlobal.id })
        XCTAssertEqual(afterDisableA.disabledProfileIDs, [profileA])
        XCTAssertFalse(afterDisableA.isEnabled(for: profileA))
        XCTAssertEqual(afterDisableA.scopeState(for: profileA), .globalDisabledForProfile)
        XCTAssertTrue(afterDisableA.isEnabled(for: profileB))
        XCTAssertEqual(afterDisableA.scopeState(for: profileB), .globalInherited)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileA).map(\.id), [extLocal.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: profileB).map(\.id), [extGlobal.id])

        // 4. 在环境 A 重新开启全局扩展，应移出 disabledProfileIDs 并恢复继承全局。
        try workspace.enableExtension(extGlobal.id, for: profileA)
        let afterRestoreA = try XCTUnwrap(workspace.extensionRecords().first { $0.id == extGlobal.id })
        XCTAssertTrue(afterRestoreA.disabledProfileIDs.isEmpty)
        XCTAssertTrue(afterRestoreA.isEnabled(for: profileA))
        XCTAssertEqual(afterRestoreA.scopeState(for: profileA), .globalInherited)

        // 5. 同时将环境 A 与 B 加入禁用覆盖集，删除环境 A 产物时应同步清理 enabledProfileIDs 与 disabledProfileIDs。
        try workspace.disableExtension(extGlobal.id, for: profileA)
        try workspace.disableExtension(extGlobal.id, for: profileB)
        workspace.removeRunnerArtifacts(for: profileA)

        let afterCleanupA = try workspace.extensionRecords()
        let cleanedGlobal = try XCTUnwrap(afterCleanupA.first { $0.id == extGlobal.id })
        let cleanedLocal = try XCTUnwrap(afterCleanupA.first { $0.id == extLocal.id })
        XCTAssertEqual(cleanedGlobal.disabledProfileIDs, [profileB])
        XCTAssertFalse(cleanedGlobal.disabledProfileIDs.contains(profileA))
        XCTAssertTrue(cleanedLocal.enabledProfileIDs.isEmpty)

        // 6. 关闭全局启用时强制清空 disabledProfileIDs，退回按单环境 enabledProfileIDs 生效。
        try workspace.setGlobalExtension(extGlobal.id, enabled: false)
        let afterGlobalOff = try XCTUnwrap(workspace.extensionRecords().first { $0.id == extGlobal.id })
        XCTAssertFalse(afterGlobalOff.isEnabledGlobally)
        XCTAssertTrue(afterGlobalOff.disabledProfileIDs.isEmpty, "关闭全局启用后必须清空所有单环境禁用覆盖记录")
        XCTAssertEqual(afterGlobalOff.enabledProfileIDs, [profileC])
        XCTAssertEqual(afterGlobalOff.scopeState(for: profileB), .disabled)
        XCTAssertEqual(afterGlobalOff.scopeState(for: profileC), .profileEnabled)
        XCTAssertTrue(try workspace.enabledExtensions(for: profileB).isEmpty)
        XCTAssertEqual(try workspace.enabledExtensions(for: profileC).map(\.id), [extGlobal.id])

        // 7. 对不存在的扩展切换全局状态应抛出 extensionNotFound。
        let missingID = UUID()
        XCTAssertThrowsError(try workspace.setGlobalExtension(missingID, enabled: true)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionNotFound(missingID))
        }
    }

    func testImportAppBundleAndRejectPlainAppWithoutResiduals() throws {
        let root = try makeTempDirectory("extension-app-bundle")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 导入含 Contents/PlugIns/Demo.appex/Contents/Resources/manifest.json 的标准 .app。
        let demoAppURL = root.appendingPathComponent("SafariTool.app", isDirectory: true)
        let demoResources = demoAppURL.appendingPathComponent("Contents/PlugIns/Demo.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: demoResources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Safari Tool Ext","version":"1.4.2"}"#.utf8)
            .write(to: demoResources.appendingPathComponent("manifest.json"))
        try Data("console.log('safari-app');".utf8)
            .write(to: demoResources.appendingPathComponent("content.js"))

        let demoRecord = try workspace.importExtension(from: demoAppURL)
        XCTAssertEqual(demoRecord.name, "Safari Tool Ext")
        XCTAssertEqual(demoRecord.version, "1.4.2")
        XCTAssertEqual(demoRecord.manifestVersion, 3)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: workspace.extensionResourceDirectory(for: demoRecord).appendingPathComponent("content.js").path
            )
        )

        // 2. 包含多个 .appex 时应跳过非 Web 扩展插件并按文件名稳定字典序选择首个有效扩展包。
        let multiAppURL = root.appendingPathComponent("MultiPlugin.app", isDirectory: true)
        let widgetResources = multiAppURL.appendingPathComponent("Contents/PlugIns/00Widget.appex/Contents/Resources", isDirectory: true)
        let betaResources = multiAppURL.appendingPathComponent("Contents/PlugIns/BetaWeb.appex/Contents/Resources", isDirectory: true)
        let gammaResources = multiAppURL.appendingPathComponent("Contents/PlugIns/GammaWeb.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: widgetResources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaResources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gammaResources, withIntermediateDirectories: true)
        try Data("not a web extension".utf8).write(to: widgetResources.appendingPathComponent("Info.plist"))
        try Data(#"{"manifest_version":3,"name":"Beta Selected","version":"2.0.0"}"#.utf8)
            .write(to: betaResources.appendingPathComponent("manifest.json"))
        try Data(#"{"manifest_version":3,"name":"Gamma Later","version":"3.0.0"}"#.utf8)
            .write(to: gammaResources.appendingPathComponent("manifest.json"))

        let multiRecord = try workspace.importExtension(from: multiAppURL)
        XCTAssertEqual(multiRecord.name, "Beta Selected")
        XCTAssertEqual(multiRecord.version, "2.0.0")

        // 3. 拒绝不含 Web 扩展的普通 .app（无 PlugIns 或仅含非 Web 扩展 appex），且工作区不留残留文件。
        let cleanWorkspace = SafarierWorkspace(root: root.appendingPathComponent("clean-store", isDirectory: true))
        let plainAppURL = root.appendingPathComponent("PlainApp.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: plainAppURL.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertThrowsError(try cleanWorkspace.importExtension(from: plainAppURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        let noManifestAppURL = root.appendingPathComponent("NoManifestPlugin.app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: noManifestAppURL.appendingPathComponent("Contents/PlugIns/Share.appex/Contents/Resources", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertThrowsError(try cleanWorkspace.importExtension(from: noManifestAppURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 4. 拒绝 .app 中通过符号链接逃逸到应用包外部的恶意 .appex。
        let outsideResources = root.appendingPathComponent("outside-ext/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: outsideResources, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Escaped Ext","version":"1.0"}"#.utf8)
            .write(to: outsideResources.appendingPathComponent("manifest.json"))
        let symlinkAppURL = root.appendingPathComponent("SymlinkEvil.app", isDirectory: true)
        let symlinkPlugIns = symlinkAppURL.appendingPathComponent("Contents/PlugIns", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkPlugIns, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: symlinkPlugIns.appendingPathComponent("Evil.appex").path,
            withDestinationPath: root.appendingPathComponent("outside-ext").path
        )
        XCTAssertThrowsError(try cleanWorkspace.importExtension(from: symlinkAppURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 5. 拒绝包含普通 .app（无 Web 扩展）的 .zip 归档，并确认不残留临时解压目录。
        let tempDir = FileManager.default.temporaryDirectory
        let stagingBefore = Set(
            ((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? [])
                .filter { $0.hasPrefix("safarier-extension-import-") }
        )
        let plainAppZIP = makeStoredZIP([
            .file("Plain.app/Contents/Info.plist", Data("<plist/>".utf8)),
        ])
        let plainAppZIPURL = root.appendingPathComponent("plain-app.zip")
        try plainAppZIP.write(to: plainAppZIPURL)
        XCTAssertThrowsError(try cleanWorkspace.importExtension(from: plainAppZIPURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
        let stagingAfter = Set(
            ((try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? [])
                .filter { $0.hasPrefix("safarier-extension-import-") }
        )
        XCTAssertEqual(stagingAfter.subtracting(stagingBefore), [], "失败的 .app 归档导入不应遗留临时解压目录")

        // 确认 cleanWorkspace 无任何目录或元数据残留。
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanWorkspace.extensionsDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanWorkspace.extensionsStoreURL.path))
        XCTAssertTrue(try cleanWorkspace.extensionRecords().isEmpty)

        // 7. .app 内部 Resources 含逃逸符号链接必须被拒绝
        let escapingInnerApp = root.appendingPathComponent("InnerEscape.app", isDirectory: true)
        let innerRes = escapingInnerApp.appendingPathComponent("Contents/PlugIns/Ext.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: innerRes, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Inner Escape","version":"1.0"}"#.utf8)
            .write(to: innerRes.appendingPathComponent("manifest.json"))
        let outsideSecret = root.appendingPathComponent("outside-secret.txt")
        try Data("secret".utf8).write(to: outsideSecret)
        try FileManager.default.createSymbolicLink(at: innerRes.appendingPathComponent("leak.txt"), withDestinationURL: outsideSecret)
        XCTAssertThrowsError(try cleanWorkspace.importExtension(from: escapingInnerApp)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 8. .app 内靠前 .appex 含非 WebExtension manifest.json 时跳过并选中后续合法 .appex
        let mixedApp = root.appendingPathComponent("MixedManifest.app", isDirectory: true)
        let badRes = mixedApp.appendingPathComponent("Contents/PlugIns/01-NotWeb.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: badRes, withIntermediateDirectories: true)
        try Data(#"{"schema":"non-extension-config"}"#.utf8).write(to: badRes.appendingPathComponent("manifest.json"))
        let goodRes = mixedApp.appendingPathComponent("Contents/PlugIns/02-RealWeb.appex/Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: goodRes, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Real Nested Web","version":"2.1.0"}"#.utf8)
            .write(to: goodRes.appendingPathComponent("manifest.json"))
        let mixedImported = try cleanWorkspace.importExtension(from: mixedApp)
        XCTAssertEqual(mixedImported.name, "Real Nested Web")
        XCTAssertEqual(mixedImported.version, "2.1.0")
    }

    func testSecurityGapsUnpackedSymlinkZIPHeaderMismatchAndZIP64Symlink() throws {
        let root = try makeTempDirectory("extension-security-gaps")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 普通解包目录导入必须拦截逃逸符号链接
        let unpackedDir = root.appendingPathComponent("unpacked-evil", isDirectory: true)
        try FileManager.default.createDirectory(at: unpackedDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Unpacked Evil","version":"1.0"}"#.utf8)
            .write(to: unpackedDir.appendingPathComponent("manifest.json"))
        let outsideSecret = root.appendingPathComponent("secret.txt")
        try Data("secret".utf8).write(to: outsideSecret)
        try FileManager.default.createSymbolicLink(at: unpackedDir.appendingPathComponent("escape.txt"), withDestinationURL: outsideSecret)
        XCTAssertThrowsError(try workspace.importExtension(from: unpackedDir)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 2. ZIP 本地文件头文件名与中央目录文件名不一致必须被拒绝
        let mismatchedZIP = makeMismatchedHeaderZIP(
            localName: "other.js",
            centralName: "manifest.json",
            content: Data(#"{"manifest_version":3,"name":"Mismatch","version":"1.0"}"#.utf8)
        )
        let mismatchURL = root.appendingPathComponent("mismatch.zip")
        try mismatchedZIP.write(to: mismatchURL)
        XCTAssertThrowsError(try workspace.importExtension(from: mismatchURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 3. ZIP64 回退路径（zipinfo）必须拒绝包含符号链接的归档，同时放行普通归档
        let symlinkSrc = root.appendingPathComponent("zip64-symlink-src", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkSrc, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Symlink64","version":"1.0"}"#.utf8)
            .write(to: symlinkSrc.appendingPathComponent("manifest.json"))
        try FileManager.default.createSymbolicLink(atPath: symlinkSrc.appendingPathComponent("link").path, withDestinationPath: "manifest.json")

        let symlinkZipURL = root.appendingPathComponent("zip64-symlink.zip")
        let zipProc = Process()
        zipProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zipProc.currentDirectoryURL = symlinkSrc
        zipProc.arguments = ["-qy", symlinkZipURL.path, "manifest.json", "link"]
        try zipProc.run()
        zipProc.waitUntilExit()
        XCTAssertEqual(zipProc.terminationStatus, 0)
        XCTAssertThrowsError(try ExtensionArchiveExtractor.validateArchiveEntriesWithZipInfo(symlinkZipURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        let cleanZipURL = root.appendingPathComponent("zip64-clean.zip")
        try makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Clean64","version":"1.0"}"#.utf8)),
        ]).write(to: cleanZipURL)
        XCTAssertNoThrow(try ExtensionArchiveExtractor.validateArchiveEntriesWithZipInfo(cleanZipURL))
    }

    func testImportOrUpgradeInPlacePreservesScopesAndRejectsSameOrDowngrade() throws {
        let root = try makeTempDirectory("extension-upgrade")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 安装 v1.0（携带 logicalID）
        let v1Dir = root.appendingPathComponent("ext-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"My Shield","version":"1.0"}"#.utf8)
            .write(to: v1Dir.appendingPathComponent("manifest.json"))
        try Data("v1-only".utf8).write(to: v1Dir.appendingPathComponent("old.js"))

        let installResult = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(installResult.action, .installed)
        let originalID = installResult.record.id
        XCTAssertEqual(installResult.record.logicalID, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")

        // 配置单环境与全局禁用覆盖，验证升级后完整保留
        let profileA = UUID()
        let profileB = UUID()
        try workspace.enableExtension(originalID, for: profileA)
        try workspace.setGlobalExtension(originalID, enabled: true)
        try workspace.disableExtension(originalID, for: profileB)

        // 同版本（1.0.0 == 1.0）应抛 extensionAlreadyInstalled
        let v100Dir = root.appendingPathComponent("ext-v100", isDirectory: true)
        try FileManager.default.createDirectory(at: v100Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"My Shield","version":"1.0.0"}"#.utf8)
            .write(to: v100Dir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importOrUpgradeExtension(from: v100Dir, logicalID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionAlreadyInstalled("My Shield"))
        }

        // 低版本（1.0-beta < 1.0）应抛 extensionDowngradeNotAllowed
        let vBetaDir = root.appendingPathComponent("ext-vbeta", isDirectory: true)
        try FileManager.default.createDirectory(at: vBetaDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":2,"name":"My Shield","version":"1.0-beta"}"#.utf8)
            .write(to: vBetaDir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try workspace.importOrUpgradeExtension(from: vBetaDir, logicalID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")) { error in
            XCTAssertEqual(
                error as? WorkspaceError,
                .extensionDowngradeNotAllowed(name: "My Shield", installedVersion: "1.0", candidateVersion: "1.0-beta")
            )
        }

        // 高版本（v2.0.0，即使改了名称，仍按 logicalID 原地升级）
        let v2Dir = root.appendingPathComponent("ext-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"My Shield Pro","version":"v2.0.0"}"#.utf8)
            .write(to: v2Dir.appendingPathComponent("manifest.json"))
        try Data("v2-script".utf8).write(to: v2Dir.appendingPathComponent("new.js"))

        let upgradeResult = try workspace.importOrUpgradeExtension(from: v2Dir, logicalID: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
        XCTAssertEqual(upgradeResult.action, .upgraded(previousVersion: "1.0"))
        XCTAssertEqual(upgradeResult.record.id, originalID)
        XCTAssertEqual(upgradeResult.record.name, "My Shield Pro")
        XCTAssertEqual(upgradeResult.record.version, "v2.0.0")
        XCTAssertEqual(upgradeResult.record.manifestVersion, 3)
        XCTAssertEqual(upgradeResult.record.enabledProfileIDs, [profileA])
        XCTAssertTrue(upgradeResult.record.isEnabledGlobally)
        XCTAssertEqual(upgradeResult.record.disabledProfileIDs, [profileB])

        let extDir = workspace.extensionResourceDirectory(for: upgradeResult.record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: extDir.appendingPathComponent("new.js").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: extDir.appendingPathComponent("old.js").path))
        // 原地升级写入新的 revision 目录，并安全保留上一版目录以免影响运行中的 Runner
        XCTAssertNotEqual(upgradeResult.record.revision, installResult.record.revision)
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceDirectory(for: installResult.record).appendingPathComponent("old.js").path))
        XCTAssertEqual(try workspace.extensionRecords().count, 1)

        // 再用无 logicalID 的更高版本按大小写不敏感名称原地升级，应保留原 logicalID
        let v21Dir = root.appendingPathComponent("ext-v21", isDirectory: true)
        try FileManager.default.createDirectory(at: v21Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"my shield pro","version":"2.1.0"}"#.utf8)
            .write(to: v21Dir.appendingPathComponent("manifest.json"))
        let nameUpgrade = try workspace.importOrUpgradeExtension(from: v21Dir)
        XCTAssertEqual(nameUpgrade.action, .upgraded(previousVersion: "v2.0.0"))
        XCTAssertEqual(nameUpgrade.record.id, originalID)
        XCTAssertEqual(nameUpgrade.record.logicalID, "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
    }

    func testLookupExtensionAmbiguousRemovalAndSyncNotification() throws {
        let root = try makeTempDirectory("extension-lookup")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeRoot = root.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeRoot, withIntermediateDirectories: true)
        let workspace = SafarierWorkspace(root: storeRoot)

        // 构造两条仅大小写不同的重名扩展，验证精确名优先与大小写不敏感歧义检测
        let rec1 = SafarierExtensionRecord(name: "Reader", version: "1.0", manifestVersion: 3)
        let rec2 = SafarierExtensionRecord(name: "reader", version: "2.0", manifestVersion: 3)
        try JSONDocumentStore<SafarierExtensionRecord>(fileURL: workspace.extensionsStoreURL).save([rec1, rec2])

        XCTAssertEqual(try workspace.lookupExtension(matching: rec1.id.uuidString), .exact(rec1))
        XCTAssertEqual(try workspace.lookupExtension(matching: "Reader"), .exact(rec1))
        XCTAssertEqual(try workspace.lookupExtension(matching: "READER"), .ambiguous([rec1, rec2]))
        XCTAssertEqual(try workspace.lookupExtension(matching: "Missing"), .notFound)

        XCTAssertThrowsError(try workspace.removeExtension(name: "READER")) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionAmbiguousName("READER"))
        }
        XCTAssertEqual(try workspace.extensionRecords().count, 2)

        // 精确大小写匹配唯一时允许卸载
        let removed = try workspace.removeExtension(name: "Reader")
        XCTAssertEqual(removed.id, rec1.id)
        XCTAssertEqual(try workspace.extensionRecords().map(\.id), [rec2.id])

        // 验证 ExtensionsSyncNotification 作用域规范化（解析符号链接）
        let symlinkRoot = root.appendingPathComponent("store-link")
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: storeRoot)
        XCTAssertEqual(
            ExtensionsSyncNotification.workspaceScope(for: symlinkRoot),
            ExtensionsSyncNotification.workspaceScope(for: storeRoot)
        )
        XCTAssertNotEqual(ExtensionsSyncNotification.notificationName, ProfilesSyncNotification.notificationName)
    }

    /// 构造中央目录与本地文件头文件名不一致的畸形 ZIP，用于回归验证头部一致性检查。
    private func makeMismatchedHeaderZIP(localName: String, centralName: String, content: Data) -> Data {
        let localNameData = Data(localName.utf8)
        let centralNameData = Data(centralName.utf8)
        let crc = crc32(content)
        let size = UInt32(content.count)

        var archive = Data()
        archive.append(uint32LE(0x04034b50))
        archive.append(uint16LE(20))
        archive.append(uint16LE(0))
        archive.append(uint16LE(0))
        archive.append(uint16LE(0))
        archive.append(uint16LE(0))
        archive.append(uint32LE(crc))
        archive.append(uint32LE(size))
        archive.append(uint32LE(size))
        archive.append(uint16LE(UInt16(localNameData.count)))
        archive.append(uint16LE(0))
        archive.append(localNameData)
        archive.append(content)

        let cdOffset = UInt32(archive.count)
        var cd = Data()
        cd.append(uint32LE(0x02014b50))
        cd.append(uint16LE((3 << 8) | 20))
        cd.append(uint16LE(20))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint32LE(crc))
        cd.append(uint32LE(size))
        cd.append(uint32LE(size))
        cd.append(uint16LE(UInt16(centralNameData.count)))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint16LE(0))
        cd.append(uint32LE(0o100644 << 16))
        cd.append(uint32LE(0))
        cd.append(centralNameData)

        let cdSize = UInt32(cd.count)
        archive.append(cd)
        archive.append(uint32LE(0x06054b50))
        archive.append(uint16LE(0))
        archive.append(uint16LE(0))
        archive.append(uint16LE(1))
        archive.append(uint16LE(1))
        archive.append(uint32LE(cdSize))
        archive.append(uint32LE(cdOffset))
        archive.append(uint16LE(0))
        return archive
    }

    func testDistinctLogicalIDsWithSameNameDoNotOverwriteAndCaseInsensitiveLogicalIDUpgrades() throws {
        let root = try makeTempDirectory("ws-logical-id")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("workspace", isDirectory: true))

        let extA1 = root.appendingPathComponent("extA1", isDirectory: true)
        try FileManager.default.createDirectory(at: extA1, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Shared Name","version":"1.0.0"}"#.utf8)
            .write(to: extA1.appendingPathComponent("manifest.json"))

        let extB2 = root.appendingPathComponent("extB2", isDirectory: true)
        try FileManager.default.createDirectory(at: extB2, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Shared Name","version":"2.0.0"}"#.utf8)
            .write(to: extB2.appendingPathComponent("manifest.json"))

        let extA3 = root.appendingPathComponent("extA3", isDirectory: true)
        try FileManager.default.createDirectory(at: extA3, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Shared Name","version":"3.0.0"}"#.utf8)
            .write(to: extA3.appendingPathComponent("manifest.json"))

        let first = try workspace.importOrUpgradeExtension(from: extA1, logicalID: "com.Vendor.ExtA")
        XCTAssertEqual(first.action, .installed)

        // 不同 logicalID 即使同名也不得覆盖第一款扩展
        let second = try workspace.importOrUpgradeExtension(from: extB2, logicalID: "com.Vendor.ExtB")
        XCTAssertEqual(second.action, .installed)
        XCTAssertNotEqual(first.record.id, second.record.id)
        XCTAssertEqual(try workspace.extensionRecords().count, 2)

        // 大小写不同的同一 logicalID 应正确命中第一款并原地升级保留原 UUID
        let upgraded = try workspace.importOrUpgradeExtension(from: extA3, logicalID: "COM.VENDOR.EXTA")
        XCTAssertEqual(upgraded.action, .upgraded(previousVersion: "1.0.0"))
        XCTAssertEqual(upgraded.record.id, first.record.id)
        XCTAssertEqual(upgraded.record.version, "3.0.0")
        XCTAssertEqual(try workspace.extensionRecords().count, 2)
    }

    func testZIPArchiveTopLevelDocsDarwinSymlinkZipBombAndSubprocessTimeout() throws {
        let root = try makeTempDirectory("extension-archive-hardening")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 1. 支持 Safari .zip 归档，并允许顶层常见说明文件（README/LICENSE/CHANGELOG）与唯一扩展目录共存
        let zipData = makeStoredZIP([
            .file("README.md", Data("# Extension Readme".utf8)),
            .file("LICENSE", Data("MIT".utf8)),
            .file("CHANGELOG.md", Data("## 1.0.0".utf8)),
            .file("safari-ext/manifest.json", Data(#"{"manifest_version":3,"name":"Safari ZIP Ext","version":"1.2.0","description":"ZIP desc"}"#.utf8)),
            .file("safari-ext/bg.js", Data("console.log('zip');".utf8)),
        ])
        let zipURL = root.appendingPathComponent("sample.zip")
        try zipData.write(to: zipURL)

        let zipRecord = try workspace.importExtension(from: zipURL)
        XCTAssertEqual(zipRecord.name, "Safari ZIP Ext")
        XCTAssertEqual(zipRecord.sourceKind, "zip")
        XCTAssertEqual(zipRecord.descriptionText, "ZIP desc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.extensionResourceDirectory(for: zipRecord).appendingPathComponent("bg.js").path))

        // 2. macOS / Darwin (hostOS == 19) 的逃逸符号链接同样必须被拦截
        let darwinSymlinkZIP = makeStoredZIPWithHostOS([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Darwin Symlink","version":"1.0"}"#.utf8)),
            .symlink("bad_link", target: "../../etc/passwd"),
        ], hostOS: 19)
        let darwinSymlinkURL = root.appendingPathComponent("darwin-symlink.zip")
        try darwinSymlinkZIP.write(to: darwinSymlinkURL)
        XCTAssertThrowsError(try workspace.importExtension(from: darwinSymlinkURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 3. 防 Zip Bomb：条目数超限、解压体积超限与异常高压缩比必须被拦截
        let normalZIP = makeStoredZIP([
            .file("manifest.json", Data(#"{"manifest_version":3,"name":"Normal","version":"1.0"}"#.utf8)),
            .file("a.js", Data(repeating: 0x41, count: 1024)),
        ])
        let normalZIPURL = root.appendingPathComponent("normal.zip")
        try normalZIP.write(to: normalZIPURL)
        XCTAssertThrowsError(try ExtensionArchiveExtractor.validateZIPArchiveSafety(normalZIP, archiveURL: normalZIPURL, maxEntryCount: 1)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
        XCTAssertThrowsError(try ExtensionArchiveExtractor.validateZIPArchiveSafety(normalZIP, archiveURL: normalZIPURL, maxUncompressedBytes: 512)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 构造真实 Deflate 高压缩比 Zip Bomb（2MB 全零压缩到 ~2KB，压缩比 ~1000x > 100x）
        let bombSrcDir = root.appendingPathComponent("bomb-src", isDirectory: true)
        try FileManager.default.createDirectory(at: bombSrcDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Zip Bomb","version":"1.0"}"#.utf8)
            .write(to: bombSrcDir.appendingPathComponent("manifest.json"))
        try Data(repeating: 0, count: 2 * 1024 * 1024).write(to: bombSrcDir.appendingPathComponent("zeros.bin"))
        let bombZIPURL = root.appendingPathComponent("bomb.zip")
        let bombProc = Process()
        bombProc.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        bombProc.currentDirectoryURL = bombSrcDir
        bombProc.arguments = ["-qr", bombZIPURL.path, "manifest.json", "zeros.bin"]
        try bombProc.run()
        bombProc.waitUntilExit()
        XCTAssertEqual(bombProc.terminationStatus, 0)
        XCTAssertThrowsError(try workspace.importExtension(from: bombZIPURL)) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 4. 子进程超时保护：超时强杀并抛出 invalidExtensionManifest
        XCTAssertThrowsError(try ExtensionArchiveExtractor.runSubprocessWithTimeout(
            executablePath: "/bin/sleep",
            arguments: ["10"],
            captureStdout: false,
            timeoutSeconds: 0.1
        )) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
    }

    func testVersionedRevisionsSameVersionReinstallCloneScopesPrivatePermissionsAndCleanup() throws {
        let root = try makeTempDirectory("extension-revisions-scopes")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        // 预埋历史遗留的 .upgrade-* 与 .backup-* 临时目录，验证导入/升级时自动清理
        try FileManager.default.createDirectory(at: workspace.extensionsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let staleUpgrade = workspace.extensionsDirectory.appendingPathComponent(".old.upgrade-1234", isDirectory: true)
        let staleBackup = workspace.extensionsDirectory.appendingPathComponent(".old.backup-5678", isDirectory: true)
        try FileManager.default.createDirectory(at: staleUpgrade, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staleBackup, withIntermediateDirectories: true)

        let v1Dir = root.appendingPathComponent("v1", isDirectory: true)
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Rev Ext","version":"1.0.0","description":"First"}"#.utf8)
            .write(to: v1Dir.appendingPathComponent("manifest.json"))
        try Data("v1".utf8).write(to: v1Dir.appendingPathComponent("marker.txt"))

        let res1 = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "rev.ext.id")
        let rev1Dir = workspace.extensionResourceDirectory(for: res1.record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rev1Dir.appendingPathComponent("marker.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleUpgrade.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleBackup.path))

        // 权限收口验证：extensionsDirectory 0700、extensions.json 0600
        let dirPerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: workspace.extensionsDirectory.path)[.posixPermissions] as? Int)
        let jsonPerms = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: workspace.extensionsStoreURL.path)[.posixPermissions] as? Int)
        XCTAssertEqual(dirPerms, 0o700)
        XCTAssertEqual(jsonPerms, 0o600)

        // 1. 旧记录（revision == nil）在容器顶层无 manifest.json 时，安全兜底命中唯一 rev-* 目录
        let legacyWithoutFlat = SafarierExtensionRecord(id: res1.record.id, name: "Legacy", version: "1.0.0", manifestVersion: 3, revision: nil)
        XCTAssertEqual(workspace.extensionResourceDirectory(for: legacyWithoutFlat).standardizedFileURL, rev1Dir.standardizedFileURL)

        // 2. 真正的旧版扁平目录（extensions/<UUID>/manifest.json 且 revision == nil）仍指向顶层目录
        let flatLegacyID = UUID()
        let flatLegacyDir = workspace.extensionResourceURL(for: flatLegacyID)
        try FileManager.default.createDirectory(at: flatLegacyDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Flat Legacy","version":"1.0.0"}"#.utf8)
            .write(to: flatLegacyDir.appendingPathComponent("manifest.json"))
        let flatLegacyRecord = SafarierExtensionRecord(id: flatLegacyID, name: "Flat Legacy", version: "1.0.0", manifestVersion: 3, revision: nil)
        XCTAssertEqual(workspace.extensionResourceDirectory(for: flatLegacyRecord).standardizedFileURL, flatLegacyDir.standardizedFileURL)

        // 3. 无顶层 manifest.json 且含多个 rev-* 目录时，兜底选取最高修订号并忽略逃逸符号链接
        let multiRevID = UUID()
        let multiRevContainer = workspace.extensionResourceURL(for: multiRevID)
        let rev1Fallback = multiRevContainer.appendingPathComponent("rev-1", isDirectory: true)
        let rev2Fallback = multiRevContainer.appendingPathComponent("rev-2", isDirectory: true)
        let rev10Fallback = multiRevContainer.appendingPathComponent("rev-10", isDirectory: true)
        let outsideEvilRev = root.appendingPathComponent("outside-rev-999", isDirectory: true)
        for dir in [rev1Fallback, rev2Fallback, rev10Fallback, outsideEvilRev] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(#"{"manifest_version":3,"name":"Multi Rev","version":"1.0.0"}"#.utf8)
                .write(to: dir.appendingPathComponent("manifest.json"))
        }
        try FileManager.default.createSymbolicLink(
            at: multiRevContainer.appendingPathComponent("rev-999"),
            withDestinationURL: outsideEvilRev
        )
        let multiRevRecord = SafarierExtensionRecord(id: multiRevID, name: "Multi Rev", version: "1.0.0", manifestVersion: 3, revision: nil)
        XCTAssertEqual(workspace.extensionResourceDirectory(for: multiRevRecord).lastPathComponent, "rev-10")

        // 显式 allowSameVersionReinstall: true 允许同版本重装修复到新 revision 目录
        try Data("v1-repaired".utf8).write(to: v1Dir.appendingPathComponent("marker.txt"))
        let res1Repair = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "rev.ext.id", allowSameVersionReinstall: true)
        XCTAssertEqual(res1Repair.action, .upgraded(previousVersion: "1.0.0"))
        XCTAssertNotEqual(res1Repair.record.revision, res1.record.revision)
        let rev2Dir = workspace.extensionResourceDirectory(for: res1Repair.record)
        XCTAssertEqual(try String(contentsOf: rev2Dir.appendingPathComponent("marker.txt"), encoding: .utf8), "v1-repaired")
        XCTAssertTrue(FileManager.default.fileExists(atPath: rev1Dir.path), "上一版 revision 应安全保留以防打断运行中 Runner")

        // 再次升级到 v2.0.0 时应自动回收最旧的 rev1Dir，保留 rev2Dir 与 rev3Dir
        let v2Dir = root.appendingPathComponent("v2", isDirectory: true)
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Rev Ext","version":"2.0.0","description":"Second"}"#.utf8)
            .write(to: v2Dir.appendingPathComponent("manifest.json"))
        let res2 = try workspace.importOrUpgradeExtension(from: v2Dir, logicalID: "rev.ext.id")
        let rev3Dir = workspace.extensionResourceDirectory(for: res2.record)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rev3Dir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: rev2Dir.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rev1Dir.path), "超过上一版的陈旧 revision 目录应被清理")

        // cloneExtensionScopes 同时复制 extensions.json 与 UserscriptsNativeHost 单环境配置
        let sourceProfile = UUID()
        let targetProfile = UUID()
        try workspace.enableExtension(res2.record.id, for: sourceProfile)
        let usHost = UserscriptsNativeHost(workspaceRoot: workspace.root)
        try usHost.setProfileMode(.allowlistOnly, for: sourceProfile)
        try usHost.setScriptEnabled(true, filename: "Helper.user.js", for: sourceProfile)

        try workspace.cloneExtensionScopes(from: sourceProfile, to: targetProfile)
        XCTAssertEqual(try workspace.enabledExtensions(for: targetProfile).map(\.id), [res2.record.id])
        XCTAssertEqual(usHost.profileConfig(for: targetProfile), usHost.profileConfig(for: sourceProfile))

        // removeRunnerArtifacts 同步清理 extensions.json 与 Userscripts profileConfigs
        workspace.removeRunnerArtifacts(for: targetProfile)
        XCTAssertTrue(try workspace.enabledExtensions(for: targetProfile).isEmpty)
        XCTAssertNil(usHost.loadSettings().profileConfigs[targetProfile])
        XCTAssertNotNil(usHost.loadSettings().profileConfigs[sourceProfile])
    }

    func testZIP64ZipInfoValidationFailsClosedOnMalformedLinesAndUnknownFileTypes() throws {
        // 1. 正常普通文件（-）与目录（d）行应通过校验
        let validListing = """
        Archive:  /tmp/demo.zip
        Zip file size: 512 bytes, number of entries: 2
        drwxr-xr-x  3.0 unx        0 bx        0 stor 26-Dec-05 12:00 sub/
        -rw-r--r--  3.0 unx      120 tx       96 defN 26-Dec-05 12:00 manifest.json
        2 files, 120 bytes uncompressed, 96 bytes compressed:  20.0%
        """
        XCTAssertNoThrow(try ExtensionArchiveZIPValidator.validateZipInfoOutput(
            entryNames: ["sub/", "manifest.json"],
            listingOutput: validListing
        ))

        // 2. 未知文件类型 '?'（如畸形/DOS 伪装权限位）必须被 Fail-Closed 拒绝
        let unknownTypeListing = """
        Archive:  /tmp/unknown.zip
        Zip file size: 256 bytes, number of entries: 1
        ?rw-------  2.0 unx       49 b-       44 defN 26-Dec-05 12:00 manifest.json
        1 file, 49 bytes uncompressed, 44 bytes compressed:  10.2%
        """
        XCTAssertThrowsError(try ExtensionArchiveZIPValidator.validateZipInfoOutput(
            entryNames: ["manifest.json"],
            listingOutput: unknownTypeListing
        )) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 3. 列数不足（columns.count < 6）的畸形输出行绝不能静默跳过，必须抛出 invalidExtensionManifest
        let shortColumnsListing = """
        Archive:  /tmp/short.zip
        -rw-r--r-- 3.0 unx 100 manifest.json
        """
        XCTAssertThrowsError(try ExtensionArchiveZIPValidator.validateZipInfoOutput(
            entryNames: ["manifest.json"],
            listingOutput: shortColumnsListing
        )) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 4. 体积列不可解析为 UInt64 时必须 Fail-Closed 拒绝（绝不绕过压缩比与体积上限校验）
        let nonNumericSizeListing = """
        Archive:  /tmp/non-numeric.zip
        -rw-r--r--  3.0 unx  CORRUPT tx       96 defN 26-Dec-05 12:00 manifest.json
        """
        XCTAssertThrowsError(try ExtensionArchiveZIPValidator.validateZipInfoOutput(
            entryNames: ["manifest.json"],
            listingOutput: nonNumericSizeListing
        )) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }

        // 5. 高压缩比 Zip Bomb（2MB 压成 1KB）在 zipinfo 路径同样必须被拒绝
        let zipBombListing = """
        Archive:  /tmp/bomb.zip
        -rw-r--r--  3.0 unx  2097152 bx     1024 defN 26-Dec-05 12:00 zeros.bin
        """
        XCTAssertThrowsError(try ExtensionArchiveZIPValidator.validateZipInfoOutput(
            entryNames: ["zeros.bin"],
            listingOutput: zipBombListing
        )) { error in
            XCTAssertEqual(error as? WorkspaceError, .invalidExtensionManifest)
        }
    }

    func testAtomicBatchSetExtensionClearDisabledOverridesAndSharedCoreHelpers() throws {
        let root = try makeTempDirectory("extension-batch-atomic")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let extDir = root.appendingPathComponent("ext-batch", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Batch Ext","version":"1.0.0"}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))
        let record = try workspace.importOrUpgradeExtension(from: extDir, logicalID: "com.example.batch").record

        // 校验 manifestVersionLabel 与 matchingInstalledExtension 共享 Core API
        XCTAssertEqual(record.manifestVersionLabel, "MV3")
        XCTAssertEqual(SafarierExtensionRecord(name: "MV2", version: "1.0", manifestVersion: 2).manifestVersionLabel, "MV2")
        XCTAssertEqual(SafarierExtensionRecord.formatManifestVersion(2.5), "2.5")

        let otherSameName = SafarierExtensionRecord(name: "Batch Ext", version: "1.0", manifestVersion: 3, logicalID: "com.other.batch")
        XCTAssertEqual(
            SafarierWorkspace.matchingInstalledExtension(forLogicalID: "COM.EXAMPLE.BATCH", name: "Renamed", in: [record, otherSameName])?.id,
            record.id
        )
        XCTAssertNil(
            SafarierWorkspace.matchingInstalledExtension(forLogicalID: "com.third.batch", name: "Batch Ext", in: [record, otherSameName]),
            "互异非空 logicalID 不得按名称误匹配"
        )
        XCTAssertEqual(
            SafarierWorkspace.matchingInstalledExtension(forLogicalID: nil, name: "batch ext", in: [record])?.id,
            record.id
        )

        // 观察跨进程同步通知，验证批量操作严格只发 1 次通知
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
            func reset() { lock.lock(); value = 0; lock.unlock() }
            func increment() { lock.lock(); value += 1; lock.unlock() }
        }
        let counter = CounterBox()
        let scope = ExtensionsSyncNotification.workspaceScope(for: workspace.root)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: ExtensionsSyncNotification.notificationName,
            object: scope,
            queue: queue
        ) { _ in
            counter.increment()
        }
        defer { DistributedNotificationCenter.default().removeObserver(observer) }

        func waitUntilCount(atLeast target: Int, timeout: TimeInterval = 2.0) {
            let deadline = Date().addingTimeInterval(timeout)
            while counter.count < target && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
        }

        let profiles = (0..<5).map { _ in UUID() }

        // 1. 原子批量启用 5 个环境：单次加锁写盘、仅发 1 次通知
        counter.reset()
        try workspace.setExtension(record.id, enabled: true, for: profiles)
        waitUntilCount(atLeast: 1)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(counter.count, 1, "批量启用 5 个环境应仅发送 1 次 ExtensionsSyncNotification")
        let afterEnable = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertEqual(afterEnable.enabledProfileIDs, Set(profiles))

        // 2. 开启全局并批量禁用 3 个环境，再调用 clearDisabledProfileOverrides 一次清空：仅发 1 次通知
        try workspace.setGlobalExtension(record.id, enabled: true)
        try workspace.setExtension(record.id, enabled: false, for: profiles.prefix(3))
        let afterGlobalDisable = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertEqual(afterGlobalDisable.disabledProfileIDs, Set(profiles.prefix(3)))

        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        counter.reset()
        try workspace.clearDisabledProfileOverrides(for: record.id)
        waitUntilCount(atLeast: 1)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(counter.count, 1, "clearDisabledProfileOverrides 应仅发送 1 次 ExtensionsSyncNotification")
        let afterClear = try XCTUnwrap(workspace.extensionRecords().first { $0.id == record.id })
        XCTAssertTrue(afterClear.disabledProfileIDs.isEmpty)

        // 再次调用无变化时不发冗余通知
        counter.reset()
        try workspace.clearDisabledProfileOverrides(for: record.id)
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(counter.count, 0)

        // 不存在的 UUID 应抛出 extensionNotFound
        let missingID = UUID()
        XCTAssertThrowsError(try workspace.setExtension(missingID, enabled: true, for: [profiles[0]])) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionNotFound(missingID))
        }
        XCTAssertThrowsError(try workspace.clearDisabledProfileOverrides(for: missingID)) { error in
            XCTAssertEqual(error as? WorkspaceError, .extensionNotFound(missingID))
        }
    }

    /// 构造指定 `hostOS`（如 macOS/Darwin = 19）的 Store ZIP，用于验证跨平台符号链接校验。
    private func makeStoredZIPWithHostOS(_ entries: [ZIPEntrySpec], hostOS: UInt16) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let content = entry.content
            let crc = crc32(content)
            let localOffset = UInt32(archive.count)
            let size = UInt32(content.count)

            archive.append(uint32LE(0x04034b50))
            archive.append(uint16LE(20))
            archive.append(uint16LE(0))
            archive.append(uint16LE(0))
            archive.append(uint16LE(0))
            archive.append(uint16LE(0))
            archive.append(uint32LE(crc))
            archive.append(uint32LE(size))
            archive.append(uint32LE(size))
            archive.append(uint16LE(UInt16(nameData.count)))
            archive.append(uint16LE(0))
            archive.append(nameData)
            archive.append(content)

            let versionMadeBy: UInt16 = (hostOS << 8) | 20
            let unixMode: UInt32 = entry.isSymlink ? 0o120777 : 0o100644
            let externalAttrs: UInt32 = unixMode << 16

            centralDirectory.append(uint32LE(0x02014b50))
            centralDirectory.append(uint16LE(versionMadeBy))
            centralDirectory.append(uint16LE(20))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint32LE(crc))
            centralDirectory.append(uint32LE(size))
            centralDirectory.append(uint32LE(size))
            centralDirectory.append(uint16LE(UInt16(nameData.count)))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint16LE(0))
            centralDirectory.append(uint32LE(externalAttrs))
            centralDirectory.append(uint32LE(localOffset))
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        archive.append(uint32LE(0x06054b50))
        archive.append(uint16LE(0))
        archive.append(uint16LE(0))
        archive.append(uint16LE(UInt16(entries.count)))
        archive.append(uint16LE(UInt16(entries.count)))
        archive.append(uint32LE(cdSize))
        archive.append(uint32LE(cdOffset))
        archive.append(uint16LE(0))
        return archive
    }

    func testCloneExtensionScopesRollsBackExtensionsOnUserscriptsConfigFailure() throws {
        let root = try makeTempDirectory("clone-rollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let storeRoot = root.appendingPathComponent("store", isDirectory: true)
        let workspace = SafarierWorkspace(root: storeRoot)

        let extDir = root.appendingPathComponent("ext", isDirectory: true)
        try FileManager.default.createDirectory(at: extDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Clone Guard Ext","version":"1.0.0"}"#.utf8)
            .write(to: extDir.appendingPathComponent("manifest.json"))
        let record = try workspace.importExtension(from: extDir)

        let sourceProfileID = UUID()
        let targetProfileID = UUID()
        try workspace.enableExtension(record.id, for: sourceProfileID)

        // 破坏 userscripts-host.json，使 cloneProfileConfig 必然失败并触发回滚
        let corruptConfigURL = storeRoot.appendingPathComponent("userscripts-host.json")
        try Data("{not valid json".utf8).write(to: corruptConfigURL)

        XCTAssertThrowsError(try workspace.cloneExtensionScopes(from: sourceProfileID, to: targetProfileID))

        let afterRecords = try workspace.extensionRecords()
        let reloaded = try XCTUnwrap(afterRecords.first(where: { $0.id == record.id }))
        XCTAssertTrue(reloaded.enabledProfileIDs.contains(sourceProfileID))
        XCTAssertFalse(
            reloaded.enabledProfileIDs.contains(targetProfileID),
            "Userscripts 克隆失败后必须回滚 extensions.json，不得残留孤立目标环境 ID"
        )
        XCTAssertFalse(reloaded.disabledProfileIDs.contains(targetProfileID))
    }

    func testManifestCompatibilityWarnsOnDeclarativeNetRequestSecChUaHeaders() throws {
        let root = try makeTempDirectory("dnr-sec-ch-ua")
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. 后台脚本通过 declarativeNetRequest 移除 Chrome 专属 Sec-CH-UA 请求头：应标为 .partial 并给出明确告警。
        let warnExtDir = root.appendingPathComponent("warn-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: warnExtDir, withIntermediateDirectories: true)
        try Data("""
        {
          "manifest_version": 3,
          "name": "Header Rule Ext",
          "version": "1.0.0",
          "permissions": ["declarativeNetRequest", "declarativeNetRequestWithHostAccess"],
          "background": { "service_worker": "background.js" }
        }
        """.utf8).write(to: warnExtDir.appendingPathComponent("manifest.json"))
        try Data("""
        chrome.declarativeNetRequest.updateDynamicRules({
          addRules: [{ id: 1, action: { type: "modifyHeaders", requestHeaders: [{ header: "Sec-CH-UA", operation: "remove" }] }, condition: { urlFilter: "||example.com/*" } }]
        });
        """.utf8).write(to: warnExtDir.appendingPathComponent("background.js"))

        let warnManifest = try WebExtensionManifest.load(from: warnExtDir)
        XCTAssertEqual(warnManifest.compatibility.level, .partial)
        XCTAssertTrue(warnManifest.compatibility.unsupportedFeatures.contains("declarativeNetRequest.secChUaHeaders"))
        XCTAssertTrue(warnManifest.compatibility.warnings.contains(where: { $0.contains("Sec-CH-UA") }))

        // 2. 仅修改标准 User-Agent 请求头的 declarativeNetRequest 扩展：不得误报，应保持 .full。
        let okExtDir = root.appendingPathComponent("ok-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: okExtDir, withIntermediateDirectories: true)
        try Data("""
        {
          "manifest_version": 3,
          "name": "Standard Header Ext",
          "version": "1.0.0",
          "permissions": ["declarativeNetRequest"],
          "background": { "service_worker": "background.js" }
        }
        """.utf8).write(to: okExtDir.appendingPathComponent("manifest.json"))
        try Data("""
        chrome.declarativeNetRequest.updateDynamicRules({
          addRules: [{ id: 1, action: { type: "modifyHeaders", requestHeaders: [{ header: "User-Agent", operation: "set", value: "Custom" }] }, condition: { urlFilter: "||example.com/*" } }]
        });
        """.utf8).write(to: okExtDir.appendingPathComponent("background.js"))

        let okManifest = try WebExtensionManifest.load(from: okExtDir)
        XCTAssertEqual(okManifest.compatibility.level, .full)
        XCTAssertTrue(okManifest.compatibility.warnings.isEmpty)
    }

    func testIgnoreGlobalExtensionsFiltersGlobalButKeepsProfileSpecific() throws {
        let root = try makeTempDirectory("ignore-global-ext")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let globalDir = root.appendingPathComponent("ext-global", isDirectory: true)
        let localDir = root.appendingPathComponent("ext-local", isDirectory: true)
        try FileManager.default.createDirectory(at: globalDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: localDir, withIntermediateDirectories: true)
        try Data(#"{"manifest_version":3,"name":"Global Blocker","version":"1.0.0"}"#.utf8)
            .write(to: globalDir.appendingPathComponent("manifest.json"))
        try Data(#"{"manifest_version":3,"name":"Profile Helper","version":"1.0.0"}"#.utf8)
            .write(to: localDir.appendingPathComponent("manifest.json"))

        let globalExt = try workspace.importOrUpgradeExtension(from: globalDir).record
        let localExt = try workspace.importOrUpgradeExtension(from: localDir).record
        try workspace.setGlobalExtension(globalExt.id, enabled: true)

        let normalProfile = Profile(name: "Normal", mode: .persistent, ignoreGlobalExtensions: false)
        let cleanProfile = Profile(name: "CleanSignup", mode: .persistent, ignoreGlobalExtensions: true)
        try workspace.profiles.insert(normalProfile)
        try workspace.profiles.insert(cleanProfile)
        try workspace.enableExtension(localExt.id, for: cleanProfile.id)

        XCTAssertEqual(try workspace.enabledExtensions(for: normalProfile).map(\.id), [globalExt.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: normalProfile.id).map(\.id), [globalExt.id])

        XCTAssertEqual(try workspace.enabledExtensions(for: cleanProfile).map(\.id), [localExt.id])
        XCTAssertEqual(try workspace.enabledExtensions(for: cleanProfile.id).map(\.id), [localExt.id])

        let fetchedGlobal = try XCTUnwrap(workspace.extensionRecords().first { $0.id == globalExt.id })
        XCTAssertFalse(fetchedGlobal.isEnabled(for: cleanProfile.id, ignoreGlobal: true))
        XCTAssertEqual(fetchedGlobal.scopeState(for: cleanProfile.id, ignoreGlobal: true), .globalDisabledForProfile)
        XCTAssertTrue(fetchedGlobal.isEnabled(for: normalProfile.id, ignoreGlobal: false))
        XCTAssertEqual(fetchedGlobal.scopeState(for: normalProfile.id, ignoreGlobal: false), .globalInherited)

        // 显式 ignoreGlobal 路径不依赖 profiles.json，损坏 profiles.json 时不带显式参数的重载必须抛错而非静默回落 false
        try Data("{corrupt".utf8).write(to: workspace.root.appendingPathComponent("profiles.json"))
        XCTAssertEqual(try workspace.enabledExtensions(for: cleanProfile.id, ignoreGlobal: true).map(\.id), [localExt.id])
        XCTAssertThrowsError(try workspace.enabledExtensions(for: cleanProfile.id))
    }

    func testImportAndUpgradeStripsDevtoolsPageFromManagedCopyOnly() throws {
        let root = try makeTempDirectory("strip-devtools-page")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let v1Dir = root.appendingPathComponent("ext-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: v1Dir, withIntermediateDirectories: true)
        let v1ManifestURL = v1Dir.appendingPathComponent("manifest.json")
        try Data("""
        {
          "manifest_version": 3,
          "name": "Devtools Ext",
          "version": "1.0.0",
          "devtools_page": "devtools.html",
          "permissions": ["storage"]
        }
        """.utf8).write(to: v1ManifestURL)
        try Data("<html></html>".utf8).write(to: v1Dir.appendingPathComponent("devtools.html"))

        let installed = try workspace.importOrUpgradeExtension(from: v1Dir, logicalID: "com.test.devtools").record
        let managedV1Manifest = workspace.extensionResourceDirectory(for: installed).appendingPathComponent("manifest.json")
        let managedV1Dict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: managedV1Manifest)) as? [String: Any]
        )
        XCTAssertNil(managedV1Dict["devtools_page"], "受管副本必须剥离 devtools_page")

        // 原始用户源目录文件绝不能被改写
        let sourceV1Dict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: v1ManifestURL)) as? [String: Any]
        )
        XCTAssertEqual(sourceV1Dict["devtools_page"] as? String, "devtools.html")

        // 原地升级到 v2 同样必须在新 revision 生效前剥离 devtools_page
        let v2Dir = root.appendingPathComponent("ext-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: v2Dir, withIntermediateDirectories: true)
        try Data("""
        {
          "manifest_version": 3,
          "name": "Devtools Ext",
          "version": "2.0.0",
          "devtools_page": "devtools-v2.html",
          "permissions": ["storage"]
        }
        """.utf8).write(to: v2Dir.appendingPathComponent("manifest.json"))

        let upgraded = try workspace.importOrUpgradeExtension(from: v2Dir, logicalID: "com.test.devtools").record
        let managedV2Manifest = workspace.extensionResourceDirectory(for: upgraded).appendingPathComponent("manifest.json")
        let managedV2Dict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: managedV2Manifest)) as? [String: Any]
        )
        XCTAssertNil(managedV2Dict["devtools_page"], "升级后的新 revision 副本必须剥离 devtools_page")
    }

    func testPersistentProfileExtensionIdentityPolicyLifecycleAndCleanup() throws {
        let root = try makeTempDirectory("identity-policy")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let legacyProfile = Profile(name: "Legacy", mode: .persistent)
        let newProfile = Profile(name: "NewPersistent", mode: .persistent)
        let ephemeralProfile = Profile(name: "Ephemeral", mode: .ephemeral)

        // 未登记的存量持久环境默认返回 .legacyRecordID，且不凭空创建文件
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacyProfile), .legacyRecordID)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: ephemeralProfile), .ephemeralRandom)
        XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.extensionIdentityStoreURL.path))

        // 显式标记新建持久环境启用 SHA256 派生
        try workspace.markPersistentProfileForDerivedExtensionIdentity(newProfile.id)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: newProfile), .derivedPerProfile)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: legacyProfile), .legacyRecordID)

        // 删除环境残留产物时同步清理身份注册表记录
        workspace.removeRunnerArtifacts(for: newProfile.id)
        let registryAfterRemove = try workspace.extensionIdentityRegistry()
        XCTAssertFalse(registryAfterRemove.derivedPersistentProfileIDs.contains(newProfile.id))
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: newProfile), .legacyRecordID)
    }

    func testCorruptedExtensionIdentityRegistryFallsBackSafelyWithoutOverwriting() throws {
        let root = try makeTempDirectory("identity-registry-corrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))

        let profile = Profile(name: "DerivedPersistent", mode: .persistent)
        try workspace.markPersistentProfileForDerivedExtensionIdentity(profile.id)
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: profile), .derivedPerProfile)

        // 损坏 extension-identities.json：读取 API 抛错、策略查询安全回退 .legacyRecordID、写接口拒绝静默覆写现场
        let corruptedData = Data("{corrupted-identity-json".utf8)
        try corruptedData.write(to: workspace.extensionIdentityStoreURL)

        XCTAssertThrowsError(try workspace.extensionIdentityRegistry())
        XCTAssertEqual(workspace.extensionIdentityPolicy(for: profile), .legacyRecordID)
        XCTAssertThrowsError(try workspace.setPersistentProfileExtensionIdentityPolicy(.derivedPerProfile, for: UUID()))
        XCTAssertEqual(try Data(contentsOf: workspace.extensionIdentityStoreURL), corruptedData)
    }

    func testSanitizeManifestHandlesReadOnlySourceDirectoryAndManifest() throws {
        let root = try makeTempDirectory("sanitize-readonly-source")
        let readOnlyDir = root.appendingPathComponent("readonly-ext", isDirectory: true)
        let readOnlyManifest = readOnlyDir.appendingPathComponent("manifest.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: readOnlyDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: readOnlyManifest.path)
            try? FileManager.default.removeItem(at: root)
        }

        try FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        try Data("""
        {
          "manifest_version": 3,
          "name": "ReadOnly Devtools Ext",
          "version": "1.0.0",
          "devtools_page": "devtools.html",
          "permissions": ["storage"]
        }
        """.utf8).write(to: readOnlyManifest)
        try Data("<html></html>".utf8).write(to: readOnlyDir.appendingPathComponent("devtools.html"))

        // 将源 manifest.json 设为 0444、源目录设为 0555，模拟只读 .appex / 只读卷拷贝场景
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: readOnlyManifest.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: readOnlyDir.path)

        let workspace = SafarierWorkspace(root: root.appendingPathComponent("store", isDirectory: true))
        let installed = try workspace.importOrUpgradeExtension(from: readOnlyDir).record

        let managedManifest = workspace.extensionResourceDirectory(for: installed).appendingPathComponent("manifest.json")
        let managedDict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: managedManifest)) as? [String: Any]
        )
        XCTAssertNil(managedDict["devtools_page"], "只读源目录拷贝后的受管副本必须成功剥离 devtools_page")

        // 原始只读源目录中的 manifest.json 绝不被修改
        let sourceDict = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: readOnlyManifest)) as? [String: Any]
        )
        XCTAssertEqual(sourceDict["devtools_page"] as? String, "devtools.html")
    }
}

private extension SafarierExtensionRecord {
    func withProfile(_ profileID: UUID, consent: ExtensionPermissionSummary) -> SafarierExtensionRecord {
        var copy = self
        copy.enabledProfileIDs.insert(profileID)
        copy.profileConsents[profileID.uuidString] = consent.fingerprint
        return copy
    }
}
