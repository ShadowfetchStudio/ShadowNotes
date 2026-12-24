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
    private var listenFD: Int32 = -1
    private var acceptThread: Thread?
    private var connections = Set<Int32>()
    private var httpListener: NWListener?
    private var httpConnections: [ObjectIdentifier: NWConnection] = [:]
    private var boundHTTPPort: UInt16?
    private let httpQueue = DispatchQueue(label: "shadownotes.agent.http")

    public static let maxConnections = 32
    public static let idleTimeoutSeconds = 300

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
        lock.lock(); defer { lock.unlock() }
        guard listenFD < 0 else { return }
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
        let old = umask(0o177)   // The socket is created 0600 from the first instant.
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        umask(old)
        guard bound == 0, chmod(path, 0o600) == 0, listen(fd, 16) == 0 else {
            close(fd); unlink(path)
            throw BridgeError("Could not open the agent socket (\(String(cString: strerror(errno)))).")
        }
        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "ShadowNotes agent bridge"
        thread.start()
        acceptThread = thread
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        let open = connections
        connections.removeAll()
        lock.unlock()
        guard fd >= 0 else { return }
        unlink(socketPath)
        shutdown(fd, SHUT_RDWR)
        close(fd)
        for c in open { shutdown(c, SHUT_RDWR) }
    }

    private func acceptLoop(_ fd: Int32) {
        while true {
            let conn = accept(fd, nil, nil)
            if conn < 0 {
                if errno == EINTR { continue }
                return   // Listener closed.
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

    private static func line(_ response: AgentResponse) -> Data {
        ((try? JSONValue.wireEncoder.encode(response)) ?? Data(#"{"id":"","ok":false,"error":{"code":"internal","message":"encoding failed"}}"#.utf8)) + Data([0x0A])
    }

    private func serve(_ conn: Int32) {
        UnixSocket.setTimeouts(conn, seconds: Self.idleTimeoutSeconds)
        var carry = Data()
        while true {
            switch UnixSocket.readLine(conn, carry: &carry, maxBytes: AgentContract.Limits.maxRequestBytes) {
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
        stopHTTP()
        let params = NWParameters.tcp
        params.acceptLocalOnly = true
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        let listener: NWListener
        do { listener = try NWListener(using: params) } catch { throw BridgeError("Could not start the local HTTP listener (\(error.localizedDescription)).") }
        let ready = DispatchSemaphore(value: 0)
        var failure: String?
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e): failure = e.localizedDescription; ready.signal()
            case .cancelled: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            guard let self, let listener else { connection.cancel(); return }
            self.serveHTTP(connection, listener: listener)
        }
        listener.start(queue: httpQueue)
        guard ready.wait(timeout: .now() + 5) == .success, failure == nil, let actual = listener.port?.rawValue else {
            listener.cancel()
            throw BridgeError("Could not start the local HTTP listener on port \(port)\(failure.map { " (\($0))" } ?? "").")
        }
        lock.lock(); httpListener = listener; boundHTTPPort = actual; lock.unlock()
    }

    public func stopHTTP() {
        lock.lock()
        let listener = httpListener
        httpListener = nil; boundHTTPPort = nil
        let open = httpConnections
        httpConnections.removeAll()
        lock.unlock()
        for connection in open.values { connection.cancel() }
        guard let listener else { return }
        // Wait briefly for the port to really close, so "off" means off by the time this returns.
        let closed = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in if case .cancelled = state { closed.signal() } }
        listener.cancel()
        _ = closed.wait(timeout: .now() + 2)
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
        receiveHTTP(connection, buffer: Data())
        httpQueue.asyncAfter(deadline: .now() + 60) { connection.cancel() }
    }

    private func receiveHTTP(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            self.lock.lock()
            let active = self.httpConnections[ObjectIdentifier(connection)] === connection
            self.lock.unlock()
            guard active else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.count > AgentContract.Limits.maxRequestBytes + 16_384 {
                self.sendHTTP(connection, status: 413, body: AgentResponse(id: "", error: AgentError(.tooLarge, "The request is larger than the bridge accepts.")))
                return
            }
            if let parsed = Self.parseHTTP(buffer) {
                let (status, body) = self.routeHTTP(parsed)
                self.sendHTTP(connection, status: status, body: body)
            } else if complete || error != nil {
                connection.cancel()
            } else {
                self.receiveHTTP(connection, buffer: buffer)
            }
        }
    }

    struct HTTPRequest { var method: String; var path: String; var headers: [String: String]; var body: Data }

    /// Returns nil until the whole request (headers and Content-Length bytes) has arrived.
    static func parseHTTP(_ data: Data) -> HTTPRequest? {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count >= 2 else { return HTTPRequest(method: "", path: "", headers: [:], body: Data()) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= AgentContract.Limits.maxRequestBytes else { return HTTPRequest(method: "", path: "", headers: [:], body: Data()) }
        let bodyStart = headerEnd.upperBound
        guard data.endIndex - bodyStart >= length else { return nil }
        return HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: data.subdata(in: bodyStart..<bodyStart + length))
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
