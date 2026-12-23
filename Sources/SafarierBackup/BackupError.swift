import Foundation
import SafarierCore

public enum BackupError: Error, LocalizedError, Equatable {
    case notABackup
    case newerVersion
    case wrongPassphrase
    case passphraseRequired
    case passphraseTooShort(Int)
    /// The text names the part and is meant for a bug report.
    case damaged(String)
    case secretsNeedEncryption
    case nothingToExport
    case environmentRunning([String])
    case invalidRecord(String)
    case unsupportedFileName(String)
    case tooLarge
    case fileExists(String)
    case notEnoughSpace
    case importInProgress
    /// Something was added or removed after the user had seen what the import would do.
    case workspaceChanged
    /// The import failed, and so did removing what it had already created. The next import or start tries again.
    case rollbackIncomplete(String)

    public var errorDescription: String? {
        switch self {
        case .notABackup: return L10n.text("这不是 Safarier 备份文件。")
        case .newerVersion: return L10n.text("这个备份由更新版本的 Safarier 创建，请先更新 Safarier。")
        case .wrongPassphrase: return L10n.text("备份密码不正确。")
        case .passphraseRequired: return L10n.text("这个备份已加密，需要备份密码。")
        case .passphraseTooShort(let count): return L10n.text("备份密码至少要 %lld 个字符。", count)
        case .damaged(let part): return L10n.text("备份文件已损坏或不完整（%@），没有导入任何内容。", part)
        case .secretsNeedEncryption: return L10n.text("代理密码和网站数据只能保存在加密的备份里，请设置备份密码。")
        case .nothingToExport: return L10n.text("没有选择要备份的环境。")
        case .environmentRunning(let names): return L10n.text("备份网站数据前请先关闭这些环境：%@。", Self.list(names))
        case .invalidRecord(let name): return L10n.text("「%@」的设置无效，请先修正，或不要把它加入备份。", name)
        case .unsupportedFileName(let name): return L10n.text("文件名「%@」无法写入备份。", name)
        case .tooLarge: return L10n.text("备份内容太大。")
        case .fileExists(let name): return L10n.text("「%@」已存在，没有覆盖。", name)
        case .notEnoughSpace: return L10n.text("磁盘空间不足，没有导入任何内容。")
        case .importInProgress: return L10n.text("另一个备份导入正在进行，请稍后再试。")
        case .workspaceChanged: return L10n.text("环境数据刚刚有变化，没有导入任何内容。请重新打开备份再试。")
        case .rollbackIncomplete(let detail): return L10n.text("导入失败，部分已写入的内容还没有清理，下次启动 Safarier 时会再次清理：%@", detail)
        }
    }

    static func list(_ names: [String]) -> String { names.joined(separator: L10n.text("、")) }
}

/// Something the user should know about a backup. Stored as a code, so it is shown in the reader's language.
public struct BackupNote: Codable, Equatable, Hashable, Sendable {
    public enum Code: String, Sendable {
        case credentialsRemoved
        case contentLeftOut
        case addressesShortened
        case passwordsNotIncluded
        case extensionDataSkipped
        case websiteFilesNotFound
        case localFileSubscription
        case unknownContent
        case invalidOutbound
        case networkPinned
        case startPageKept
    }

    public var code: String
    public var names: [String]

    public init(_ code: Code, _ names: [String] = []) {
        self.code = code.rawValue
        self.names = names
    }

    /// `nil` for a code of a later version.
    public var message: String? {
        guard let code = Code(rawValue: code) else { return nil }
        let list = BackupError.list(names)
        switch code {
        case .credentialsRemoved: return L10n.text("已去掉登录信息、订阅地址和节点：%@。导入后需要重新填写，在那之前使用它们的环境无法联网。", list)
        case .contentLeftOut: return L10n.text("未加密的备份不包含环境备注、浏览历史、扩展和油猴脚本，因为其中可能有登录信息。")
        case .addressesShortened: return L10n.text("这些启动页签或个人收藏的网址里可能有登录信息，只保留了前面的部分：%@。", list)
        case .passwordsNotIncluded: return L10n.text("备份不包含这些代理的密码，导入后需要重新填写：%@。", list)
        case .extensionDataSkipped: return L10n.text("这些环境正在运行，没有备份它们的扩展数据：%@。", list)
        case .websiteFilesNotFound: return L10n.text("没有找到这些环境的本地存储和 IndexedDB 文件，只备份了 Cookie：%@。", list)
        case .localFileSubscription: return L10n.text("这些订阅读取本机上的文件，备份只包含已有的节点：%@。", list)
        case .unknownContent: return L10n.text("这个版本的 Safarier 不认识备份里的这些内容，会忽略它们：%@。", list)
        case .invalidOutbound: return L10n.text("这些环境的自定义出站不受支持，修改前无法启动：%@。", list)
        case .networkPinned: return L10n.text("这些环境锁定了某个网络接口，换到另一台 Mac 后需要重新选择：%@。", list)
        case .startPageKept: return L10n.text("保留现有的起始页设置，没有使用备份里的。")
        }
    }
}
