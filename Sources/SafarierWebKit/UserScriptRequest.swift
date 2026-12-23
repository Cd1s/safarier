import CFNetwork
import Darwin
import Foundation
import SafarierCore
import WebKit

/// Rules for the requests userscripts send through the native bridge (`GM_xmlhttpRequest`). They run in `URLSession`,
/// outside WebKit, so none of WebKit's own checks (schemes, content rules) apply to them.
enum UserScriptRequestPolicy {
    enum Refusal: Error, Equatable, LocalizedError {
        case unsupportedScheme
        case invalidRequest
        case localNetwork(String)
        case notConnectable(String)
        case tooLarge(Int)
        case tooManyRequests
        case cancelled

        var errorDescription: String? {
            switch self {
            case .unsupportedScheme: return "Only http and https addresses are allowed"
            case .invalidRequest: return "The request method, address or headers are not valid"
            case .localNetwork(let host):
                return "\(host) is a local network address. The script has to name it in @connect, or the environment has to allow local network access"
            case .notConnectable(let host):
                return "Refused to connect to \(host): it is not in the script's @connect list and the user did not allow it"
            case .tooLarge(let limit): return "The response is larger than \(limit / 1_048_576) MB"
            case .tooManyRequests: return "The script has too many requests waiting"
            case .cancelled: return "ABORTED"
            }
        }
    }

    /// `URLSession` also serves `file:`, `data:` and `ftp:`; a script gets web addresses only.
    static func isWebAddress(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host else { return false }
        return (scheme == "http" || scheme == "https") && !host.isEmpty
    }

    enum Verdict: Equatable {
        case allow
        case ask
        case refuse(Refusal)
    }

    /// What a decision about `origin` is stored under and what the user is asked about. `resolvesToLocal`: a name that
    /// leads to a local address.
    static func decisionKey(_ origin: UserScriptOrigin, resolvesToLocal: Bool) -> String {
        resolvesToLocal || LocalNetworkGuard.isLocal(host: origin.host) ? origin.text : origin.host
    }

    /// `isLocal` is only true in an environment that blocks the local network.
    static func verdict(
        origin: UserScriptOrigin,
        page: UserScriptOrigin?,
        isLocal: Bool,
        list: UserScriptConnectList,
        decisions: [String: UserScriptConnectDecision]
    ) -> Verdict {
        let host = origin.host
        // A page can already reach its own host. On a local address every port is another program (or, behind one name,
        // another device), so there only the page's own origin counts.
        if isLocal ? origin == page : host == page?.host { return .allow }
        let key = decisionKey(origin, resolvesToLocal: isLocal)
        if decisions[key] == .deny { return .refuse(.notConnectable(key)) }
        if isLocal {
            // Neither `*` nor "allow every host" covers local addresses: the script has to say which one it talks to.
            guard list.names(host) else { return .refuse(.localNetwork(host)) }
            return decisions[key] == .allow ? .allow : .ask
        }
        if list.names(host) || decisions[key] == .allow { return .allow }
        if list.declaresAll, decisions[UserScriptConnectStore.allHosts] == .allow { return .allow }
        return .ask
    }

    /// The bytes RFC 9110 allows in a method or header name.
    private static let token = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { token.contains($0) }
    }

    /// Page data often ends up in header values; a line break there would start another header.
    static func isHeaderValue(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0 != "\r" && $0 != "\n" && $0 != "\0" }
    }

    /// Addresses `host` resolves to in this process, without blocking the main thread.
    static func resolve(_ host: String) async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo()
                hints.ai_socktype = SOCK_STREAM
                var list: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host, nil, &hints, &list) == 0 else { return continuation.resume(returning: []) }
                defer { freeaddrinfo(list) }
                var addresses: [String] = []
                var next = list
                while let info = next {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                        addresses.append(String(cString: buffer))
                    }
                    next = info.pointee.ai_next
                }
                continuation.resume(returning: addresses)
            }
        }
    }

    /// Header names the network stack sets itself, or that would point the request somewhere else.
    private static let reservedHeaders: Set<String> = [
        "host", "content-length", "connection", "keep-alive", "transfer-encoding", "te", "trailer", "upgrade", "expect",
        "proxy-authorization", "proxy-connection",
    ]

    /// Builds the request a script described. `nil` when a part of it is not valid HTTP.
    static func makeRequest(url: URL, payload: [String: Any]) -> URLRequest? {
        let method = (payload["method"] as? String ?? "GET").uppercased()
        guard isToken(method), !["CONNECT", "TRACE", "TRACK"].contains(method) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let milliseconds = payload["timeout"] as? Double, milliseconds > 0 {
            request.timeoutInterval = max(1, milliseconds / 1000)
        } else {
            request.timeoutInterval = 30
        }
        for (name, value) in payload["headers"] as? [String: Any] ?? [:] {
            let text = value as? String ?? "\(value)"
            guard isToken(name), isHeaderValue(text) else { return nil }
            if !reservedHeaders.contains(name.lowercased()) { request.setValue(text, forHTTPHeaderField: name) }
        }
        if let text = payload["data"] as? String {
            request.httpBody = Data(text.utf8)
        } else if let encoded = payload["dataBase64"] as? String {
            guard let body = Data(base64Encoded: encoded) else { return nil }
            request.httpBody = body
        }
        // What XMLHttpRequest and fetch send; URLSession would call every body a form.
        if request.httpBody != nil, request.value(forHTTPHeaderField: "Content-Type") == nil {
            let type = payload["contentType"] as? String ?? ""
            request.setValue(type.isEmpty || !isHeaderValue(type) ? "text/plain;charset=UTF-8" : type, forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    static func isSameOrigin(_ left: URL?, _ right: URL?) -> Bool {
        func origin(_ url: URL?) -> String {
            let scheme = url?.scheme?.lowercased() ?? ""
            return "\(scheme)://\(url?.host?.lowercased() ?? ""):\(url?.port ?? (scheme == "https" ? 443 : 80))"
        }
        return origin(left) == origin(right)
    }

    /// A redirect to another origin does not take along what the script set for the first one.
    static func withoutCredentials(_ request: URLRequest) -> URLRequest {
        var request = request
        for name in ["Authorization", "Cookie"] { request.setValue(nil, forHTTPHeaderField: name) }
        return request
    }

    /// The text of an answer in the encoding it states, `overrideMimeType` first, else UTF-8.
    static func text(_ body: Data, response: HTTPURLResponse, overrideMimeType: String?) -> String {
        let stated = overrideMimeType.flatMap { type in
            type.range(of: "charset=", options: .caseInsensitive).map {
                type[$0.upperBound...].prefix { $0 != ";" }.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            }
        } ?? response.textEncodingName
        if let stated, stated.lowercased() != "utf-8" {
            let encoding = CFStringConvertIANACharSetNameToEncoding(stated as CFString)
            if encoding != kCFStringEncodingInvalidId,
               let text = String(data: body, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))) { return text }
        }
        return String(decoding: body, as: UTF8.self)
    }

    /// The system proxy handles `url`, so names are not resolved on this Mac, and must not be: that would leak them.
    static func usesSystemProxy(_ url: URL) -> Bool {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue(),
              let proxies = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue() as? [[String: Any]],
              let kind = proxies.first?[kCFProxyTypeKey as String] as? String else { return false }
        return kind != (kCFProxyTypeNone as String)
    }
}

/// One script's question to the user: may it contact this host, or this port of a local address?
public struct UserScriptConnectRequest {
    public let scriptID: UUID
    public let scriptName: String
    /// A local address with its scheme and port (`http://127.0.0.1:6800`), otherwise only the host.
    public let host: String
    /// The page the script runs in.
    public let pageHost: String?
    /// The host is this Mac or in the local network.
    public let isLocal: Bool
    /// The script declares `@connect *`, so allowing every host at once is offered.
    public let offersAllHosts: Bool
    public private(set) weak var webView: WKWebView?
}

public enum UserScriptConnectAnswer: Equatable, Sendable {
    case allowOnce
    case allowAlways
    case allowAllHosts
    case deny
    /// The question went away without an answer. Refuses this request and asks again next time.
    case dismissed
}

/// The local addresses one request may get an answer from.
final class UserScriptApprovedHosts: @unchecked Sendable {
    private let lock = NSLock()
    private var origins: [UserScriptOrigin] = []

    func insert(_ origin: UserScriptOrigin) { lock.lock(); origins.append(origin); lock.unlock() }
    func contains(_ url: URL) -> Bool {
        guard let origin = UserScriptOrigin(url) else { return false }
        lock.lock(); defer { lock.unlock() }
        return origins.contains(origin)
    }
}

/// One running transfer. Its callbacks arrive on the session's serial queue.
final class UserScriptTransfer: @unchecked Sendable {
    struct Answer {
        let response: HTTPURLResponse
        let body: Data
    }

    typealias Redirect = @Sendable (HTTPURLResponse, URLRequest) async -> Result<URLRequest, UserScriptRequestPolicy.Refusal>

    private let lock = NSLock()
    private let limit: Int
    private let redirect: Redirect
    /// Whether an answer for this request, sent by this address, may be handed to the script.
    private let accepts: @Sendable (_ remoteAddress: String, _ url: URL?) -> Bool
    private var body = Data()
    private var response: HTTPURLResponse?
    private var refusal: UserScriptRequestPolicy.Refusal?
    private var completion: ((Result<Answer, any Error>) -> Void)?

    init(
        limit: Int,
        accepts: @escaping @Sendable (String, URL?) -> Bool,
        redirect: @escaping Redirect,
        completion: @escaping (Result<Answer, any Error>) -> Void
    ) {
        self.limit = limit
        self.accepts = accepts
        self.redirect = redirect
        self.completion = completion
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// The first reason wins; the cancelled task then ends with it.
    func refuse(_ reason: UserScriptRequestPolicy.Refusal, task: URLSessionTask) {
        locked { if refusal == nil { refusal = reason } }
        task.cancel()
    }

    func follow(_ response: HTTPURLResponse, _ request: URLRequest, task: URLSessionTask, completionHandler: @escaping (URLRequest?) -> Void) {
        Task {
            switch await redirect(response, request) {
            case .success(let next): completionHandler(next)
            case .failure(let reason):
                refuse(reason, task: task)
                completionHandler(nil)
            }
        }
    }

    func receive(_ response: URLResponse, task: URLSessionTask) -> Bool {
        guard let http = response as? HTTPURLResponse else {
            refuse(.unsupportedScheme, task: task)
            return false
        }
        // The answer to HEAD states a length without sending anything.
        guard http.expectedContentLength <= Int64(limit) || task.currentRequest?.httpMethod == "HEAD" else {
            refuse(.tooLarge(limit), task: task)
            return false
        }
        locked { self.response = http }
        return true
    }

    func receive(_ data: Data, task: URLSessionTask) {
        // Counts decoded bytes, so a small compressed answer cannot grow without limit either.
        let fits = locked { () -> Bool in
            guard body.count + data.count <= limit else { body = Data(); return false }
            body.append(data)
            return true
        }
        if !fits { refuse(.tooLarge(limit), task: task) }
    }

    func collect(_ metrics: URLSessionTaskMetrics) {
        for hop in metrics.transactionMetrics where !hop.isProxyConnection {
            guard let address = hop.remoteAddress, !accepts(address, hop.request.url) else { continue }
            let host = hop.request.url.flatMap { UserScriptHost.canonical(of: $0) } ?? address
            locked { if refusal == nil { refusal = .localNetwork(host) } }
        }
    }

    func finish(_ error: (any Error)?) {
        let (completion, result) = locked { () -> (((Result<Answer, any Error>) -> Void)?, Result<Answer, any Error>) in
            let done = self.completion
            self.completion = nil
            if let refusal { return (done, .failure(refusal)) }
            if let error { return (done, .failure(error)) }
            guard let response else { return (done, .failure(URLError(.badServerResponse))) }
            return (done, .success(Answer(response: response, body: body)))
        }
        completion?(result)
    }
}

/// Routes the session's callbacks to the transfer they belong to.
final class UserScriptSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var transfers: [Int: UserScriptTransfer] = [:]

    func start(_ task: URLSessionTask, transfer: UserScriptTransfer) {
        lock.lock()
        transfers[task.taskIdentifier] = transfer
        lock.unlock()
        task.resume()
    }

    private func transfer(for task: URLSessionTask) -> UserScriptTransfer? {
        lock.lock(); defer { lock.unlock() }
        return transfers[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        guard let transfer = transfer(for: task) else { return completionHandler(nil) }
        transfer.follow(response, request, task: task, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(transfer(for: dataTask)?.receive(response, task: dataTask) == true ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        transfer(for: dataTask)?.receive(data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        transfer(for: task)?.collect(metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let transfer = transfers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        transfer?.finish(error)
    }
}
