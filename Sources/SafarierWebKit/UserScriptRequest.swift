import Foundation

/// Rules for the requests userscripts send through the native bridge (`GM_xmlhttpRequest`). They run in `URLSession`,
/// outside WebKit, so none of WebKit's own checks apply to them.
enum UserScriptRequestPolicy {
    enum Refusal: Error, Equatable, LocalizedError {
        case unsupportedScheme

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme: return "Only http and https addresses are allowed"
            }
        }
    }

    /// `URLSession` also serves `file:`, `data:` and `ftp:`; a script gets web addresses only.
    static func isWebAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host else { return false }
        return (scheme == "http" || scheme == "https") && !host.isEmpty
    }
}

/// Watches one request: every redirect has to pass the same check as the first address.
final class UserScriptRequestDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var storedRefusal: UserScriptRequestPolicy.Refusal?

    /// Why the request was stopped, when it was stopped here.
    var refusal: UserScriptRequestPolicy.Refusal? {
        lock.lock(); defer { lock.unlock() }
        return storedRefusal
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, UserScriptRequestPolicy.isWebAddress(url) else {
            lock.lock(); storedRefusal = .unsupportedScheme; lock.unlock()
            // Without the cancel, the task would end successfully with the redirect itself as its answer.
            completionHandler(nil)
            task.cancel()
            return
        }
        completionHandler(request)
    }
}
