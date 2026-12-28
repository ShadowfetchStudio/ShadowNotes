import Foundation
import Network
import ShadowNotesCore
import ShadowNotesStorage
import ShadowNotesAgentProtocol

public struct BridgeError: Error, LocalizedError, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// Local transports for agents. Nothing here starts on its own: the app calls `start()` only after the user
/// switches Connected Agents on, and the loopback HTTP listener is a separate, off-by-default opt-in.
///
/// - Unix domain socket in the workspace folder (folder 0700, socket 0600, peer must be the same macOS user).
/// - Optional HTTP on 127.0.0.1 only.
/// Both hand every request to the same `AgentService`.
public final class AgentBridge: @unchecked Sendable {
    public let service: AgentService
    private let store: Store
    private let lock = NSLock()
    private let lifecycleLock = NSLock()
    private let httpLifecycleLock = NSLock()
    private var listenFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var acceptDone: DispatchSemaphore?
    private var acceptThread: Thread?
    private var connections = Set<Int32>()
    private var httpListener: NWListener?
    private var httpTracker: ListenerTracker?
    private var httpConnections: [ObjectIdentifier: NWConnection] = [:]
    private var boundHTTPPort: UInt16?
    private let httpQueue = DispatchQueue(label: "shadownotes.agent.http")
    private let httpWorkerQueue = DispatchQueue(label: "shadownotes.agent.http.worker", attributes: .concurrent)
    private let httpWorkerLimit = DispatchSemaphore(value: 8)

    private final class ListenerTracker: @unchecked Sendable {
        let lock = NSLock()
        var readySignaled = false
        var cancelled = false
        var failure: String?
        var cancelWaiter: DispatchSemaphore?
    }

    public static let maxConnections = 32
    public static let idleTimeoutSeconds = 300
    public static let requestTimeoutSeconds = 60
    public static let maxHTTPHeaderBytes = 16_384

    public init(store: Store, appVersion: String) {
        self.store = store
        self.service = AgentService(store: store, appVersion: appVersion)
    }

    deinit { stop(); stopHTTP() }

    public var socketPath: String { store.paths.agentSocket.path }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return listenFD >= 0 }

    public var httpPort: UInt16? { lock.lock(); defer { lock.unlock() }; return boundHTTPPort }

    // MARK: Unix socket

    public func start() throws {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        let alreadyRunning = lock.withLock { listenFD >= 0 }
        guard !alreadyRunning else { return }
        let path = socketPath
        var addr: sockaddr_un
        do { addr = try UnixSocket.address(path) } catch {
            throw BridgeError("The workspace folder path is too long for a local agent socket. Move the workspace to a shorter path to connect agents.")
        }
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)

        // If something is already answering on this path another ShadowNotes owns it; otherwise the file is stale.
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK else { throw BridgeError("A file that is not a socket is in the way of the agent bridge.") }
            let probe = socket(AF_UNIX, SOCK_STREAM, 0)
            let alive = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(probe, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
            close(probe)
            if alive { throw BridgeError("Another copy of ShadowNotes is already serving agents for this workspace.") }
            unlink(path)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw BridgeError("Could not create the agent socket.") }
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            close(fd); unlink(path)
            throw BridgeError("Could not open the agent socket (\(String(cString: strerror(errno)))).")
        }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var wake: [Int32] = [-1, -1]
        guard pipe(&wake) == 0 else {
            close(fd); unlink(path)
            throw BridgeError("Could not initialize the agent socket wake pipe.")
        }
        _ = fcntl(wake[0], F_SETFL, fcntl(wake[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(wake[1], F_SETFL, fcntl(wake[1], F_GETFL) | O_NONBLOCK)
        let done = DispatchSemaphore(value: 0)
        lock.withLock {
            listenFD = fd
            wakeWriteFD = wake[1]
            acceptDone = done
        }
        let thread = Thread { [weak self] in
            defer {
                close(fd)
                close(wake[0])
                done.signal()
            }
            self?.acceptLoop(fd, wakeReadFD: wake[0])
        }
        thread.name = "ShadowNotes agent bridge"
        thread.start()
        lock.withLock { acceptThread = thread }
    }

    public func stop() {
        lifecycleLock.lock(); defer { lifecycleLock.unlock() }
        let stopState: (fd: Int32, wakeW: Int32, done: DispatchSemaphore?) = lock.withLock {
            let fd = listenFD
            guard fd >= 0 else { return (-1, -1, nil) }
            listenFD = -1
            let wakeW = wakeWriteFD
            wakeWriteFD = -1
            let done = acceptDone
            acceptDone = nil
            acceptThread = nil
            // Unlink and shutdown while holding lock so no concurrent worker has closed any tracked FD yet.
            unlink(socketPath)
            for c in connections { shutdown(c, SHUT_RDWR) }
            connections.removeAll()
            return (fd, wakeW, done)
        }
        guard stopState.fd >= 0 else { return }
        if stopState.wakeW >= 0 {
            var byte: UInt8 = 1
            _ = write(stopState.wakeW, &byte, 1)
            close(stopState.wakeW)
        }
        _ = stopState.done?.wait(timeout: .now() + 2)
    }

    private func acceptLoop(_ fd: Int32, wakeReadFD: Int32) {
        var fds = [
            pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
            pollfd(fd: wakeReadFD, events: Int16(POLLIN), revents: 0),
        ]
        while true {
            fds[0].revents = 0
            fds[1].revents = 0
            let pr = poll(&fds, 2, -1)
            if pr < 0 {
                if errno == EINTR { continue }
                return
            }
            if (fds[1].revents & Int16(POLLIN | POLLHUP | POLLERR | POLLNVAL)) != 0 { return }
            if (fds[0].revents & Int16(POLLERR | POLLNVAL)) != 0 { return }
            guard (fds[0].revents & Int16(POLLIN)) != 0 else { continue }
            while true {
                let conn = accept(fd, nil, nil)
                if conn < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    return
                }
                // Only processes of the same macOS user may talk to the bridge.
                var uid: uid_t = 0, gid: gid_t = 0
                guard getpeereid(conn, &uid, &gid) == 0, uid == getuid() else { close(conn); continue }
                lock.lock()
                let accepting = listenFD == fd && connections.count < Self.maxConnections
                if accepting { connections.insert(conn) }
                lock.unlock()
                guard accepting else {
                    UnixSocket.setTimeouts(conn, seconds: 2)
                    _ = UnixSocket.writeAll(conn, Self.line(AgentResponse(id: "", error: AgentError(.unavailable, "ShadowNotes is handling too many agent connections. Try again shortly."))))
                    close(conn); continue
                }
                let thread = Thread { [weak self] in
                    self?.serve(conn)
                    self?.lock.lock(); self?.connections.remove(conn); self?.lock.unlock()
                    close(conn)
                }
                thread.stackSize = 1 << 20
                thread.start()
            }
        }
    }

    private static func line(_ response: AgentResponse) -> Data {
        ((try? JSONValue.wireEncoder.encode(response)) ?? Data(#"{"id":"","ok":false,"error":{"code":"internal","message":"encoding failed"}}"#.utf8)) + Data([0x0A])
    }

    private func serve(_ conn: Int32) {
        // Darwin propagates the listener's O_NONBLOCK flag through accept.
        // The worker must wait for the first byte and between messages.
        // Preserve nonblocking accept and the separate per-line deadline.
        let flags = fcntl(conn, F_GETFL)
        guard flags >= 0, fcntl(conn, F_SETFL, flags & ~O_NONBLOCK) == 0 else { return }
        UnixSocket.setTimeouts(conn, seconds: Self.idleTimeoutSeconds)
        var carry = Data()
        while true {
            switch UnixSocket.readLine(conn, carry: &carry, maxBytes: AgentContract.Limits.maxRequestBytes, lineTimeoutSeconds: Double(Self.requestTimeoutSeconds)) {
            case .closed, .timeout: return
            case .tooLong:
                _ = UnixSocket.writeAll(conn, Self.line(AgentResponse(id: "", error: AgentError(.tooLarge, "The request is larger than the bridge accepts."))))
                return
            case .line(let data):
                if data.isEmpty { continue }
                let response = autoreleasepool { respond(to: data, transport: "socket") }
                guard UnixSocket.writeAll(conn, Self.line(response)) else { return }
            }
        }
    }

    func respond(to data: Data, transport: String) -> AgentResponse {
        guard let request = try? JSONValue.wireDecoder.decode(AgentRequest.self, from: data) else {
            return AgentResponse(id: "", error: AgentError(.invalidArgument, "Malformed request. Expected one JSON object per line with v, id, token and tool."))
        }
        return service.handle(request, transport: transport)
    }

    // MARK: Loopback HTTP (opt-in)

    /// Starts the HTTP API on 127.0.0.1. Pass 0 to let the system choose a free port (see `httpPort`).
    public func startHTTP(port: UInt16) throws {
        httpLifecycleLock.lock(); defer { httpLifecycleLock.unlock() }
        stopHTTPLocked()
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = false
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener: NWListener
        do { listener = try NWListener(using: params) } catch { throw BridgeError("Could not start the local HTTP listener (\(error.localizedDescription)).") }
        let ready = DispatchSemaphore(value: 0)
        let tracker = ListenerTracker()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let shouldSignal = tracker.lock.withLock { () -> Bool in
                    guard !tracker.readySignaled else { return false }
                    tracker.readySignaled = true
                    return true
                }
                if shouldSignal { ready.signal() }
            case .failed(let e):
                let shouldSignal = tracker.lock.withLock { () -> Bool in
                    tracker.failure = e.localizedDescription
                    guard !tracker.readySignaled else { return false }
                    tracker.readySignaled = true
                    return true
                }
                if shouldSignal { ready.signal() }
            case .cancelled:
                let (shouldSignal, cancelWaiter): (Bool, DispatchSemaphore?) = tracker.lock.withLock {
                    tracker.cancelled = true
                    let sig = !tracker.readySignaled
                    tracker.readySignaled = true
                    let w = tracker.cancelWaiter
                    tracker.cancelWaiter = nil
                    return (sig, w)
                }
                if shouldSignal { ready.signal() }
                cancelWaiter?.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener else { connection.cancel(); return }
            self.serveHTTP(connection, listener: listener)
        }
        listener.start(queue: httpQueue)
        let waited = ready.wait(timeout: .now() + 5) == .success
        let failure = tracker.lock.withLock { tracker.failure }
        guard waited, failure == nil, let actual = listener.port?.rawValue else {
            listener.cancel()
            throw BridgeError("Could not start the local HTTP listener on port \(port)\(failure.map { " (\($0))" } ?? "").")
        }
        lock.withLock { httpListener = listener; httpTracker = tracker; boundHTTPPort = actual }
    }

    public func stopHTTP() {
        httpLifecycleLock.lock(); defer { httpLifecycleLock.unlock() }
        stopHTTPLocked()
    }

    private func stopHTTPLocked() {
        let (listener, tracker, open): (NWListener?, ListenerTracker?, [ObjectIdentifier: NWConnection]) = lock.withLock {
            let l = httpListener
            let t = httpTracker
            httpListener = nil; httpTracker = nil; boundHTTPPort = nil
            let c = httpConnections
            httpConnections.removeAll()
            return (l, t, c)
        }
        for connection in open.values { connection.cancel() }
        guard let listener else { return }
        if let tracker {
            let closed = DispatchSemaphore(value: 0)
            let alreadyCancelled = tracker.lock.withLock { () -> Bool in
                if tracker.cancelled { return true }
                tracker.cancelWaiter = closed
                return false
            }
            if alreadyCancelled { return }
            listener.cancel()
            _ = closed.wait(timeout: .now() + 2)
        } else {
            listener.cancel()
        }
    }

    private func serveHTTP(_ connection: NWConnection, listener: NWListener) {
        // Belt and braces: the listener is bound to 127.0.0.1, and anything not from loopback is dropped anyway.
        if case .hostPort(let host, _) = connection.endpoint {
            let text = "\(host)"
            guard text.hasPrefix("127.") || text == "::1" || text == "localhost" else { connection.cancel(); return }
        }
        let id = ObjectIdentifier(connection)
        lock.lock()
        guard httpListener === listener, httpConnections.count < Self.maxConnections else {
            lock.unlock()
            connection.cancel()
            return
        }
        httpConnections[id] = connection
        lock.unlock()
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                guard let self else { return }
                self.lock.lock()
                self.httpConnections[id] = nil
                self.lock.unlock()
            default: break
            }
        }
        connection.start(queue: httpQueue)
        receiveHTTP(connection, buffer: Data(), headerEndIndex: nil, scannedHeaderBytes: 0)
        httpQueue.asyncAfter(deadline: .now() + 60) { connection.cancel() }
    }

    private func receiveHTTP(_ connection: NWConnection, buffer: Data, headerEndIndex: Int?, scannedHeaderBytes: Int) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            self.lock.lock()
            let active = self.httpConnections[ObjectIdentifier(connection)] === connection
            self.lock.unlock()
            guard active else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > AgentContract.Limits.maxRequestBytes + Self.maxHTTPHeaderBytes {
                self.sendHTTP(connection, status: 413, body: AgentResponse(id: "", error: AgentError(.tooLarge, "The request is larger than the bridge accepts.")))
                return
            }
            var foundHeaderEnd = headerEndIndex
            var nextScanned = scannedHeaderBytes
            if foundHeaderEnd == nil {
                let searchStart = max(0, scannedHeaderBytes - 3)
                if let range = buffer[searchStart...].range(of: Data("\r\n\r\n".utf8)) {
                    foundHeaderEnd = range.lowerBound
                } else {
                    nextScanned = buffer.count
                    if buffer.count > Self.maxHTTPHeaderBytes {
                        self.sendHTTP(connection, status: 413, body: AgentResponse(id: "", error: AgentError(.tooLarge, "Request headers are too large.")))
                        return
                    }
                }
            }
            switch Self.parseHTTPResult(buffer, headerEnd: foundHeaderEnd) {
            case .request(let parsed):
                self.httpWorkerQueue.async { [weak self] in
                    guard let self else { connection.cancel(); return }
                    self.httpWorkerLimit.wait()
                    defer { self.httpWorkerLimit.signal() }
                    let (status, body) = autoreleasepool { self.routeHTTP(parsed) }
                    self.sendHTTP(connection, status: status, body: body)
                }
            case .invalid(let status, let code, let message):
                self.sendHTTP(connection, status: status, body: AgentResponse(id: "", error: AgentError(code, message)))
            case .incomplete:
                if complete || error != nil {
                    connection.cancel()
                } else {
                    self.receiveHTTP(connection, buffer: buffer, headerEndIndex: foundHeaderEnd, scannedHeaderBytes: nextScanned)
                }
            }
        }
    }

    struct HTTPRequest { var method: String; var path: String; var headers: [String: String]; var body: Data }

    enum HTTPParseResult {
        case incomplete
        case request(HTTPRequest)
        case invalid(Int, AgentError.Code, String)
    }

    /// Returns nil until the whole request (headers and Content-Length bytes) has arrived (or if invalid).
    static func parseHTTP(_ data: Data) -> HTTPRequest? {
        if case .request(let req) = parseHTTPResult(data, headerEnd: nil) { return req }
        return nil
    }

    static func parseHTTPResult(_ data: Data, headerEnd: Int?) -> HTTPParseResult {
        let separator = Data("\r\n\r\n".utf8)
        let headerLower: Int
        if let headerEnd {
            headerLower = headerEnd
        } else if let range = data.range(of: separator) {
            headerLower = range.lowerBound
        } else {
            if data.count > maxHTTPHeaderBytes {
                return .invalid(413, .tooLarge, "Request headers are too large.")
            }
            return .incomplete
        }
        guard headerLower <= maxHTTPHeaderBytes else {
            return .invalid(413, .tooLarge, "Request headers are too large.")
        }
        let bodyStart = headerLower + 4
        let head = String(decoding: data[data.startIndex..<headerLower], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .invalid(400, .invalidArgument, "Malformed HTTP request.") }
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2, !requestLine[0].isEmpty, !requestLine[1].isEmpty else {
            return .invalid(400, .invalidArgument, "Malformed HTTP request line.")
        }
        var headers: [String: String] = [:]
        let uniqueHeaders: Set<String> = ["host", "content-length", "authorization"]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else {
                return .invalid(400, .invalidArgument, "Malformed HTTP header.")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard !name.isEmpty else { return .invalid(400, .invalidArgument, "Malformed HTTP header.") }
            if name == "transfer-encoding" {
                return .invalid(400, .invalidArgument, "Transfer-Encoding is not supported.")
            }
            if uniqueHeaders.contains(name), headers[name] != nil {
                return .invalid(400, .invalidArgument, "Duplicate \(name) header.")
            }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length: Int
        if let rawLength = headers["content-length"] {
            guard !rawLength.isEmpty, rawLength.allSatisfy({ $0 >= "0" && $0 <= "9" }), let parsed = Int(rawLength), parsed >= 0 else {
                return .invalid(400, .invalidArgument, "Invalid Content-Length header.")
            }
            guard parsed <= AgentContract.Limits.maxRequestBytes else {
                return .invalid(413, .tooLarge, "The request is larger than the bridge accepts.")
            }
            length = parsed
        } else {
            length = 0
        }
        guard data.endIndex - bodyStart >= length else { return .incomplete }
        return .request(HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: data.subdata(in: bodyStart..<bodyStart + length)))
    }

    private func routeHTTP(_ request: HTTPRequest) -> (Int, AgentResponse) {
        // Browsers must not be able to drive this API from a web page: any cross-origin style request is refused.
        if request.headers["origin"] != nil || request.method == "OPTIONS" {
            return (403, AgentResponse(id: "", error: AgentError(.forbidden, "Browser requests are not accepted.")))
        }
        guard let host = request.headers["host"]?.lowercased(), let port = httpPort,
              ["127.0.0.1", "localhost", "127.0.0.1:\(port)", "localhost:\(port)"].contains(host) else {
            return (403, AgentResponse(id: "", error: AgentError(.forbidden, "Unexpected Host header.")))
        }
        let auth = request.headers["authorization"] ?? ""
        let token = auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
        let path = request.path.split(separator: "?").first.map(String.init) ?? ""
        let tool: String
        var arguments: JSONValue?
        if request.method == "GET", path == "/v1/status" {
            tool = AgentContract.Tool.status.rawValue
        } else if request.method == "POST", path.hasPrefix("/v1/tools/") {
            tool = String(path.dropFirst("/v1/tools/".count))
            if !request.body.isEmpty {
                guard let parsed = try? JSONValue.wireDecoder.decode(JSONValue.self, from: request.body) else {
                    return (400, AgentResponse(id: "", error: AgentError(.invalidArgument, "The request body must be a JSON object of tool arguments.")))
                }
                arguments = parsed
            }
        } else {
            return (404, AgentResponse(id: "", error: AgentError(.notFound, "Unknown endpoint. Use GET /v1/status or POST /v1/tools/<tool>.")))
        }
        let response = service.handle(AgentRequest(token: token, tool: tool, arguments: arguments, idempotencyKey: request.headers["idempotency-key"],
                                                   client: AgentClientInfo(name: request.headers["user-agent"].map { String($0.prefix(60)) }, transport: "http")), transport: "http")
        let status: Int
        switch response.error?.code {
        case nil: status = 200
        case "unauthorized", "revoked", "expired": status = 401
        case "forbidden", "paused": status = 403
        case "not_found": status = 404
        case "revision_conflict": status = 409
        case "too_large": status = 413
        case "rate_limited": status = 429
        case "invalid_argument": status = 400
        default: status = 500
        }
        return (status, response)
    }

    private func sendHTTP(_ connection: NWConnection, status: Int, body: AgentResponse) {
        let payload = (try? JSONValue.wireEncoder.encode(body)) ?? Data("{}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Payload Too Large", 429: "Too Many Requests"][status] ?? "Internal Server Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { _ in connection.cancel() })
    }
}
