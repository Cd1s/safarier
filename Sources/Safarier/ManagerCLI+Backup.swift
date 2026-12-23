import Darwin
import Foundation
import SafarierBackup
import SafarierCore

extension ManagerCLI {
    static let backupUsage = L10n.text("""
      safarier backup export FILE [--profile PROFILE_ID_OR_NAME]... [--passwords] [--website-data] [--no-encryption] [--overwrite] [--passphrase-fd N]
      safarier backup inspect FILE [--passphrase-fd N]
      safarier backup import FILE [--start-page] [--yes] [--passphrase-fd N]
    backup：把环境导出成一个加密文件，或从文件导入。备份密码在终端里输入，或从 --passphrase-fd 指定的文件描述符读取，不能写在命令行参数里。
           --passwords 包含代理密码，--website-data 包含 Cookie、本地存储和 IndexedDB（拿到备份和密码的人可以直接使用已登录的账号）。
           --no-encryption 不加密，此时会去掉所有登录信息。import 先列出将要创建的内容，加上 --yes 才会导入；不会覆盖已有的环境。
    """)

    static func runBackup(_ workspace: SafarierWorkspace, subcommand: String?, arguments: [String]) throws -> Int32 {
        /// A misspelled option must not pass silently: the user would believe that the backup contains something.
        func parsed(options: Set<String>, flags: Set<String>) throws -> ParsedArguments {
            if let unknown = arguments.first(where: { $0.hasPrefix("--") && !options.contains($0) && !flags.contains($0) }) {
                // Without a value behind `=`, which could be a passphrase.
                throw CLIError(L10n.text("不支持选项 %@", String(unknown.prefix { $0 != "=" })))
            }
            return try ParsedArguments(arguments, flags: flags)
        }
        do {
            switch subcommand {
            case "export":
                return try exportBackup(workspace, try parsed(options: ["--profile", "--passphrase-fd"], flags: ["--passwords", "--website-data", "--no-encryption", "--overwrite"]))
            case "inspect":
                return try importBackup(workspace, try parsed(options: ["--passphrase-fd"], flags: []), isInspection: true)
            case "import":
                return try importBackup(workspace, try parsed(options: ["--passphrase-fd"], flags: ["--start-page", "--yes"]), isInspection: false)
            default: throw CLIError(backupUsage)
            }
        } catch let error as BackupError {
            printError(L10n.text("失败：%@", error.localizedDescription))
            return 1
        }
    }

    /// Before the first command and the first window: an import that was cut off must not leave anything visible.
    static func recoverInterruptedImport(_ workspace: SafarierWorkspace) {
        let importer = BackupImporter(workspace: workspace)
        guard importer.hasInterruptedImport else { return }
        do {
            try waitForMainActorTask { try await importer.recoverInterruptedImport() }
        } catch {
            printError(L10n.text("清理上次中断的导入失败：%@", DisplayText.describeForLog(error)))
        }
    }

    private static func exportBackup(_ workspace: SafarierWorkspace, _ args: ParsedArguments) throws -> Int32 {
        let file = URL(fileURLWithPath: try args.positional(0, name: "FILE"))
        let names = args.values("--profile")
        let profiles = try names.map { try resolveProfile(workspace, $0).id }
        // Checked before the user types a passphrase twice.
        if !args.flag("--overwrite"), FileManager.default.fileExists(atPath: file.path) { throw BackupError.fileExists(file.lastPathComponent) }
        var passphrase: String?
        if args.flag("--no-encryption") {
            guard args.value("--passphrase-fd") == nil else { throw CLIError(L10n.text("--no-encryption 和 --passphrase-fd 不能同时使用")) }
            guard !args.flag("--passwords"), !args.flag("--website-data") else { throw BackupError.secretsNeedEncryption }
        } else {
            passphrase = try readPassphrase(args, isNew: true)
        }
        let options = BackupOptions(profileIDs: names.isEmpty ? nil : profiles, passphrase: passphrase,
                                    includesPasswords: args.flag("--passwords"), includesWebsiteData: args.flag("--website-data"))
        var manifest: BackupManifest?
        try waitForMainActorTask {
            manifest = try await BackupExporter(workspace: workspace).export(to: file, options: options, replacing: args.flag("--overwrite"))
        }
        print(L10n.text("已保存备份：%@", file.path))
        for note in manifest?.notes ?? [] { if let message = note.message { print("- " + message) } }
        return 0
    }

    private static func importBackup(_ workspace: SafarierWorkspace, _ args: ParsedArguments, isInspection: Bool) throws -> Int32 {
        let file = URL(fileURLWithPath: try args.positional(0, name: "FILE"))
        let passphrase = try BackupArchive.isEncrypted(file) ? readPassphrase(args, isNew: false) : nil
        let importer = BackupImporter(workspace: workspace)
        var created = 0
        var isConfirmed = false
        try waitForMainActorTask {
            let archive = try await Task.detached { try BackupArchive(url: file, passphrase: passphrase) }.value
            let plan = try await importer.plan(for: archive, replacingStartPage: args.flag("--start-page"))
            for line in BackupText.summary(of: archive) + BackupText.lines(plan) { print(line) }
            isConfirmed = args.flag("--yes")
            guard !isInspection, isConfirmed else { return }
            fflush(stdout)
            try await importer.perform(plan, from: archive)
            created = plan.environments.count
        }
        if isInspection { return 0 }
        guard isConfirmed else {
            fflush(stdout)
            throw CLIError(L10n.text("还没有导入。确认以上内容后加上 --yes 重新运行。"))
        }
        ProfilesSyncNotification.post(scope: ProfilesSyncNotification.workspaceScope(for: workspace.root))
        print(L10n.text("已导入 %lld 个环境。", created))
        return 0
    }

    // MARK: - Passphrase

    /// Never from an argument: every process on the Mac can read those.
    private static func readPassphrase(_ args: ParsedArguments, isNew: Bool) throws -> String {
        let passphrase: String
        if let raw = args.value("--passphrase-fd") {
            guard let descriptor = Int32(raw), descriptor >= 0 else { throw CLIError(L10n.text("--passphrase-fd 需要一个文件描述符编号")) }
            passphrase = try readPassphrase(from: descriptor)
        } else {
            passphrase = try promptForPassphrase(L10n.text("备份密码："))
            if isNew {
                try BackupPassphrase.check(passphrase)
                guard try promptForPassphrase(L10n.text("再输入一次：")) == passphrase else { throw CLIError(L10n.text("两次输入的备份密码不一致。")) }
            }
        }
        if isNew { try BackupPassphrase.check(passphrase) }
        return passphrase
    }

    /// The first line, without its end.
    static func readPassphrase(from descriptor: Int32) throws -> String {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 4096 {
            let count = read(descriptor, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw CLIError(L10n.text("无法从文件描述符 %lld 读取备份密码", Int(descriptor))) }
            if count == 0 || byte == 0x0A { break }
            bytes.append(byte)
        }
        if bytes.last == 0x0D { bytes.removeLast() }
        guard !bytes.isEmpty, let text = String(bytes: bytes, encoding: .utf8) else { throw CLIError(L10n.text("无法从文件描述符 %lld 读取备份密码", Int(descriptor))) }
        return text
    }

    private static func promptForPassphrase(_ prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        defer { buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) } }
        // Without a terminal the text would be visible, or the command would wait forever.
        guard readpassphrase(prompt, &buffer, buffer.count, RPP_REQUIRE_TTY) != nil else {
            throw CLIError(L10n.text("没有可以输入备份密码的终端，请用 --passphrase-fd 提供。"))
        }
        return String(cString: buffer)
    }
}

/// What a backup contains and what an import would do, for the command line and the manager.
///
/// Names come from the file. Without their control characters they cannot add lines that look like ours, reverse the text
/// or send commands to the terminal.
enum BackupText {
    private static func plain(_ line: String) -> String {
        String(String.UnicodeScalarView(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }))
    }

    static func summary(of archive: BackupArchive) -> [String] {
        let manifest = archive.manifest
        var lines = [L10n.text("创建于 %@，macOS %@", manifest.createdAt.formatted(date: .abbreviated, time: .shortened), manifest.systemVersion)]
        lines.append(archive.isEncrypted ? L10n.text("已加密") : L10n.text("未加密，不包含登录信息"))
        if manifest.containsPasswords { lines.append(L10n.text("包含代理密码")) }
        if manifest.containsWebsiteData { lines.append(L10n.text("包含网站数据：导入后的环境会保持原来的登录状态")) }
        return lines.map(plain)
    }

    static func lines(_ plan: BackupImportPlan) -> [String] {
        environmentLines(plan) + itemLines(plan) + noteLines(plan)
    }

    static func environmentLines(_ plan: BackupImportPlan) -> [String] {
        plan.environments.flatMap { environment -> [String] in
            var lines = [environment.name == environment.newName
                ? L10n.text("新建环境「%@」", environment.newName)
                : L10n.text("新建环境「%@」：已有名为「%@」的环境，不会改动它", environment.newName, environment.name)]
            if !environment.scripts.isEmpty { lines.append("  " + L10n.text("会运行的油猴脚本：%@", list(environment.scripts))) }
            if !environment.extensionsToConfirm.isEmpty { lines.append("  " + L10n.text("需要重新确认权限才会启用的扩展：%@", list(environment.extensionsToConfirm))) }
            return lines.map(plain)
        }
    }

    static func itemLines(_ plan: BackupImportPlan) -> [String] {
        var lines = plan.items.map { item in
            item.isReused ? L10n.text("%@「%@」：使用已有的", title(item.kind), item.name) : L10n.text("%@「%@」：新建", title(item.kind), item.name)
        }
        if plan.newSharedBookmarks > 0 { lines.append(L10n.text("共享书签：新增 %lld 个，保留已有的", plan.newSharedBookmarks)) }
        if plan.replacesStartPage { lines.append(L10n.text("起始页设置：使用备份里的")) }
        return lines.map(plain)
    }

    static func noteLines(_ plan: BackupImportPlan) -> [String] { plan.notes.compactMap(\.message).map(plain) }

    /// After an import: what the user still has to do.
    static func result(_ plan: BackupImportPlan) -> String {
        var lines = [L10n.text("已导入 %lld 个环境。", plan.environments.count)]
        let extensions = Set(plan.environments.flatMap(\.extensionsToConfirm)).sorted()
        if !extensions.isEmpty { lines.append(L10n.text("这些扩展还没有启用，请在各环境的详情页确认权限：%@", plain(list(extensions)))) }
        return (lines + noteLines(plan)).joined(separator: "\n\n")
    }

    private static func list(_ names: [String]) -> String { names.joined(separator: L10n.text("、")) }

    private static func title(_ kind: BackupImportPlan.Item.Kind) -> String {
        switch kind {
        case .proxy: return L10n.text("独立代理")
        case .subscription: return L10n.text("节点订阅")
        case .group: return L10n.text("环境分组")
        case .webExtension: return L10n.text("网页扩展")
        case .userScript: return L10n.text("油猴脚本")
        }
    }
}
