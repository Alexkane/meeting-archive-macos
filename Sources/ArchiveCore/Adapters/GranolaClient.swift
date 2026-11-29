import Foundation

public enum GranolaError: Error, LocalizedError, Equatable {
    /// HTTP 401: the key is wrong or revoked. Needs the user, not a retry.
    case unauthorized
    case http(status: Int, path: String, body: String)
    case retriesExhausted(path: String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "Granola rejected the API key (401)."
        case .http(let status, let path, let body): return "GET \(path) failed: HTTP \(status) \(body)"
        case .retriesExhausted(let path): return "GET \(path) kept failing after retries"
        case .malformed(let what): return "Granola sent something unexpected: \(what)"
        }
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    /// Header names lowercased.
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

/// The network, as the client needs it. A protocol so tests can stand in for
/// Granola without a server.
public protocol HTTPTransport: Sendable {
    func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init() {
        // Ephemeral: no cookies, no disk cache. Meeting content must not end up
        // in a URL cache outside the archive (MACOS_APP §7).
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        self.session = URLSession(configuration: configuration)
    }

    public func get(_ url: URL, headers: [String: String]) async throws -> HTTPResponse {
        var request = URLRequest(url: url)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw GranolaError.malformed("not an HTTP response") }
        var lowered: [String: String] = [:]
        for (name, value) in http.allHeaderFields {
            lowered[String(describing: name).lowercased()] = String(describing: value)
        }
        return HTTPResponse(status: http.statusCode, headers: lowered, body: data)
    }
}

/// Adaptee: a minimal client for Granola's public REST API (SPEC §6.3).
///
/// It speaks Granola's own vocabulary (notes, cursors, transcript items) and
/// knows nothing about the archive; `GranolaAPIAdapter` translates. Granola's
/// local cache is encrypted with a key only the Granola app can read, so this
/// deliberately does not touch it.
public actor GranolaClient {
    public static let defaultBaseURL = "https://public-api.granola.ai"

    public nonisolated let baseURL: String
    private let apiKey: String
    private let minInterval: TimeInterval
    private let maxAttempts: Int
    private let transport: any HTTPTransport
    private let sleep: @Sendable (TimeInterval) async -> Void
    private var lastRequest: TimeInterval = 0

    /// - `maxAttempts`: tries per request before giving up. Six (the
    ///   reference's number) suits a background sync, where waiting out a
    ///   minute of 5xx is fine. Sync-on-read passes fewer: there an assistant
    ///   is waiting on the answer, and six tries of backoff add up to 63 s,
    ///   long enough for the client to give up on the tool call altogether.
    public init(apiKey: String, baseURL: String = GranolaClient.defaultBaseURL, minInterval: TimeInterval = 0.25,
                maxAttempts: Int = 6,
                transport: any HTTPTransport = URLSessionTransport(),
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                }) {
        self.apiKey = apiKey
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
        self.minInterval = minInterval
        self.maxAttempts = max(1, maxAttempts)
        self.transport = transport
        self.sleep = sleep
    }

    /// GET a JSON endpoint; retries on 429 and 5xx. Returns (status, body).
    /// A 413 comes back as `(413, {})` because it is not a failure: it tells
    /// `note(id:)` to page the transcript instead.
    func get(_ path: String, _ params: [(String, String?)] = []) async throws -> (Int, JSONValue) {
        let query = params.compactMap { name, value in value.map { "\(name)=\(Self.formEncode($0))" } }
            .joined(separator: "&")
        guard let url = URL(string: baseURL + path + (query.isEmpty ? "" : "?" + query)) else {
            throw GranolaError.malformed("bad URL for \(path)")
        }
        var lastTransportError: Error?
        for attempt in 0..<maxAttempts {
            // At least 250 ms between requests keeps a full resync of a few
            // hundred notes well under Granola's rate limit (SPEC §6.3).
            let wait = minInterval - (ProcessInfo.processInfo.systemUptime - lastRequest)
            if wait > 0 { await sleep(wait) }
            lastRequest = ProcessInfo.processInfo.systemUptime

            let response: HTTPResponse
            do {
                response = try await transport.get(url, headers: [
                    "Authorization": "Bearer \(apiKey)",
                    "Accept": "application/json",
                    "User-Agent": "MeetingArchive/\(AppInfo.version) (macOS)",
                ])
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                // The network, not Granola: a timeout, a dropped connection, a
                // lid closed mid-request. Retried like a 5xx. Thrown at once,
                // one Wi-Fi blip discarded every note a long first sync had
                // fetched, and the next attempt started again from nothing.
                lastTransportError = error
                if attempt < maxAttempts - 1 { await sleep(min(pow(2, Double(attempt)), 120)) }
                continue
            }
            lastTransportError = nil
            switch response.status {
            case 200..<300:
                return (response.status, try JSONValue.parse(response.body))
            case 429, 500...:
                // Exponential backoff, honouring Retry-After. Capped: a server
                // asking for an hour would otherwise park the sync, and with it
                // the "syncing" state, for an hour. The next scheduled sync
                // picks up where this one gave up.
                let retryAfter = response.headers["retry-after"].flatMap { Double($0) }
                // No wait after the last try: there is nothing left to wait for.
                if attempt < maxAttempts - 1 { await sleep(min(retryAfter ?? pow(2, Double(attempt)), 120)) }
            case 413:
                return (413, .object(JSONObject()))
            case 401:
                throw GranolaError.unauthorized
            default:
                let body = String(decoding: response.body.prefix(500), as: UTF8.self)
                throw GranolaError.http(status: response.status, path: path, body: body)
            }
        }
        // The system's own words ("The Internet connection appears to be
        // offline.") say more than "kept failing".
        if let lastTransportError { throw lastTransportError }
        throw GranolaError.retriesExhausted(path: path)
    }

    /// Every accessible note summary, following pagination.
    public func listNotes(updatedAfter: String? = nil) async throws -> [JSONValue] {
        var since: String?
        if let updatedAfter {
            guard let ts = Timestamp(iso: updatedAfter) else { throw ArchiveError.badTimestamp(updatedAfter) }
            since = ts.granolaForm   // Granola answers 400 to "+00:00"; it wants "Z"
        }
        var notes: [JSONValue] = []
        var cursor: String?
        while true {
            let (_, page) = try await get("/v1/notes", [("page_size", "30"), ("cursor", cursor), ("updated_after", since)])
            notes += page["notes"]?.arrayValue ?? []
            cursor = page.text("cursor")
            if page["hasMore"]?.isTruthy != true || cursor == nil { return notes }
        }
    }

    /// One note with its transcript, paging the transcript if it is too large to inline.
    public func note(id: String) async throws -> JSONValue {
        let path = "/v1/notes/\(Self.pathEncode(id))"
        let (status, note) = try await get(path, [("include", "transcript")])
        guard status == 413 else { return note }
        // Granola refuses to inline a very long transcript (HTTP 413). Long
        // meetings are exactly the ones worth keeping, so fetch the note bare
        // and the transcript page by page (SPEC §6.3).
        let (_, bare) = try await get(path)
        guard var object = bare.objectValue else { throw GranolaError.malformed("note \(id) is not an object") }
        object["transcript"] = .array(try await transcriptPages(id: id))
        return .object(object)
    }

    func transcriptPages(id: String) async throws -> [JSONValue] {
        var items: [JSONValue] = []
        var cursor: String?
        while true {
            let (_, page) = try await get("/v1/notes/\(Self.pathEncode(id))/transcript",
                                          [("page_size", "100"), ("cursor", cursor)])
            items += page["transcript"]?.arrayValue ?? []
            cursor = page.text("cursor")
            if page["hasMore"]?.isTruthy != true || cursor == nil { return items }
        }
    }

    /// Check a key with the cheapest request there is (MACOS_APP §5.1, step 2).
    /// Throws `GranolaError.unauthorized` for a bad key.
    public func validate() async throws {
        _ = try await get("/v1/notes", [("page_size", "1")])
    }

    /// Encode a query value like Python's `urllib.parse.urlencode`: everything
    /// but unreserved characters is escaped, so the `:` in a timestamp becomes
    /// `%3A` and a `+` can never be read back as a space.
    static func formEncode(_ value: String) -> String {
        var out = ""
        for byte in value.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                 UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."),
                 UInt8(ascii: "_"), UInt8(ascii: "~"):
                out.unicodeScalars.append(Unicode.Scalar(byte))
            case UInt8(ascii: " "):
                out += "+"
            default:
                let hex = String(byte, radix: 16, uppercase: true)
                out += "%" + (hex.count == 1 ? "0" : "") + hex
            }
        }
        return out
    }

    private static func pathEncode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? value
    }
}
