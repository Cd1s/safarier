import AppKit
import WebKit
import SafarierWebKit

/// Files an agent named on its command line, for the one file chooser that its click opens. The page never picks a path:
/// it gets these files or nothing, and any other chooser goes to the person as usual.
@MainActor
final class AgentUpload {
    let files: [URL]
    /// The frame in which the agent clicked; nil is the main one.
    private let frame: WebPageFrame?
    private(set) var outcome: Result<Void, Error>?

    init(paths: [String], frame: WebPageFrame?) throws {
        guard !paths.isEmpty else { throw AgentPageError("Name at least one file") }
        files = try paths.map { path in
            guard path.hasPrefix("/") else { throw AgentPageError("Not an absolute path: \(path)") }
            guard FileManager.default.fileExists(atPath: path) else { throw AgentPageError("File not found: \(path)") }
            guard FileManager.default.isReadableFile(atPath: path) else { throw AgentPageError("Safarier cannot read this file: \(path)") }
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        self.frame = frame
    }

    func isFor(_ info: WKFrameInfo) -> Bool {
        guard let frame else { return info.isMainFrame }
        return WebPageFrames.handle(of: info).map { frame.handle.isEqual($0) } ?? !info.isMainFrame
    }

    /// The files for the chooser, or nil with a reason in `outcome` when the page does not take them.
    func answer(allowsMultiple: Bool, allowsDirectories: Bool) -> [URL]? {
        if files.count > 1, !allowsMultiple {
            outcome = .failure(AgentPageError("The page takes only one file here"))
        } else if !allowsDirectories, let folder = files.first(where: \.hasDirectoryPath) {
            outcome = .failure(AgentPageError("The page takes files, not folders: \(folder.path)"))
        } else {
            outcome = .success(())
            return files
        }
        return nil
    }
}
