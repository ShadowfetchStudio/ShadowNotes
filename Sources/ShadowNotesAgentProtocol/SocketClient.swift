import Foundation
import Darwin

public enum SocketError: Error, Equatable, LocalizedError {
    /// No bridge is listening: ShadowNotes is not running, or Connected Agents is switched off.
    case notRunning
    case pathTooLong
    case timeout
    case io(String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .notRunning: return "ShadowNotes is not running or its agent bridge is switched off. Open ShadowNotes (or run `shadownotes-agent open`) and try again."
        case .pathTooLong: return "The agent socket path is too long for a Unix socket (limit 103 bytes)."
        case .timeout: return "ShadowNotes did not answer in time."
        case .io(let detail): return "Could not talk to ShadowNotes (\(detail))."
        case .badResponse: return "ShadowNotes sent a response this helper does not understand."
        }
    }
}

/// Low-level helpers shared by the bridge server and its clients.
public enum UnixSocket {
    public static let maxPathBytes = 103

    public static func address(_ path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count <= maxPathBytes else { throw SocketError.pathTooLong }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            raw.copyBytes(from: bytes)
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    public static func setTimeouts(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    public static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return false }
            }
            return true
        }
    }

    public enum LineResult { case line(Data), closed, tooLong, timeout }

    /// Reads one newline-terminated line. `carry` holds bytes read past the newline for the next call.
    /// When `lineTimeoutSeconds` is set, once the first byte of a line arrives, the remainder must complete
    /// within that monotonic deadline (defeating 1-byte-drip slowloris clients).
    public static func readLine(_ fd: Int32, carry: inout Data, maxBytes: Int, lineTimeoutSeconds: Double? = nil) -> LineResult {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        // Only bytes that have not been scanned yet are searched, so a long line costs linear time.
        var scanned = 0
        var lineDeadline: TimeInterval? = (!carry.isEmpty && lineTimeoutSeconds != nil)
            ? ProcessInfo.processInfo.systemUptime + lineTimeoutSeconds!
            : nil
        while true {
            let start = carry.index(carry.startIndex, offsetBy: scanned)
            if let nl = carry[start...].firstIndex(of: 0x0A) {
                let lineLength = nl - carry.startIndex
                if lineLength > maxBytes {
                    carry = carry.subdata(in: carry.index(after: nl)..<carry.endIndex)
                    return .tooLong
                }
                let line = carry.subdata(in: carry.startIndex..<nl)
                carry = carry.subdata(in: carry.index(after: nl)..<carry.endIndex)
                return .line(line)
            }
            scanned = carry.count
            if carry.count > maxBytes { return .tooLong }
            if let deadline = lineDeadline {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { return .timeout }
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let timeoutMs = Int32(min(max(1, Int(ceil(remaining * 1000))), Int(Int32.max)))
                let pr = poll(&pfd, 1, timeoutMs)
                if pr == 0 { return .timeout }
                if pr < 0 {
                    if errno == EINTR { continue }
                    return .closed
                }
            }
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                carry.append(buffer, count: n)
                if lineDeadline == nil, let lt = lineTimeoutSeconds {
                    lineDeadline = ProcessInfo.processInfo.systemUptime + lt
                }
            } else if n == 0 { return .closed }
            else if errno == EINTR { continue }
            else if errno == EAGAIN || errno == EWOULDBLOCK { return .timeout }
            else { return .closed }
        }
    }
}

/// Talks to the ShadowNotes bridge over its Unix domain socket: one JSON request line, one JSON response line.
public enum SocketClient {
    /// Default socket location, honouring `SHADOWNOTES_SOCKET` and `SHADOWNOTES_WORKSPACE`.
    public static func defaultSocketPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let explicit = environment["SHADOWNOTES_SOCKET"], !explicit.isEmpty { return (explicit as NSString).expandingTildeInPath }
        if let workspace = environment["SHADOWNOTES_WORKSPACE"], !workspace.isEmpty {
            return ((workspace as NSString).expandingTildeInPath as NSString).appendingPathComponent("agent.sock")
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("ShadowNotes/agent.sock").path
    }

    public static func send(_ request: AgentRequest, socketPath: String, timeout: Int = 60) throws -> AgentResponse {
        let payload = try JSONValue.wireEncoder.encode(request) + Data([0x0A])
        let line = try roundTrip(payload, socketPath: socketPath, timeout: timeout)
        guard let response = try? JSONValue.wireDecoder.decode(AgentResponse.self, from: line) else { throw SocketError.badResponse }
        return response
    }

    /// Sends raw bytes (already newline-terminated) and returns one response line. Exposed for protocol tests.
    public static func roundTrip(_ payload: Data, socketPath: String, timeout: Int = 60) throws -> Data {
        var addr = try UnixSocket.address(socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.io("socket: \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        UnixSocket.setTimeouts(fd, seconds: timeout)
        let rc = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        guard rc == 0 else {
            if errno == ENOENT || errno == ECONNREFUSED || errno == ENOTSOCK { throw SocketError.notRunning }
            throw SocketError.io("connect: \(String(cString: strerror(errno)))")
        }
        guard UnixSocket.writeAll(fd, payload) else { throw SocketError.io("write failed") }
        var carry = Data()
        switch UnixSocket.readLine(fd, carry: &carry, maxBytes: AgentContract.Limits.maxResponseBytes * 2, lineTimeoutSeconds: Double(timeout)) {
        case .line(let line): return line
        case .timeout: throw SocketError.timeout
        case .closed: throw SocketError.io("connection closed")
        case .tooLong: throw SocketError.badResponse
        }
    }
}
