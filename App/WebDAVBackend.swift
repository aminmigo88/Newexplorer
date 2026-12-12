import CryptoKit
import Darwin
import Foundation
import Network
import Security
import SwiftUI
import UIKit

// MARK: - Auth, Settings & Capabilities

enum WebDAVAuthKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case token
    case basic
    case none

    var id: String { rawValue }

    var title: String {
        switch self {
        case .token: return "Companion Token"
        case .basic: return "Username & Password"
        case .none: return "No Authentication"
        }
    }
}

enum WebDAVAuth: Sendable, Equatable {
    case none
    case token(String)
    case basic(username: String, password: String)

    var kind: WebDAVAuthKind {
        switch self {
        case .none: return .none
        case .token: return .token
        case .basic: return .basic
        }
    }

    var username: String {
        if case let .basic(u, _) = self { return u }
        return ""
    }

    var secret: String {
        switch self {
        case .none: return ""
        case let .token(t): return t
        case let .basic(_, p): return p
        }
    }

    var authorizationHeader: String? {
        switch self {
        case .none:
            return nil
        case let .token(t):
            let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : "Bearer \(trimmed)"
        case let .basic(u, p):
            let raw = "\(u):\(p)"
            return "Basic " + Data(raw.utf8).base64EncodedString()
        }
    }
}

enum WebDAVTransportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto
    case standard

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "Auto (Fast Companion)"
        case .standard: return "Standard WebDAV"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: return "Fast Companion"
        case .standard: return "Standard WebDAV"
        }
    }

    var detail: String {
        switch self {
        case .auto:
            return "Automatically uses 4-stream parallel downloads/uploads, JSON listing, server-side search and SHA-256 when connected to NewExplorer Companion; falls back to standard RFC 4918 WebDAV on any other server."
        case .standard:
            return "Forces standard single-stream RFC 4918 WebDAV (PROPFIND/GET/PUT) for direct speed comparison or third-party servers."
        }
    }
}

@MainActor
final class WebDAVSettings: ObservableObject {
    static let shared = WebDAVSettings()
    nonisolated static let modeKey = "webdavTransportMode.v1"

    private let defaults: UserDefaults
    @Published var mode: WebDAVTransportMode {
        didSet { defaults.set(mode.rawValue, forKey: Self.modeKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        mode = Self.currentMode(defaults: defaults)
    }

    nonisolated static func currentMode(defaults: UserDefaults = .standard) -> WebDAVTransportMode {
        guard let raw = defaults.string(forKey: modeKey), let saved = WebDAVTransportMode(rawValue: raw) else {
            return .auto
        }
        return saved
    }
}

struct WebDAVCapabilities: Sendable, Equatable {
    var isCompanion: Bool = false
    var companionVersion: String? = nil
    var serverHostname: String? = nil
    var rootName: String? = nil
    var maxStreams: Int = 1
    var chunkSize: Int = 4 * 1024 * 1024
    var supportsRanges: Bool = false
    var supportsFastList: Bool = false
    var supportsRangeDownload: Bool = false
    var supportsChunkedUpload: Bool = false
    var supportsSearch: Bool = false
    var supportsMeasure: Bool = false
    var supportsSHA256: Bool = false
    /// The PC sends its own thumbnails (NewExplorer Companion on Windows, `/_nx/v1/thumb`).
    var supportsThumbnails: Bool = false
    /// The PC Companion takes a newer version of itself over the USB cable (`/_nx/v1/companion/update`).
    var supportsSelfUpdate: Bool = false

    var summaryText: String {
        if isCompanion {
            let ver = companionVersion.map { " v\($0)" } ?? ""
            return "NewExplorer Companion\(ver) · \(maxStreams)-stream fast mode"
        }
        return "Standard WebDAV (RFC 4918)"
    }
}

// MARK: - TLS Self-Signed TOFU Verification

struct WebDAVCertificateChallenge: Error, LocalizedError, Sendable {
    let host: String
    let port: Int
    let fingerprint: String
    let previousFingerprint: String?

    var isMismatch: Bool { previousFingerprint != nil && previousFingerprint != fingerprint }

    var errorDescription: String? {
        if isMismatch {
            return "The HTTPS certificate for \(host):\(port) has changed (SHA-256: \(fingerprint))."
        }
        return "Untrusted HTTPS certificate for \(host):\(port) (SHA-256: \(fingerprint))."
    }
}

private final class StreamingDownloadState: @unchecked Sendable {
    private let lock = NSLock()
    let localURL: URL
    let meter: TransferMeter?
    let completion: (Result<(HTTPURLResponse, Int64), Error>) -> Void
    private var response: HTTPURLResponse?
    private var fileDescriptor: Int32 = -1
    private var bytesWritten: Int64 = 0
    private var failed: Error?
    private var finished = false

    init(localURL: URL, meter: TransferMeter?, completion: @escaping (Result<(HTTPURLResponse, Int64), Error>) -> Void) {
        self.localURL = localURL
        self.meter = meter
        self.completion = completion
    }

    func receiveResponse(_ http: HTTPURLResponse) -> Bool {
        lock.withLock {
            response = http
            guard (200...299).contains(http.statusCode) else {
                failed = WebDAVSession.httpError(for: http, data: nil)
                return false
            }
            if meter?.isCancelled == true {
                failed = CancellationError()
                return false
            }
            let fd = Darwin.open(localURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else {
                failed = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                return false
            }
            fileDescriptor = fd
            return true
        }
    }

    func receiveData(_ data: Data) -> Bool {
        lock.withLock {
            guard failed == nil, !finished, fileDescriptor >= 0 else { return false }
            if meter?.isCancelled == true {
                failed = CancellationError()
                return false
            }
            do {
                try data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = Darwin.write(fileDescriptor, base.advanced(by: written), raw.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                        }
                        written += n
                    }
                }
                let count = Int64(data.count)
                bytesWritten += count
                meter?.add(count)
                return true
            } catch {
                failed = error
                return false
            }
        }
    }

    func complete(error: Error?, certChallenge: WebDAVCertificateChallenge?) {
        let outcome: Result<(HTTPURLResponse, Int64), Error>? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            if fileDescriptor >= 0 {
                Darwin.fsync(fileDescriptor)
                Darwin.close(fileDescriptor)
                fileDescriptor = -1
            }

            if let certChallenge {
                try? Files.fm.removeItem(at: localURL)
                return .failure(certChallenge)
            }
            if let prior = failed {
                try? Files.fm.removeItem(at: localURL)
                return .failure(prior)
            }
            if let error {
                try? Files.fm.removeItem(at: localURL)
                return .failure(meter?.isCancelled == true ? CancellationError() : error)
            }
            if meter?.isCancelled == true {
                try? Files.fm.removeItem(at: localURL)
                return .failure(CancellationError())
            }
            guard let response else {
                try? Files.fm.removeItem(at: localURL)
                return .failure(ExplorerError("Unexpected non-HTTP response from WebDAV server."))
            }
            return .success((response, bytesWritten))
        }
        if let outcome { completion(outcome) }
    }
}

private final class WebDAVSessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate, @unchecked Sendable {
    private let pinnedCertSHA256: String?
    private let lock = NSLock()
    private var lastChallenge: WebDAVCertificateChallenge?
    private var uploadProgressHandlers: [Int: @Sendable (Int64, Int64) -> Void] = [:]
    private var streamDownloads: [Int: StreamingDownloadState] = [:]

    init(pinnedCertSHA256: String?) {
        self.pinnedCertSHA256 = pinnedCertSHA256?.uppercased()
    }

    func consumeCertificateChallenge() -> WebDAVCertificateChallenge? {
        lock.withLock {
            let c = lastChallenge
            lastChallenge = nil
            return c
        }
    }

    func registerUploadProgress(taskID: Int, handler: @escaping @Sendable (Int64, Int64) -> Void) {
        lock.withLock { uploadProgressHandlers[taskID] = handler }
    }

    func unregisterUploadProgress(taskID: Int) {
        _ = lock.withLock { uploadProgressHandlers.removeValue(forKey: taskID) }
    }

    func registerStreamDownload(taskID: Int, state: StreamingDownloadState) {
        lock.withLock { streamDownloads[taskID] = state }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        let handler = lock.withLock { uploadProgressHandlers[task.taskIdentifier] }
        handler?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = lock.withLock({ streamDownloads[dataTask.taskIdentifier] }) else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        completionHandler(state.receiveResponse(http) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = lock.withLock({ streamDownloads[dataTask.taskIdentifier] }) else { return }
        if !state.receiveData(data) {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let state = lock.withLock { streamDownloads.removeValue(forKey: task.taskIdentifier) }
        guard let state else { return }
        let cert = error != nil ? consumeCertificateChallenge() : nil
        state.complete(error: error, certChallenge: cert)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            return (.performDefaultHandling, nil)
        }
        // Standard trusted CA succeeds immediately.
        var trustError: CFError?
        if SecTrustEvaluateWithError(trust, &trustError) {
            return (.useCredential, URLCredential(trust: trust))
        }
        // Untrusted / self-signed certificate: require explicit TOFU SHA-256 pin match.
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return (.cancelAuthenticationChallenge, nil)
        }
        let der = SecCertificateCopyData(leaf) as Data
        let fp = Self.formatFingerprint(SHA256.hash(data: der))
        if let pinned = pinnedCertSHA256, !pinned.isEmpty, pinned == fp {
            return (.useCredential, URLCredential(trust: trust))
        }
        let host = challenge.protectionSpace.host
        let port = challenge.protectionSpace.port
        let certChallenge = WebDAVCertificateChallenge(
            host: host,
            port: port,
            fingerprint: fp,
            previousFingerprint: pinnedCertSHA256?.isEmpty == false ? pinnedCertSHA256 : nil
        )
        lock.withLock { lastChallenge = certChallenge }
        return (.cancelAuthenticationChallenge, nil)
    }

    static func formatFingerprint(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02X", $0) }.joined(separator: ":")
    }
}

// MARK: - Keychain & Saved WebDAV Servers

struct SavedWebDAVServer: Codable, Hashable, Identifiable, Sendable {
    let urlString: String
    let authKind: WebDAVAuthKind
    let username: String
    var displayName: String? = nil
    var pinnedCertSHA256: String? = nil
    var isCompanion: Bool = false

    var id: String {
        "\(urlString.lowercased())|\(authKind.rawValue)|\(username.lowercased())"
    }

    var title: String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let url = URL(string: urlString), let host = url.host {
            let trimmedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmedPath.isEmpty ? host : "\(host)/\(trimmedPath)"
        }
        return urlString
    }
}

@MainActor
final class SavedWebDAVServers: ObservableObject {
    static let shared = SavedWebDAVServers()
    nonisolated static let storeKey = "savedWebDAVServers.v1"

    private let defaults: UserDefaults
    @Published private(set) var all: [SavedWebDAVServer] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storeKey),
           let list = try? JSONDecoder().decode([SavedWebDAVServer].self, from: data) {
            var seen = Set<String>()
            all = list.filter { seen.insert($0.id).inserted }
        }
    }

    @discardableResult
    func remember(_ server: SavedWebDAVServer, auth: WebDAVAuth) -> Bool {
        let stored: Bool
        switch auth {
        case .none:
            KeychainStore.webDAV.remove(account: server.id)
            stored = true
        case let .token(t):
            stored = KeychainStore.webDAV.set(t, account: server.id)
        case let .basic(_, p):
            stored = KeychainStore.webDAV.set(p, account: server.id)
        }
        all.removeAll { $0.id == server.id }
        all.append(server)
        all.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        persist()
        return stored
    }

    func auth(for server: SavedWebDAVServer) -> WebDAVAuth? {
        switch server.authKind {
        case .none:
            return WebDAVAuth.none
        case .token:
            guard let tok = KeychainStore.webDAV.get(account: server.id), !tok.isEmpty else { return nil }
            return .token(tok)
        case .basic:
            guard let pw = KeychainStore.webDAV.get(account: server.id) else { return nil }
            return .basic(username: server.username, password: pw)
        }
    }

    func forget(_ server: SavedWebDAVServer) {
        KeychainStore.webDAV.remove(account: server.id)
        all.removeAll { $0.id == server.id }
        persist()
    }

    func match(_ session: WebDAVSession) -> SavedWebDAVServer? {
        all.first {
            $0.urlString.caseInsensitiveCompare(session.baseURLString) == .orderedSame
                && $0.authKind == session.auth.kind
                && $0.username.caseInsensitiveCompare(session.auth.username) == .orderedSame
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(all) {
            defaults.set(data, forKey: Self.storeKey)
        }
    }
}

// MARK: - RFC 4918 WebDAV XML Parser

final class WebDAVXMLParser: NSObject, XMLParserDelegate {
    private struct RawResponse {
        var href: String = ""
        var isCollection: Bool = false
        var contentLength: Int64? = nil
        var modified: Date? = nil
        var displayName: String? = nil
    }

    private var responses: [RawResponse] = []
    private var currentResponse: RawResponse?
    private var inPropstat = false
    private var propstatStatus = ""
    private var propstatIsCollection = false
    private var propstatContentLength: Int64?
    private var propstatModified: Date?
    private var propstatDisplayName: String?
    private var inResourceType = false
    private var textBuffer = ""

    static func parse(data: Data, requestedPath: String, basePath: String) throws -> [Entry] {
        let delegate = WebDAVXMLParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else {
            throw ExplorerError("Could not read the WebDAV folder listing.")
        }

        let normBase = WebDAVSession.normalizePath(basePath)
        let normReq = WebDAVSession.normalizePath(requestedPath)
        let fullReq: String = {
            if normBase == "/" { return normReq }
            if normReq == "/" { return normBase }
            return normBase + normReq
        }()

        var entries: [Entry] = []
        var seen = Set<String>()
        for row in delegate.responses {
            guard !row.href.isEmpty else { continue }
            let rawPath: String
            if let u = URL(string: row.href), u.scheme != nil {
                rawPath = u.path
            } else {
                rawPath = row.href.removingPercentEncoding ?? row.href
            }
            let normHref = WebDAVSession.normalizePath(rawPath)
            // Skip the directory itself.
            if normHref == fullReq || normHref == normReq { continue }
            // Extract immediate child name.
            let name = (normHref as NSString).lastPathComponent
            guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".NX-"),
                  (try? safeName(name)) != nil else { continue }
            guard seen.insert(name).inserted else { continue }
            entries.append(Entry(
                id: name,
                name: name,
                isFolder: row.isCollection,
                bytes: row.isCollection ? nil : row.contentLength,
                date: row.modified
            ))
        }
        return entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = elementName.lowercased()
        textBuffer = ""
        switch local {
        case "response":
            currentResponse = RawResponse()
        case "propstat":
            inPropstat = true
            propstatStatus = ""
            propstatIsCollection = false
            propstatContentLength = nil
            propstatModified = nil
            propstatDisplayName = nil
        case "resourcetype":
            inResourceType = true
        case "collection":
            if inResourceType { propstatIsCollection = true }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = elementName.lowercased()
        let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch local {
        case "href":
            if currentResponse != nil && !inPropstat {
                currentResponse?.href = text
            }
        case "status":
            if inPropstat { propstatStatus = text }
        case "getcontentlength":
            if inPropstat, let n = Int64(text) { propstatContentLength = n }
        case "getlastmodified":
            if inPropstat, let d = Self.parseDate(text) { propstatModified = d }
        case "displayname":
            if inPropstat, !text.isEmpty { propstatDisplayName = text }
        case "resourcetype":
            inResourceType = false
        case "propstat":
            let ok = propstatStatus.isEmpty || propstatStatus.contains(" 200")
            if ok {
                if propstatIsCollection { currentResponse?.isCollection = true }
                if let len = propstatContentLength { currentResponse?.contentLength = len }
                if let mod = propstatModified { currentResponse?.modified = mod }
                if let dn = propstatDisplayName { currentResponse?.displayName = dn }
            }
            inPropstat = false
        case "response":
            if let resp = currentResponse { responses.append(resp) }
            currentResponse = nil
        default:
            break
        }
        textBuffer = ""
    }

    static func parseDate(_ raw: String) -> Date? {
        let rfc1123 = DateFormatter()
        rfc1123.locale = Locale(identifier: "en_US_POSIX")
        rfc1123.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ] {
            rfc1123.dateFormat = fmt
            if let d = rfc1123.date(from: raw) { return d }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: raw) { return d }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: raw)
    }
}

// MARK: - Companion JSON Models

private struct CompanionUpdateReplyJSON: Decodable {
    let ok: Bool?
    let version: String?
    let restarting: Bool?
}

private struct CompanionCapsJSON: Decodable {
    let protocolVersion: Int?
    let version: String?
    let hostname: String?
    let root_name: String?
    let max_streams: Int?
    let chunk_size: Int?
    let features: [String]?

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case version, hostname, root_name, max_streams, chunk_size, features
    }
}

private struct CompanionListJSON: Decodable {
    struct Row: Decodable {
        let name: String
        let is_dir: Bool
        let size: Int64
        let mtime: Double?
    }
    let entries: [Row]
}

private struct CompanionStatJSON: Decodable {
    let name: String
    let path: String
    let is_dir: Bool
    let size: Int64
    let mtime: Double?
    let sha256: String?
}

private struct CompanionMeasureJSON: Decodable {
    let bytes: Int64
    let files: Int
    let folders: Int
}

private struct CompanionSearchJSON: Decodable {
    struct Hit: Decodable {
        let name: String
        let parent: String
        let is_dir: Bool
        let size: Int64
        let mtime: Double?
    }
    let results: [Hit]
}

private struct CompanionUploadInitJSON: Decodable {
    let id: String
    let chunk_size: Int
    let max_streams: Int?
}

private struct CompanionUploadCommitJSON: Decodable {
    let ok: Bool
    let size: Int64
    let sha256: String
}

// MARK: - WebDAV Benchmark Result

struct WebDAVBenchmarkResult: Sendable {
    let bytes: Int64
    let uploadSeconds: TimeInterval
    let downloadSeconds: TimeInterval
    let mode: WebDAVTransportMode
    let usedCompanionFast: Bool
    let diagnostics: String

    var uploadRate: Double { Double(bytes) / max(uploadSeconds, 0.001) }
    var downloadRate: Double { Double(bytes) / max(downloadSeconds, 0.001) }
}

// MARK: - WebDAV Session (Standard RFC 4918 + Automatic Fast Companion Extensions)

final class WebDAVSession: @unchecked Sendable {
    let baseURL: URL
    let baseURLString: String
    let basePath: String
    let auth: WebDAVAuth
    let pinnedCertSHA256: String?
    let displayName: String
    let capabilities: WebDAVCapabilities

    private let urlSession: URLSession
    private let delegate: WebDAVSessionDelegate
    private let sessionLock = NSLock()
    private var isDisconnected = false

    private init(baseURL: URL, baseURLString: String, auth: WebDAVAuth,
                 pinnedCertSHA256: String?, displayName: String,
                 capabilities: WebDAVCapabilities, urlSession: URLSession,
                 delegate: WebDAVSessionDelegate) {
        self.baseURL = baseURL
        self.baseURLString = baseURLString
        self.basePath = Self.normalizePath(baseURL.path)
        self.auth = auth
        self.pinnedCertSHA256 = pinnedCertSHA256
        self.displayName = displayName
        self.capabilities = capabilities
        self.urlSession = urlSession
        self.delegate = delegate
    }

    deinit {
        disconnect()
    }

    // MARK: Path Helpers

    /// A Companion's answer to plain HTTP over Wi-Fi: 426 Upgrade Required, marked as the Companion's.
    static func companionWantsHTTPS(_ response: HTTPURLResponse, url: URL) -> Bool {
        response.statusCode == 426
            && url.scheme?.lowercased() == "http"
            && response.value(forHTTPHeaderField: "X-NewExplorer-Companion") == "1"
    }

    static func canonicalBaseURL(_ rawInput: String) throws -> (url: URL, string: String) {
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ExplorerError("Enter a WebDAV or Companion URL (for example http://192.168.1.50:8088).")
        }
        if !trimmed.contains("://") {
            trimmed = "http://" + trimmed
        }
        guard var comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else {
            throw ExplorerError("Enter a valid http:// or https:// WebDAV URL.")
        }
        comps.scheme = scheme
        comps.query = nil
        comps.fragment = nil
        var path = comps.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        comps.path = path == "/" ? "" : path
        guard let url = comps.url else {
            throw ExplorerError("Enter a valid WebDAV URL.")
        }
        return (url, url.absoluteString)
    }

    static func normalizePath(_ path: String) -> String {
        let parts = path.split(separator: "/").filter { !$0.isEmpty && $0 != "." }
        return "/" + parts.joined(separator: "/")
    }

    static func samePath(_ a: String, _ b: String) -> Bool {
        normalizePath(a) == normalizePath(b)
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        let inner = normalizePath(path), outer = normalizePath(folder)
        return inner != outer && (outer == "/" || inner.hasPrefix(outer + "/"))
    }

    func child(_ base: String, _ name: String) -> String {
        let norm = Self.normalizePath(base)
        return norm == "/" ? "/" + name : norm + "/" + name
    }

    func sameServer(as other: WebDAVSession) -> Bool {
        if self === other { return true }
        return baseURLString.caseInsensitiveCompare(other.baseURLString) == .orderedSame
            && auth.kind == other.auth.kind
            && auth.username.caseInsensitiveCompare(other.auth.username) == .orderedSame
    }

    func itemURL(forPath path: String, trailingSlash: Bool = false) -> URL {
        let rel = Self.normalizePath(path)
        var url = baseURL
        for segment in rel.split(separator: "/").map(String.init) {
            url.appendPathComponent(segment, isDirectory: false)
        }
        if trailingSlash && !url.absoluteString.hasSuffix("/") {
            var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            comps?.percentEncodedPath += "/"
            if let withSlash = comps?.url { return withSlash }
        }
        return url
    }

    private func companionPath(_ path: String) -> String {
        let norm = Self.normalizePath(path)
        if basePath == "/" { return norm }
        if norm == "/" { return basePath }
        return basePath + norm
    }

    private func companionAPIURL(_ endpoint: String, queryItems: [URLQueryItem] = []) -> URL {
        var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        comps.path = "/_nx/v1/" + endpoint
        if !queryItems.isEmpty { comps.queryItems = queryItems }
        return comps.url!
    }

    var supportsTransferStatus: Bool {
        guard capabilities.isCompanion, let version = capabilities.companionVersion else { return false }
        return version.compare("1.0.42", options: .numeric) != .orderedAscending
    }

    /// Over Wi-Fi: a small request that tells NewExplorer Companion this iPhone still shows the PC,
    /// so the PC's "Your iPhone is browsing this PC" stays steady. Not sent over the USB cable.
    func companionPing() async {
        guard capabilities.isCompanion, !Self.isLoopbackHost(baseURL.host) else { return }
        let req = makeRequest(url: companionAPIURL("caps"), method: "GET", timeout: 5)
        _ = try? await sendData(req)
    }

    static func isLoopbackHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }

    func publishTransferStatus(_ query: [URLQueryItem]) async {
        guard supportsTransferStatus else { return }
        let url = companionAPIURL("transfer/status", queryItems: query)
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let encodedURL = components.url else { return }
        let req = makeRequest(url: encodedURL, method: "POST", timeout: 2)
        _ = try? await sendData(req)
    }

    private func makeRequest(url: URL, method: String, timeout: TimeInterval = 30) -> URLRequest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        if let hdr = auth.authorizationHeader {
            req.setValue(hdr, forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func sendData(_ req: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = TaskBox<URLSessionDataTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created: URLSessionDataTask? = autoreleasepool {
                    sessionLock.withLock {
                        guard !isDisconnected else { return nil }
                        let task = urlSession.dataTask(with: req) { [delegate] data, response, error in
                            autoreleasepool {
                                if let error {
                                    if let challenge = delegate.consumeCertificateChallenge() {
                                        continuation.resume(throwing: challenge)
                                    } else {
                                        continuation.resume(throwing: error)
                                    }
                                    return
                                }
                                guard let http = response as? HTTPURLResponse else {
                                    continuation.resume(throwing: ExplorerError("Unexpected non-HTTP response from WebDAV server."))
                                    return
                                }
                                continuation.resume(returning: (data ?? Data(), http))
                            }
                        }
                        taskHolder.set(task)
                        task.resume()
                        return task
                    }
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected."))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
    }

    private func sendUploadChunk(_ req: URLRequest, body: Data) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = TaskBox<URLSessionUploadTask>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let created: URLSessionUploadTask? = autoreleasepool {
                    sessionLock.withLock {
                        guard !isDisconnected else { return nil }
                        let task = urlSession.uploadTask(with: req, from: body) { [delegate] data, response, error in
                            autoreleasepool {
                                if let error {
                                    if let challenge = delegate.consumeCertificateChallenge() {
                                        continuation.resume(throwing: challenge)
                                    } else {
                                        continuation.resume(throwing: error)
                                    }
                                    return
                                }
                                guard let http = response as? HTTPURLResponse else {
                                    continuation.resume(throwing: ExplorerError("Unexpected non-HTTP response from WebDAV server."))
                                    return
                                }
                                continuation.resume(returning: (data ?? Data(), http))
                            }
                        }
                        taskHolder.set(task)
                        task.resume()
                        return task
                    }
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected."))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
    }

    static func shouldRetryChunkStatus(_ statusCode: Int) -> Bool {
        statusCode == 408 || statusCode == 500 || statusCode == 502 || statusCode == 503 || statusCode == 504
    }

    static func shouldRetryChunkError(_ error: Error) -> Bool {
        if error is CancellationError || error is WebDAVCertificateChallenge { return false }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                 .cannotFindHost, .notConnectedToInternet, .badServerResponse,
                 .zeroByteResource, .resourceUnavailable, .callIsActive:
                return true
            default:
                return false
            }
        }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            return ns.code == Int(ECONNRESET) || ns.code == Int(EPIPE) || ns.code == Int(ETIMEDOUT)
        }
        return false
    }

    private func runChunkWithRetry(
        allowed: ClosedRange<Int> = 200...299,
        maxAttempts: Int = 4,
        meter: TransferMeter?,
        operation: () async throws -> (Data, HTTPURLResponse)
    ) async throws -> (Data, HTTPURLResponse) {
        let backoffsNs: [UInt64] = [250_000_000, 750_000_000, 1_500_000_000]
        var attempt = 0
        while true {
            try meter?.check()
            try Task.checkCancellation()
            attempt += 1
            do {
                let (data, http) = try await operation()
                if allowed.contains(http.statusCode) {
                    return (data, http)
                }
                let err = Self.httpError(for: http, data: data)
                if attempt < maxAttempts && Self.shouldRetryChunkStatus(http.statusCode) {
                    let delay = backoffsNs[min(attempt - 1, backoffsNs.count - 1)]
                    try await Task.sleep(nanoseconds: delay)
                    continue
                }
                throw err
            } catch {
                if meter?.isCancelled == true || Task.isCancelled {
                    throw CancellationError()
                }
                let disconnected = sessionLock.withLock { isDisconnected }
                if !disconnected && attempt < maxAttempts && Self.shouldRetryChunkError(error) {
                    let delay = backoffsNs[min(attempt - 1, backoffsNs.count - 1)]
                    try await Task.sleep(nanoseconds: delay)
                    continue
                }
                throw error
            }
        }
    }

    static func httpError(for response: HTTPURLResponse, data: Data? = nil) -> Error {
        let body = data.flatMap { String(data: $0, encoding: .utf8) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch response.statusCode {
        case 401:
            return ExplorerError("Authentication failed (401). Check your token or username and password.")
        case 403:
            return ExplorerError(body.isEmpty ? "Access denied by server (403)." : body)
        case 404:
            return ExplorerError("Item not found on server (404).")
        case 409:
            return ExplorerError(body.isEmpty ? "Conflict on server (409). That name may already exist." : body)
        case 412:
            return ExplorerError("That name already exists on the server.")
        default:
            return ExplorerError(body.isEmpty ? "WebDAV server returned HTTP \(response.statusCode)." : "HTTP \(response.statusCode): \(body)")
        }
    }

    private static func checkHTTP(_ response: HTTPURLResponse, data: Data? = nil, allowed: ClosedRange<Int> = 200...299) throws {
        guard allowed.contains(response.statusCode) else {
            throw httpError(for: response, data: data)
        }
    }

    // MARK: Connect & Capability Detection

    static func connect(url rawURL: String, auth: WebDAVAuth,
                        pinnedCertSHA256: String? = nil,
                        displayName: String? = nil) async throws -> WebDAVSession {
        let (canonicalURL, canonicalString) = try canonicalBaseURL(rawURL)
        let delegate = WebDAVSessionDelegate(pinnedCertSHA256: pinnedCertSHA256)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 86400
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpShouldSetCookies = false
        let urlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)

        var caps = WebDAVCapabilities()
        let probeURL = canonicalURL.absoluteString.hasSuffix("/") ? canonicalURL : canonicalURL.appendingPathComponent("")
        var optReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        optReq.httpMethod = "OPTIONS"
        if let hdr = auth.authorizationHeader {
            optReq.setValue(hdr, forHTTPHeaderField: "Authorization")
        }

        let optResp: HTTPURLResponse
        var upgradeToHTTPS = false
        do {
            let (data, resp) = try await urlSession.data(for: optReq)
            guard let http = resp as? HTTPURLResponse else {
                urlSession.invalidateAndCancel()
                throw ExplorerError("The server did not return a valid HTTP response.")
            }
            // NewExplorer Companion 1.0.49 and later answers Wi-Fi requests only over HTTPS.
            upgradeToHTTPS = Self.companionWantsHTTPS(http, url: canonicalURL)
            // Some third-party WebDAV servers answer 405 to OPTIONS; verify via PROPFIND Depth: 0 if needed.
            if http.statusCode == 401 || http.statusCode == 403 {
                urlSession.invalidateAndCancel()
                try checkHTTP(http, data: data)
            }
            optResp = http
        } catch {
            urlSession.invalidateAndCancel()
            if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
            throw error
        }
        if upgradeToHTTPS, var secure = URLComponents(url: canonicalURL, resolvingAgainstBaseURL: false) {
            urlSession.invalidateAndCancel()
            secure.scheme = "https"
            guard let secureURL = secure.url else { throw ExplorerError("Enter a valid WebDAV URL.") }
            return try await connect(url: secureURL.absoluteString, auth: auth,
                                     pinnedCertSHA256: pinnedCertSHA256, displayName: displayName)
        }

        let acceptRanges = (optResp.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased()
        caps.supportsRanges = acceptRanges.contains("bytes")

        let companionFlag = optResp.value(forHTTPHeaderField: "X-NewExplorer-Companion")
        if companionFlag == "1" {
            caps.isCompanion = true
            caps.companionVersion = optResp.value(forHTTPHeaderField: "X-NewExplorer-Version")
            let rawFeatures = (optResp.value(forHTTPHeaderField: "X-NewExplorer-Capabilities") ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let set = Set(rawFeatures)
            caps.supportsFastList = set.contains("fast-list")
            caps.supportsRangeDownload = set.contains("range-download")
            caps.supportsChunkedUpload = set.contains("chunked-upload")
            caps.supportsSearch = set.contains("search")
            caps.supportsMeasure = set.contains("measure")
            caps.supportsSHA256 = set.contains("sha256")
            caps.supportsThumbnails = set.contains("thumbnail")
            caps.supportsSelfUpdate = set.contains("self-update")
            caps.maxStreams = 4

            // Query /_nx/v1/caps for exact stream count, chunk size, hostname, and root name.
            var comps = URLComponents(url: canonicalURL, resolvingAgainstBaseURL: false)!
            comps.path = "/_nx/v1/caps"
            if let capsURL = comps.url {
                var capsReq = URLRequest(url: capsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
                capsReq.httpMethod = "GET"
                if let hdr = auth.authorizationHeader {
                    capsReq.setValue(hdr, forHTTPHeaderField: "Authorization")
                }
                if let (data, resp) = try? await urlSession.data(for: capsReq),
                   let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode),
                   let parsed = try? JSONDecoder().decode(CompanionCapsJSON.self, from: data) {
                    if let v = parsed.version { caps.companionVersion = v }
                    if let h = parsed.hostname, !h.isEmpty { caps.serverHostname = h }
                    if let r = parsed.root_name, !r.isEmpty { caps.rootName = r }
                    if let ms = parsed.max_streams { caps.maxStreams = max(1, min(ms, 8)) }
                    if let cs = parsed.chunk_size { caps.chunkSize = max(256 * 1024, min(cs, 16 * 1024 * 1024)) }
                    if let features = parsed.features.map({ Set($0.map { $0.lowercased() }) }) {
                        caps.supportsThumbnails = caps.supportsThumbnails || features.contains("thumbnail")
                        caps.supportsSelfUpdate = caps.supportsSelfUpdate || features.contains("self-update")
                    }
                }
            }
        } else {
            // Confirm standard WebDAV directory access (PROPFIND Depth: 0) and credentials before returning.
            var propReq = URLRequest(url: probeURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            propReq.httpMethod = "PROPFIND"
            propReq.setValue("0", forHTTPHeaderField: "Depth")
            if let hdr = auth.authorizationHeader {
                propReq.setValue(hdr, forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, resp) = try await urlSession.data(for: propReq)
                guard let http = resp as? HTTPURLResponse else {
                    urlSession.invalidateAndCancel()
                    throw ExplorerError("Unexpected response from WebDAV server.")
                }
                if !(200...299).contains(http.statusCode) {
                    urlSession.invalidateAndCancel()
                    try checkHTTP(http, data: data)
                }
            } catch {
                urlSession.invalidateAndCancel()
                if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
                throw error
            }
        }

        let resolvedTitle: String = {
            if let d = displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return d }
            if let host = caps.serverHostname, let root = caps.rootName { return "\(host)/\(root)" }
            if let host = canonicalURL.host {
                let path = canonicalURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return path.isEmpty ? host : "\(host)/\(path)"
            }
            return canonicalString
        }()

        return WebDAVSession(
            baseURL: canonicalURL,
            baseURLString: canonicalString,
            auth: auth,
            pinnedCertSHA256: pinnedCertSHA256,
            displayName: resolvedTitle,
            capabilities: caps,
            urlSession: urlSession,
            delegate: delegate
        )
    }

    func disconnect() {
        sessionLock.withLock {
            guard !isDisconnected else { return }
            isDisconnected = true
            urlSession.invalidateAndCancel()
        }
    }

    // MARK: Directory Listing & Metadata

    func entries(_ path: String, mode: WebDAVTransportMode? = nil) async throws -> [Entry] {
        let effective = mode ?? WebDAVSettings.currentMode()
        let norm = Self.normalizePath(path)
        if effective == .auto && capabilities.supportsFastList {
            let url = companionAPIURL("list", queryItems: [URLQueryItem(name: "path", value: companionPath(norm))])
            let req = makeRequest(url: url, method: "GET")
            let (data, http) = try await sendData(req)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionListJSON.self, from: data)
            return decoded.entries.compactMap { row in
                guard (try? safeName(row.name)) != nil, !row.name.hasPrefix(".NX-") else { return nil }
                return Entry(
                    id: row.name,
                    name: row.name,
                    isFolder: row.is_dir,
                    bytes: row.is_dir ? nil : row.size,
                    date: row.mtime.map { Date(timeIntervalSince1970: $0) }
                )
            }
        }

        let url = itemURL(forPath: norm, trailingSlash: true)
        var req = makeRequest(url: url, method: "PROPFIND")
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <D:propfind xmlns:D="DAV:">
          <D:prop>
            <D:displayname/>
            <D:getcontentlength/>
            <D:getlastmodified/>
            <D:resourcetype/>
          </D:prop>
        </D:propfind>
        """.utf8)
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data, allowed: 200...299)
        return try WebDAVXMLParser.parse(data: data, requestedPath: norm, basePath: basePath)
    }

    func fileSize(atPath path: String) async throws -> Int64? {
        let url = itemURL(forPath: path)
        let req = makeRequest(url: url, method: "HEAD")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
        if let raw = http.value(forHTTPHeaderField: "Content-Length"), let len = Int64(raw) {
            return len
        }
        return http.expectedContentLength >= 0 ? http.expectedContentLength : nil
    }

    func remoteSHA256(atPath path: String) async throws -> String? {
        guard capabilities.supportsSHA256 else { return nil }
        let url = companionAPIURL("stat", queryItems: [
            URLQueryItem(name: "path", value: companionPath(path)),
            URLQueryItem(name: "sha256", value: "1"),
        ])
        let req = makeRequest(url: url, method: "GET", timeout: 600)
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
        let decoded = try JSONDecoder().decode(CompanionStatJSON.self, from: data)
        return decoded.sha256
    }

    /// The thumbnail the PC shows for a file (NewExplorer Companion on Windows), as a small JPEG.
    /// nil when the PC has none for it.
    func thumbnail(atPath path: String, pixels: Int) async throws -> Data? {
        guard WebDAVSettings.currentMode() == .auto, capabilities.supportsThumbnails else { return nil }
        let url = companionAPIURL("thumb", queryItems: [
            URLQueryItem(name: "path", value: companionPath(Self.normalizePath(path))),
            URLQueryItem(name: "px", value: String(max(16, min(pixels, 512)))),
        ])
        let (data, http) = try await sendData(makeRequest(url: url, method: "GET", timeout: 20))
        if http.statusCode == 404 { return nil }
        try Self.checkHTTP(http, data: data)
        return data.isEmpty ? nil : data
    }

    /// Sends a newer NewExplorer Companion to the PC over the USB cable. The PC checks the file (SHA-256,
    /// Windows program, version, never older) before it replaces itself and restarts.
    /// Returns true when the PC said it restarts by itself.
    func installCompanionUpdate(_ exe: Data, version: String) async throws -> Bool {
        let digest = SHA256.hash(data: exe).map { String(format: "%02x", $0) }.joined()
        var req = makeRequest(url: companionAPIURL("companion/update"), method: "POST", timeout: 120)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(version, forHTTPHeaderField: "X-Companion-Version")
        req.setValue(digest, forHTTPHeaderField: "X-Content-SHA256")
        let (data, http) = try await sendUploadChunk(req, body: exe)
        guard http.statusCode == 202 else { throw Self.httpError(for: http, data: data) }
        let reply = try? JSONDecoder().decode(CompanionUpdateReplyJSON.self, from: data)
        return reply?.restarting ?? true
    }

    func measure(atPath path: String) async throws -> Files.Measure {
        let norm = Self.normalizePath(path)
        if WebDAVSettings.currentMode() == .auto && capabilities.supportsMeasure {
            let url = companionAPIURL("measure", queryItems: [URLQueryItem(name: "path", value: companionPath(norm))])
            let req = makeRequest(url: url, method: "GET", timeout: 120)
            let (data, http) = try await sendData(req)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionMeasureJSON.self, from: data)
            return Files.Measure(files: decoded.files, folders: decoded.folders, bytes: decoded.bytes)
        }
        var result = Files.Measure()
        var pending = [norm]
        var visited = 0
        while let next = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await entries(next)
            } catch {
                if visited == 1 { throw error }
                continue
            }
            for item in children {
                if item.isFolder {
                    result.folders += 1
                    pending.append(child(next, item.name))
                } else {
                    result.files += 1
                    result.bytes += item.bytes ?? 0
                }
            }
        }
        return result
    }

    func search(query: String, below path: String, hidden: Bool, limit: Int = DeepSearch.limit) async throws -> [Found] {
        let norm = Self.normalizePath(path)
        if WebDAVSettings.currentMode() == .auto && capabilities.supportsSearch {
            let apiPath = companionPath(norm)
            let url = companionAPIURL("search", queryItems: [
                URLQueryItem(name: "path", value: apiPath),
                URLQueryItem(name: "q", value: query),
                URLQueryItem(name: "hidden", value: hidden ? "1" : "0"),
                URLQueryItem(name: "limit", value: String(limit)),
            ])
            let req = makeRequest(url: url, method: "GET", timeout: 60)
            let (data, http) = try await sendData(req)
            try Self.checkHTTP(http, data: data)
            let decoded = try JSONDecoder().decode(CompanionSearchJSON.self, from: data)
            let baseParts = norm.split(separator: "/").map(String.init)
            let rootPrefixParts = basePath == "/" ? [] : basePath.split(separator: "/").map(String.init)
            return decoded.results.compactMap { hit in
                guard (try? safeName(hit.name)) != nil else { return nil }
                var rawParts = Self.normalizePath(hit.parent).split(separator: "/").map(String.init)
                if !rootPrefixParts.isEmpty && Array(rawParts.prefix(rootPrefixParts.count)) == rootPrefixParts {
                    rawParts = Array(rawParts.dropFirst(rootPrefixParts.count))
                }
                let hitParent = "/" + rawParts.joined(separator: "/")
                let relParts = rawParts.count >= baseParts.count ? Array(rawParts.dropFirst(baseParts.count)) : rawParts
                let entry = Entry(
                    id: (relParts + [hit.name]).joined(separator: "/"),
                    name: hit.name,
                    isFolder: hit.is_dir,
                    bytes: hit.is_dir ? nil : hit.size,
                    date: hit.mtime.map { Date(timeIntervalSince1970: $0) },
                    note: DeepSearch.note(relParts)
                )
                return Found(entry: entry, home: .webdav(self, hitParent))
            }
        }

        // Standard WebDAV BFS traversal fallback
        var results: [Found] = []
        var pending: [(String, [String])] = [(norm, [])]
        var visited = 0
        while visited < 1500, let (folder, names) = pending.popLast() {
            try Task.checkCancellation()
            visited += 1
            let children: [Entry]
            do {
                children = try await entries(folder)
            } catch {
                if visited == 1 { throw error }
                continue
            }
            for item in children {
                if !hidden && item.name.hasPrefix(".") { continue }
                let inner = child(folder, item.name)
                if item.name.localizedCaseInsensitiveContains(query) {
                    let entry = Entry(
                        id: (names + [item.name]).joined(separator: "/"),
                        name: item.name,
                        isFolder: item.isFolder,
                        bytes: item.bytes,
                        date: item.date,
                        note: DeepSearch.note(names)
                    )
                    results.append(Found(entry: entry, home: .webdav(self, folder)))
                    if results.count >= limit { return results }
                }
                if item.isFolder {
                    pending.insert((inner, names + [item.name]), at: 0)
                }
            }
        }
        return results
    }

    // MARK: Directory / File Mutations

    func createDirectory(atPath path: String) async throws {
        let url = itemURL(forPath: path, trailingSlash: true)
        let req = makeRequest(url: url, method: "MKCOL")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
    }

    func rename(at source: String, to destination: String, overwrite: Bool = false) async throws {
        let srcURL = itemURL(forPath: source)
        let dstURL = itemURL(forPath: destination)
        var req = makeRequest(url: srcURL, method: "MOVE")
        req.setValue(dstURL.absoluteString, forHTTPHeaderField: "Destination")
        req.setValue(overwrite ? "T" : "F", forHTTPHeaderField: "Overwrite")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
    }

    func remove(atPath path: String) async throws {
        let url = itemURL(forPath: path)
        let req = makeRequest(url: url, method: "DELETE")
        let (data, http) = try await sendData(req)
        try Self.checkHTTP(http, data: data)
    }

    // MARK: Streaming & Parallel Fast Downloads

    func downloadFile(atPath path: String, to localURL: URL,
                      knownSize: Int64? = nil,
                      meter: TransferMeter? = nil,
                      mode: WebDAVTransportMode? = nil,
                      trace: (@Sendable (String) -> Void)? = nil) async throws {
        try meter?.check()
        let effective = mode ?? WebDAVSettings.currentMode()
        let totalSize: Int64?
        if let knownSize {
            totalSize = knownSize
        } else {
            totalSize = try? await fileSize(atPath: path)
        }

        let parallelThreshold: Int64 = 4 * 1024 * 1024
        if effective == .auto,
           capabilities.supportsRangeDownload,
           capabilities.maxStreams > 1,
           let size = totalSize,
           size >= parallelThreshold {
            try await downloadParallel(atPath: path, to: localURL, totalSize: size, meter: meter, trace: trace)
        } else {
            try await downloadStreaming(atPath: path, to: localURL, meter: meter, trace: trace)
        }
    }

    private func downloadStreaming(atPath path: String, to localURL: URL,
                                   meter: TransferMeter?,
                                   trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let url = itemURL(forPath: path)
        let req = makeRequest(url: url, method: "GET", timeout: 120)
        let taskHolder = TaskBox<URLSessionDataTask>()
        let (_, bytesWritten) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(HTTPURLResponse, Int64), Error>) in
                let created: URLSessionDataTask? = sessionLock.withLock {
                    guard !isDisconnected else { return nil }
                    let task = urlSession.dataTask(with: req)
                    taskHolder.set(task)
                    let state = StreamingDownloadState(localURL: localURL, meter: meter) { result in
                        continuation.resume(with: result)
                    }
                    delegate.registerStreamDownload(taskID: task.taskIdentifier, state: state)
                    task.resume()
                    return task
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected."))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            taskHolder.get()?.cancel()
        }
        let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
        trace?(String(format: "engine=webdav-standard (1 stream), bytes=%lld, total=%.3fs", bytesWritten, elapsed))
    }

    private func downloadParallel(atPath path: String, to localURL: URL, totalSize: Int64,
                                  meter: TransferMeter?,
                                  trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let streamCount = max(2, min(capabilities.maxStreams, 6))
        let minChunk = 1_048_576
        let maxChunk = 4_194_304
        let clampedChunk = max(minChunk, min(capabilities.chunkSize, maxChunk))
        let chunkSize = Int64(clampedChunk)
        let url = itemURL(forPath: path)

        let fd = Darwin.open(localURL.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.ftruncate(fd, off_t(totalSize)) == 0 else {
            let err = errno
            Darwin.close(fd)
            try? Files.fm.removeItem(at: localURL)
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }

        // Build list of disjoint [start, endInclusive] byte ranges for dynamic work-stealing.
        var ranges: [(Int64, Int64)] = []
        var cursor: Int64 = 0
        while cursor < totalSize {
            let end = min(cursor + chunkSize - 1, totalSize - 1)
            ranges.append((cursor, end))
            cursor = end + 1
        }
        let rangeQueue = RangeQueue(ranges)
        let chunkCount = ranges.count

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<min(streamCount, chunkCount) {
                    group.addTask { [self] in
                        while let (start, end) = rangeQueue.next() {
                            try meter?.check()
                            try Task.checkCancellation()
                            let expectedLen = Int(end - start + 1)
                            let (data, _) = try await self.runChunkWithRetry(allowed: 200...206, meter: meter) {
                                let req = autoreleasepool { () -> URLRequest in
                                    var r = self.makeRequest(url: url, method: "GET", timeout: 35)
                                    r.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                                    return r
                                }
                                let (chunkData, http) = try await self.sendData(req)
                                if (200...206).contains(http.statusCode) && chunkData.count != expectedLen {
                                    throw URLError(.networkConnectionLost)
                                }
                                return (chunkData, http)
                            }
                            guard data.count == expectedLen else {
                                throw ExplorerError("Incomplete byte range from server (got \(data.count), expected \(expectedLen)).")
                            }
                            try Self.pwriteAll(fd: fd, data: data, offset: start)
                            meter?.add(Int64(data.count))
                        }
                    }
                }
                try await group.waitForAll()
            }
            Darwin.fsync(fd)
            Darwin.close(fd)
            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
            trace?(String(
                format: "engine=webdav-companion (%d streams, %d chunks), chunk=%lld, bytes=%lld, total=%.3fs",
                min(streamCount, chunkCount), chunkCount, chunkSize, totalSize, elapsed
            ))
        } catch {
            Darwin.close(fd)
            try? Files.fm.removeItem(at: localURL)
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    private static func pwriteAll(fd: Int32, data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.pwrite(fd, base.advanced(by: written), raw.count - written, off_t(offset) + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                written += n
            }
        }
    }

    /// Reads up to `maxBytes` via pure POSIX `Darwin.read` into a directly owned `malloc` buffer
    /// (zero Objective-C `NSFileHandle` / `NSData` autorelease accumulation across multi-GB loops).
    static func readPOSIXChunk(fd: Int32, maxBytes: Int) throws -> Data {
        guard maxBytes > 0 else { return Data() }
        guard let ptr = Darwin.malloc(maxBytes) else {
            throw POSIXError(.ENOMEM)
        }
        var total = 0
        while total < maxBytes {
            let n = Darwin.read(fd, ptr.advanced(by: total), maxBytes - total)
            if n < 0 {
                if errno == EINTR { continue }
                let err = errno
                Darwin.free(ptr)
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            if n == 0 { break }
            total += n
        }
        if total == 0 {
            Darwin.free(ptr)
            return Data()
        }
        return Data(bytesNoCopy: ptr, count: total, deallocator: .free)
    }

    // MARK: Streaming & Parallel Chunked Fast Uploads

    func uploadFile(at localURL: URL, toPath remotePath: String, replacing: Bool,
                    meter: TransferMeter? = nil,
                    mode: WebDAVTransportMode? = nil,
                    trace: (@Sendable (String) -> Void)? = nil) async throws {
        try meter?.check()
        let attrs = try localURL.resourceValues(forKeys: [.fileSizeKey])
        let fileSize = Int64(attrs.fileSize ?? 0)
        let effective = mode ?? WebDAVSettings.currentMode()
        let parallelThreshold: Int64 = 2 * 1024 * 1024

        if effective == .auto,
           capabilities.supportsChunkedUpload,
           fileSize >= parallelThreshold {
            try await uploadChunkedParallel(at: localURL, toPath: remotePath, fileSize: fileSize, replacing: replacing, meter: meter, trace: trace)
        } else {
            try await uploadStandardStreaming(at: localURL, toPath: remotePath, fileSize: fileSize, replacing: replacing, meter: meter, trace: trace)
        }
    }

    private func uploadStandardStreaming(at localURL: URL, toPath remotePath: String,
                                         fileSize: Int64, replacing: Bool,
                                         meter: TransferMeter?,
                                         trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let norm = Self.normalizePath(remotePath)
        let leaf = (norm as NSString).lastPathComponent
        let parent = (norm as NSString).deletingLastPathComponent
        let useStaged = !leaf.hasPrefix(".NX-")
        let stagePath = useStaged ? child(parent.isEmpty ? "/" : parent, ".NX-put-" + UUID().uuidString) : norm
        let putURL = itemURL(forPath: stagePath)

        var req = makeRequest(url: putURL, method: "PUT", timeout: 300)
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.setValue(String(fileSize), forHTTPHeaderField: "Content-Length")
        if !useStaged {
            req.setValue(replacing ? "T" : "F", forHTTPHeaderField: "Overwrite")
        }

        let counter = ByteCounter()
        do {
            let (data, http) = try await uploadFileStream(req, fromFile: localURL, meter: meter) { sent in
                meter?.add(counter.delta(to: sent))
            }
            try Self.checkHTTP(http, data: data)
            try meter?.check()
            if useStaged {
                try await rename(at: stagePath, to: norm, overwrite: replacing)
            }
            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
            trace?(String(format: "engine=webdav-standard (1 stream), bytes=%lld, total=%.3fs", fileSize, elapsed))
        } catch {
            if useStaged {
                try? await remove(atPath: stagePath)
            }
            if let challenge = delegate.consumeCertificateChallenge() { throw challenge }
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    private func uploadFileStream(_ request: URLRequest, fromFile fileURL: URL,
                                  meter: TransferMeter?,
                                  onSent: @escaping @Sendable (Int64) -> Void) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = TaskBox<URLSessionUploadTask>()
        let cancelWatcher = TaskBox<Task<Void, Never>>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let taskIDHolder = TaskBox<Int>()
                let created: URLSessionUploadTask? = sessionLock.withLock {
                    guard !isDisconnected else { return nil }
                    let task = urlSession.uploadTask(with: request, fromFile: fileURL) { [delegate] data, response, error in
                        cancelWatcher.get()?.cancel()
                        if let tid = taskIDHolder.get() {
                            delegate.unregisterUploadProgress(taskID: tid)
                        }
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let http = response as? HTTPURLResponse else {
                            continuation.resume(throwing: ExplorerError("Unexpected response from WebDAV server."))
                            return
                        }
                        continuation.resume(returning: (data ?? Data(), http))
                    }
                    let tid = task.taskIdentifier
                    taskIDHolder.set(tid)
                    taskHolder.set(task)
                    delegate.registerUploadProgress(taskID: tid) { sent, _ in
                        if meter?.isCancelled == true {
                            task.cancel()
                            return
                        }
                        onSent(sent)
                    }
                    let watcher = Task {
                        while !Task.isCancelled && task.state == .running {
                            if meter?.isCancelled == true {
                                task.cancel()
                                break
                            }
                            try? await Task.sleep(nanoseconds: 100_000_000)
                        }
                    }
                    cancelWatcher.set(watcher)
                    task.resume()
                    return task
                }
                guard let task = created else {
                    continuation.resume(throwing: ExplorerError("WebDAV session disconnected."))
                    return
                }
                if Task.isCancelled {
                    task.cancel()
                }
            }
        } onCancel: {
            cancelWatcher.get()?.cancel()
            taskHolder.get()?.cancel()
        }
    }

    private func uploadChunkedParallel(at localURL: URL, toPath remotePath: String,
                                       fileSize: Int64, replacing: Bool,
                                       meter: TransferMeter?,
                                       trace: (@Sendable (String) -> Void)?) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        let apiPath = companionPath(remotePath)

        // 1. Initialize upload session on Companion.
        var initReq = makeRequest(url: companionAPIURL("upload/init"), method: "POST")
        initReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let initPayload: [String: Any] = ["path": apiPath, "size": fileSize, "overwrite": replacing]
        initReq.httpBody = try JSONSerialization.data(withJSONObject: initPayload)
        let (initData, initHTTP) = try await sendData(initReq)
        try Self.checkHTTP(initHTTP, data: initData)
        let initInfo = try JSONDecoder().decode(CompanionUploadInitJSON.self, from: initData)

        let uploadID = initInfo.id
        let minUploadChunk = 524_288
        let maxUploadChunk = 8_388_608
        let chunkSize = max(minUploadChunk, min(initInfo.chunk_size, maxUploadChunk))
        let maxStreams = max(1, min(initInfo.max_streams ?? capabilities.maxStreams, 6))

        let abortRemote: () async -> Void = {
            let delReq = self.makeRequest(url: self.companionAPIURL("upload/\(uploadID)"), method: "DELETE")
            _ = try? await self.sendData(delReq)
        }

        do {
            let fd = Darwin.open(localURL.path, O_RDONLY)
            guard fd >= 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            defer { Darwin.close(fd) }
            var hasher = SHA256()
            var chunkCount = 0

            try await withThrowingTaskGroup(of: Void.self) { group in
                var offset: Int64 = 0
                var inFlight = 0
                while offset < fileSize {
                    try meter?.check()
                    try Task.checkCancellation()

                    // Wait for a worker slot BEFORE reading the next chunk so RAM stays bounded at
                    // maxStreams * chunkSize (<= 16 MiB) even for 10+ GB uploads.
                    if inFlight >= maxStreams {
                        try await group.next()
                        inFlight -= 1
                    }

                    let toRead = Int(min(Int64(chunkSize), fileSize - offset))
                    let chunk = try Self.readPOSIXChunk(fd: fd, maxBytes: toRead)
                    guard !chunk.isEmpty else {
                        throw ExplorerError("Unexpected end of local file during upload.")
                    }
                    hasher.update(data: chunk)
                    let chunkOffset = offset
                    let chunkBytes = Int64(chunk.count)
                    offset += chunkBytes
                    chunkCount += 1

                    inFlight += 1
                    group.addTask { [self] in
                        _ = try await self.runChunkWithRetry(meter: meter) {
                            let req = autoreleasepool { () -> URLRequest in
                                let url = self.companionAPIURL("upload/\(uploadID)", queryItems: [
                                    URLQueryItem(name: "offset", value: String(chunkOffset)),
                                ])
                                var r = self.makeRequest(url: url, method: "PUT", timeout: 35)
                                r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                                return r
                            }
                            return try await self.sendUploadChunk(req, body: chunk)
                        }
                        meter?.add(chunkBytes)
                    }
                }
                try await group.waitForAll()
            }

            try meter?.check()
            let digestHex = hasher.finalize().map { String(format: "%02x", $0) }.joined()

            // 3. Commit with SHA-256 verification and atomic rename on Companion (generous 10 min timeout for multi-GB SHA-256).
            var commitReq = makeRequest(url: companionAPIURL("upload/\(uploadID)/commit"), method: "POST", timeout: 600)
            commitReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            commitReq.httpBody = try JSONSerialization.data(withJSONObject: ["sha256": digestHex])
            let (commitData, commitHTTP) = try await sendData(commitReq)
            try Self.checkHTTP(commitHTTP, data: commitData)
            let commitInfo = try JSONDecoder().decode(CompanionUploadCommitJSON.self, from: commitData)
            guard commitInfo.ok && commitInfo.size == fileSize else {
                throw ExplorerError("Companion upload commit verification failed.")
            }

            let elapsed = max(ProcessInfo.processInfo.systemUptime - started, 0.0001)
            trace?(String(
                format: "engine=webdav-companion (%d streams, %d chunks), chunk=%d, bytes=%lld, sha256=ok, total=%.3fs",
                min(maxStreams, max(chunkCount, 1)), chunkCount, chunkSize, fileSize, elapsed
            ))
        } catch {
            await abortRemote()
            if meter?.isCancelled == true { throw CancellationError() }
            throw error
        }
    }

    // MARK: Bidirectional WebDAV / Companion Speed Benchmark

    func benchmark(path: String, bytes: Int64, meter: TransferMeter,
                   mode: WebDAVTransportMode,
                   phase: @escaping @MainActor (String) -> Void) async throws -> WebDAVBenchmarkResult {
        let workspace = try Files.workspace()
        defer { try? Files.fm.removeItem(at: workspace) }
        let source = workspace.appendingPathComponent("upload.bin")
        let target = workspace.appendingPathComponent("download.bin")

        await phase("Preparing random test data…")
        let expected = try await Task.detached { try Transfer.benchmarkPayload(at: source, bytes: bytes, meter: meter) }.value
        try meter.check()

        let stageName = ".NX-bench-\(UUID().uuidString).bin"
        let remotePath = child(path, stageName)
        let useFast = mode == .auto && capabilities.isCompanion
        let collector = WebDAVTraceCollector()

        do {
            await phase("Uploading (\(useFast ? "Companion Fast" : "Standard WebDAV"))…")
            let upStart = ProcessInfo.processInfo.systemUptime
            try await uploadFile(at: source, toPath: remotePath, replacing: true, meter: meter, mode: mode) {
                collector.append("Upload", $0)
            }
            let upSeconds = ProcessInfo.processInfo.systemUptime - upStart
            try meter.check()

            await phase("Downloading (\(useFast ? "Companion Fast" : "Standard WebDAV"))…")
            let dnStart = ProcessInfo.processInfo.systemUptime
            try await downloadFile(atPath: remotePath, to: target, knownSize: bytes, meter: meter, mode: mode) {
                collector.append("Download", $0)
            }
            let dnSeconds = ProcessInfo.processInfo.systemUptime - dnStart
            try meter.check()

            await phase("Verifying downloaded SHA-256…")
            let actual = try await Task.detached { try Transfer.benchmarkDigest(at: target, meter: meter) }.value
            guard actual == expected else {
                throw ExplorerError("SHA-256 verification failed on WebDAV benchmark download.")
            }

            await phase("Cleaning up…")
            try? await remove(atPath: remotePath)

            return WebDAVBenchmarkResult(
                bytes: bytes,
                uploadSeconds: upSeconds,
                downloadSeconds: dnSeconds,
                mode: mode,
                usedCompanionFast: useFast,
                diagnostics: collector.text
            )
        } catch {
            try? await remove(atPath: remotePath)
            throw error
        }
    }
}

private final class RangeQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let ranges: [(Int64, Int64)]
    private var index = 0

    init(_ ranges: [(Int64, Int64)]) { self.ranges = ranges }

    func next() -> (Int64, Int64)? {
        lock.withLock {
            guard index < ranges.count else { return nil }
            let item = ranges[index]
            index += 1
            return item
        }
    }
}

private final class TaskBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func get() -> T? { lock.withLock { value } }
}

private final class WebDAVTraceCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ label: String, _ line: String) {
        lock.withLock { lines.append("\(label): \(line)") }
    }
    var text: String { lock.withLock { lines.joined(separator: "\n") } }
}

// MARK: - LAN Bonjour WebDAV / Companion Discovery

struct DiscoveredWebDAVServer: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let serviceType: String
    let isCompanion: Bool
    let endpoint: NWEndpoint

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

@MainActor
final class WebDAVDiscovery: ObservableObject {
    @Published private(set) var found: [DiscoveredWebDAVServer] = []
    @Published private(set) var searching = false
    private var browsers: [NWBrowser] = []

    func start() {
        stop()
        searching = true
        let services: [(String, Bool)] = [
            ("_newexplorer._tcp", true),
            ("_webdav._tcp", false),
            ("_webdavs._tcp", false),
        ]
        for (type, isComp) in services {
            let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: .tcp)
            browser.browseResultsChangedHandler = { [weak self] results, _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.found.removeAll { $0.serviceType == type }
                    for r in results {
                        if case let .service(name, _, _, _) = r.endpoint {
                            self.found.append(DiscoveredWebDAVServer(
                                id: "\(type)|\(name)",
                                name: name,
                                serviceType: type,
                                isCompanion: isComp,
                                endpoint: r.endpoint
                            ))
                        }
                    }
                    self.found.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                }
            }
            browser.start(queue: .main)
            browsers.append(browser)
        }
    }

    func stop() {
        for b in browsers { b.cancel() }
        browsers.removeAll()
        searching = false
    }

    private final class OnceResolver: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let conn: NWConnection
        private let continuation: CheckedContinuation<String?, Never>

        init(conn: NWConnection, continuation: CheckedContinuation<String?, Never>) {
            self.conn = conn
            self.continuation = continuation
        }

        func finish(_ value: String?) {
            let shouldResume = lock.withLock { () -> Bool in
                guard !resumed else { return false }
                resumed = true
                return true
            }
            if shouldResume {
                conn.cancel()
                continuation.resume(returning: value)
            }
        }
    }

    static func resolveURL(for server: DiscoveredWebDAVServer) async -> String? {
        await withCheckedContinuation { continuation in
            let conn = NWConnection(to: server.endpoint, using: .tcp)
            let resolver = OnceResolver(conn: conn, continuation: continuation)
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let endpoint = conn.currentPath?.remoteEndpoint,
                       case let .hostPort(host, port) = endpoint {
                        let scheme = server.serviceType == "_webdavs._tcp" ? "https" : "http"
                        let hostStr = "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)"
                        let formatted = hostStr.contains(":") ? "[\(hostStr)]" : hostStr
                        resolver.finish("\(scheme)://\(formatted):\(port.rawValue)")
                    } else {
                        resolver.finish(nil)
                    }
                case .failed, .cancelled:
                    resolver.finish(nil)
                default:
                    break
                }
            }
            conn.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { resolver.finish(nil) }
        }
    }
}

// MARK: - Connect Sheet

struct WebDAVConnectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var saved = SavedWebDAVServers.shared
    @ObservedObject private var settings = WebDAVSettings.shared
    @StateObject private var discovery = WebDAVDiscovery()

    @State private var urlString = ""
    @State private var authKind: WebDAVAuthKind = .token
    @State private var token = ""
    @State private var username = ""
    @State private var password = ""
    @State private var displayName = ""
    @State private var remember = true
    @State private var busy = false
    @State private var error: String?
    @State private var pendingCert: WebDAVCertificateChallenge?
    @State private var connectTask: Task<Void, Never>?
    @State private var scanning = false
    @State private var scannedCode: CompanionPairingCode?
    /// Connected from a scanned code: asks whether the PC may see this iPhone too.
    @State private var fromScan = false
    @State private var offerWiFi: (session: WebDAVSession, serverID: String)?

    let connected: (WebDAVSession) -> Void

    init(prefill: SavedWebDAVServer? = nil, connected: @escaping (WebDAVSession) -> Void) {
        self.connected = connected
        if let prefill {
            _urlString = State(initialValue: prefill.urlString)
            _authKind = State(initialValue: prefill.authKind)
            _username = State(initialValue: prefill.username)
            _displayName = State(initialValue: prefill.displayName ?? "")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        scanning = true
                    } label: {
                        Label("Scan QR code from PC", systemImage: "qrcode.viewfinder")
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("webdav-scan-qr")
                } footer: {
                    Text("NewExplorer Companion shows the code on its Home page. Scanning it fills in the address, token and certificate, so nothing has to be typed.")
                }

                if !saved.all.isEmpty {
                    Section("Saved WebDAV & Companion servers") {
                        ForEach(saved.all) { item in
                            Button {
                                applySaved(item)
                            } label: {
                                HStack {
                                    Image(systemName: item.isCompanion ? "bolt.horizontal.circle" : "globe")
                                        .foregroundStyle(item.isCompanion ? .teal : .accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).foregroundStyle(.primary)
                                        Text(item.urlString).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .swipeActions {
                                Button("Forget", role: .destructive) { saved.forget(item) }
                            }
                        }
                    }
                }

                Section("Server") {
                    TextField("URL (e.g. http://192.168.1.50:8088)", text: $urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("webdav-url-field")
                    TextField("Display name (optional)", text: $displayName)
                        .autocorrectionDisabled()
                }

                Section("Authentication") {
                    Picker("Method", selection: $authKind) {
                        ForEach(WebDAVAuthKind.allCases) { kind in
                            Text(kind.title).tag(kind)
                        }
                    }
                    switch authKind {
                    case .token:
                        // Shown as typed: the token is on the PC's screen anyway, and it's easier to check.
                        // Lowercase and missing dashes are fine.
                        TextField("Companion pairing token (e.g. K7JK-8BAZ-577T)", text: $token)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                            .accessibilityIdentifier("webdav-token-field")
                    case .basic:
                        TextField("Username", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    case .none:
                        Text("Connects without credentials (trusted local networks only).")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("Remember server in Keychain", isOn: $remember)
                }

                Section("Transfer mode") {
                    Picker("WebDAV mode", selection: $settings.mode) {
                        ForEach(WebDAVTransportMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    Text(settings.mode.detail).font(.footnote).foregroundStyle(.secondary)
                }

                Section("LAN discovery") {
                    if discovery.found.isEmpty {
                        HStack {
                            Text(discovery.searching ? "Looking for WebDAV / Companion servers on Wi-Fi…" : "No LAN servers found yet.")
                                .font(.footnote).foregroundStyle(.secondary)
                            if discovery.searching { Spacer(); ProgressView().controlSize(.small) }
                        }
                    } else {
                        ForEach(discovery.found) { item in
                            Button {
                                Task {
                                    if let resolved = await WebDAVDiscovery.resolveURL(for: item) {
                                        urlString = resolved
                                        if displayName.isEmpty { displayName = item.name }
                                        if item.isCompanion { authKind = .token }
                                    }
                                }
                            } label: {
                                Label(item.name, systemImage: item.isCompanion ? "bolt.horizontal.circle" : "globe")
                            }
                        }
                    }
                    Text("Open NewExplorer Companion on your PC, then scan its QR code above or type the address and pairing token from its Home page.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red).font(.callout)
                    }
                }

                Section {
                    Button {
                        startConnect(trustFingerprint: nil)
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView().padding(.trailing, 6) }
                            Text(busy ? "Connecting…" : "Connect")
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(busy || urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("webdav-connect-button")
                }
            }
            .navigationTitle("WebDAV / Companion")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        connectTask?.cancel()
                        dismiss()
                    }
                }
            }
            .onAppear { discovery.start() }
            .onDisappear {
                discovery.stop()
                connectTask?.cancel()
            }
            .sheet(isPresented: $scanning, onDismiss: connectScannedCode) {
                CompanionQRScanSheet { code in scannedCode = code }
            }
            .alert(
                pendingCert?.isMismatch == true ? "HTTPS certificate changed!" : "Trust self-signed HTTPS certificate?",
                isPresented: Binding(get: { pendingCert != nil }, set: { if !$0 { pendingCert = nil } }),
                presenting: pendingCert
            ) { cert in
                Button("Trust and connect", role: cert.isMismatch ? .destructive : nil) {
                    let fp = cert.fingerprint
                    pendingCert = nil
                    startConnect(trustFingerprint: fp)
                }
                Button("Cancel", role: .cancel) { pendingCert = nil }
            } message: { cert in
                Text("\(cert.host):\(cert.port)\nSHA-256:\n\(cert.fingerprint)\n\nVerify this fingerprint on the server before sending credentials.")
            }
            .alert(
                "Also let this PC see your iPhone's photos and files?",
                isPresented: Binding(get: { offerWiFi != nil }, set: { _ in })
            ) {
                Button("Yes") { finishOfferWiFi(allow: true) }
                    .accessibilityIdentifier("webdav-offer-wifi-yes")
                Button("Not now", role: .cancel) { finishOfferWiFi(allow: false) }
            } message: {
                Text("This turns on Let my PC browse over Wi-Fi in USB Cable Mode. You can turn it off there.")
            }
        }
    }

    private func finishOfferWiFi(allow: Bool) {
        guard let offer = offerWiFi else { return }
        offerWiFi = nil
        if allow {
            let settings = USBSettings.shared
            settings.wifiLinkServerID = offer.serverID
            settings.wifiLink = true
            USBBridgeService.shared.refreshWiFiLink()
        }
        connected(offer.session)
        dismiss()
    }

    // A scanned code carries everything: the address, the token and the certificate to trust.
    private func connectScannedCode() {
        guard let code = scannedCode else { return }
        scannedCode = nil
        urlString = code.url
        authKind = .token
        token = code.token
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { displayName = code.pcName }
        remember = true
        fromScan = true
        startConnect(trustFingerprint: code.fingerprint)
    }

    private func applySaved(_ item: SavedWebDAVServer) {
        urlString = item.urlString
        authKind = item.authKind
        username = item.username
        displayName = item.displayName ?? ""
        if let stored = saved.auth(for: item) {
            switch stored {
            case .none: token = ""; password = ""
            case let .token(t): token = t; password = ""
            case let .basic(_, p): password = p; token = ""
            }
        }
    }

    private func buildAuth() -> WebDAVAuth {
        switch authKind {
        case .none: return .none
        case .token: return .token(CompanionPairingCode.normalizedToken(token))
        case .basic: return .basic(username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password)
        }
    }

    private func startConnect(trustFingerprint: String?) {
        error = nil
        busy = true
        let currentURL = urlString
        let auth = buildAuth()
        let customName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let existingPin = saved.all.first {
            $0.urlString.caseInsensitiveCompare(currentURL.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
        }?.pinnedCertSHA256
        let pin = trustFingerprint ?? existingPin

        connectTask = Task {
            defer { busy = false }
            do {
                let session = try await WebDAVSession.connect(
                    url: currentURL,
                    auth: auth,
                    pinnedCertSHA256: pin,
                    displayName: customName.isEmpty ? nil : customName
                )
                if remember {
                    // Saved over plain HTTP before the Companion moved Wi-Fi to HTTPS: keep only the new address.
                    if let typed = try? WebDAVSession.canonicalBaseURL(currentURL).string,
                       typed.caseInsensitiveCompare(session.baseURLString) != .orderedSame {
                        for old in saved.all where old.urlString.caseInsensitiveCompare(typed) == .orderedSame {
                            saved.forget(old)
                        }
                    }
                    let record = SavedWebDAVServer(
                        urlString: session.baseURLString,
                        authKind: auth.kind,
                        username: auth.username,
                        displayName: customName.isEmpty ? session.displayName : customName,
                        pinnedCertSHA256: pin,
                        isCompanion: session.capabilities.isCompanion
                    )
                    saved.remember(record, auth: auth)
                    if fromScan, record.isCompanion, !USBSettings.shared.wifiLink, PhoneWiFiLinkTarget.eligible(record) {
                        fromScan = false
                        offerWiFi = (session, record.id)
                        return
                    }
                }
                fromScan = false
                connected(session)
                dismiss()
            } catch let cert as WebDAVCertificateChallenge {
                pendingCert = cert
            } catch {
                if !Task.isCancelled {
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - WebDAV / Companion Speed Test Sheet

struct WebDAVSpeedRequest: Identifiable {
    let id = UUID()
    let session: WebDAVSession
    let path: String
}

struct WebDAVSpeedSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: WebDAVSpeedRequest
    @State private var size = 32
    @State private var mode: WebDAVTransportMode = WebDAVSettings.currentMode()
    @State private var running = false
    @State private var cancelling = false
    @State private var phase = ""
    @State private var meter = TransferMeter()
    @State private var result: WebDAVBenchmarkResult?
    @State private var error: String?
    @State private var lanTask: Task<Void, Never>?
    @State private var lanResult = ""
    @State private var copiedReport = false

    nonisolated static func formattedReport(serverName: String, folder: String, sizeMiB: Int,
                                            capabilities: WebDAVCapabilities,
                                            result: WebDAVBenchmarkResult?, lanResult: String,
                                            version: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) -> String {
        var lines: [String] = []
        let ver = (version?.isEmpty == false) ? " v\(version!)" : ""
        lines.append("NewExplorer\(ver) WebDAV Speed Report")
        lines.append("Server: \(serverName)\(folder) (\(sizeMiB) MiB)")
        lines.append("Capabilities: \(capabilities.summaryText)")
        if let result {
            lines.append("Mode: \(result.usedCompanionFast ? "Fast Companion (parallel)" : "Standard WebDAV (1-stream)")")
            lines.append(String(format: "iPhone → Server: %@ (%.2f s)", TransferRate.speedText(result.uploadRate), result.uploadSeconds))
            lines.append(String(format: "Server → iPhone: %@ (%.2f s)", TransferRate.speedText(result.downloadRate), result.downloadSeconds))
            lines.append("Integrity: SHA-256 verified, temporary file removed")
            if !result.diagnostics.isEmpty {
                lines.append("")
                lines.append("Transfer details:")
                lines.append(result.diagnostics)
            }
        }
        let trimmedLan = lanResult.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLan.isEmpty {
            lines.append("")
            lines.append("Raw LAN comparison:")
            lines.append(trimmedLan)
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Connected server") {
                    LabeledContent("Server", value: request.session.displayName)
                    LabeledContent("Folder", value: request.path)
                    LabeledContent("Protocol", value: request.session.capabilities.summaryText)
                }

                Section {
                    Picker("Transfer mode", selection: $mode) {
                        ForEach(WebDAVTransportMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }.disabled(running || lanTask != nil)
                    Picker("Test size", selection: $size) {
                        ForEach([16, 32, 64, 128], id: \.self) { Text("\($0) MiB").tag($0) }
                    }.disabled(running || lanTask != nil)
                    Text("Uploads and downloads random data, verifies the SHA-256 round-trip, and removes its temporary file.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                if let host = request.session.baseURL.host {
                    Section("Raw LAN comparison") {
                        Text("Run py -3 Scripts/lan_peer.py on the computer to compare against raw TCP throughput.").font(.footnote)
                        if lanTask != nil {
                            Button("Cancel LAN test") { lanTask?.cancel() }
                        } else {
                            Button("Test LAN connection") {
                                lanResult = ""
                                let testSize = size
                                let wake = ScreenWakeLock.shared.acquire()
                                lanTask = Task {
                                    defer {
                                        ScreenWakeLock.shared.release(wake)
                                        lanTask = nil
                                    }
                                    do { lanResult = try await LANBenchmark.measure(host: host, mib: testSize) }
                                    catch { lanResult = Task.isCancelled ? "Cancelled" : error.localizedDescription }
                                }
                            }.disabled(running || lanTask != nil)
                        }
                        if !lanResult.isEmpty { Text(lanResult).textSelection(.enabled) }
                    }
                }

                if running {
                    Section {
                        Text(cancelling ? "Cancelling and cleaning up…" : phase)
                        TimelineView(.periodic(from: .now, by: 0.3)) { _ in
                            ProgressView(value: min(1, Double(meter.bytes) / Double(Int64(size) * 2 * 1024 * 1024)))
                        }
                        Button("Cancel test", role: .destructive) {
                            cancelling = true
                            meter.cancel()
                        }.disabled(cancelling)
                    }
                }

                if let result {
                    Section("Measured throughput · \(result.usedCompanionFast ? "Fast Companion" : "Standard WebDAV")") {
                        metric("iPhone → Server", rate: result.uploadRate, seconds: result.uploadSeconds)
                        metric("Server → iPhone", rate: result.downloadRate, seconds: result.downloadSeconds)
                        Label("SHA-256 verified · temporary file removed", systemImage: "checkmark.shield")
                            .foregroundStyle(.green).font(.footnote)
                    }
                    if !result.diagnostics.isEmpty {
                        Section("Transfer details") {
                            Text(result.diagnostics).font(.footnote).textSelection(.enabled)
                        }
                    }
                }

                if result != nil || !lanResult.isEmpty {
                    Section {
                        Button {
                            UIPasteboard.general.string = Self.formattedReport(
                                serverName: request.session.displayName,
                                folder: request.path,
                                sizeMiB: size,
                                capabilities: request.session.capabilities,
                                result: result,
                                lanResult: lanResult
                            )
                            copiedReport = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 2_000_000_000)
                                copiedReport = false
                            }
                        } label: {
                            Label(copiedReport ? "Report copied" : "Copy report",
                                  systemImage: copiedReport ? "checkmark" : "doc.on.doc")
                        }
                    }
                }

                if let error { Section { Text(error).foregroundStyle(.red).font(.callout) } }

                if !running && lanTask == nil {
                    Section {
                        Button("Start speed test", systemImage: "speedometer") { start() }
                    }
                }
            }
            .navigationTitle("WebDAV speed test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(running || lanTask != nil)
                }
            }
            .interactiveDismissDisabled(running || lanTask != nil)
        }
    }

    private func metric(_ title: String, rate: Double, seconds: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Text(TransferRate.speedText(rate)).font(.headline)
                Spacer()
                Text(String(format: "%.2f s", seconds)).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func start() {
        error = nil
        result = nil
        cancelling = false
        running = true
        meter = TransferMeter()
        let bytes = Int64(size) * 1024 * 1024
        let chosenMode = mode
        let wake = ScreenWakeLock.shared.acquire()
        Task {
            defer {
                ScreenWakeLock.shared.release(wake)
                running = false
                cancelling = false
            }
            do {
                result = try await request.session.benchmark(
                    path: request.path,
                    bytes: bytes,
                    meter: meter,
                    mode: chosenMode
                ) { phase = $0 }
            } catch is CancellationError {
                error = "Speed test cancelled."
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
