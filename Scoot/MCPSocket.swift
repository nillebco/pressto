import Foundation
import OSLog

/// The private channel between `Pressto --mcp` (the relay an agent launches)
/// and the running Pressto.app (which holds the Accessibility grant).
///
/// One JSON object per line each way:
/// request `{"tool": "...", "arguments": {...}}`,
/// response `{"text": "...", "isError": false}`.
enum MCPSocket {

    static var path: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Pressto/mcp.sock").path
    }

    static let notRunning = "Pressto isn't running or MCP is off in its Settings."

    // MARK: Messages

    static func encodeRequest(tool: String, arguments: [String: Any]) -> Data? {
        let object: [String: Any] = ["tool": tool, "arguments": arguments]
        guard JSONSerialization.isValidJSONObject(object) else {
            return nil
        }
        return try? JSONSerialization.data(withJSONObject: object)
    }

    static func encodeResponse(_ result: MCPToolResult) -> Data {
        let object: [String: Any] = ["text": result.text, "isError": result.isError]
        return (try? JSONSerialization.data(withJSONObject: object))
            ?? Data(#"{"text":"Pressto could not encode its answer.","isError":true}"#.utf8)
    }

    static func decodeResponse(_ data: Data) -> MCPToolResult {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = object["text"] as? String else {
            return .error("Pressto sent an answer the relay could not read.")
        }
        return MCPToolResult(text: text, isError: (object["isError"] as? Bool) ?? false)
    }

    // MARK: Client (relay side)

    /// Sends one tool call to the running app and waits for its answer.
    /// Never throws: a missing socket is an error result for the agent.
    static func call(tool: String, arguments: [String: Any], timeout: TimeInterval = 30) -> MCPToolResult {

        guard let request = encodeRequest(tool: tool, arguments: arguments) else {
            return .error("The arguments of \(tool) are not valid JSON.")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return .error(notRunning)
        }
        defer { close(fd) }

        configure(fd, timeout: timeout)

        guard connect(fd, to: path) else {
            return .error(notRunning)
        }

        guard writeAll(fd, request + Data([0x0A])) else {
            return .error("Lost the connection to Pressto while sending the request.")
        }

        var reader = LineReader(fd: fd, maximumLineLength: maximumResponseLength)
        guard let line = reader.next() else {
            return .error(failure(reader.end, timeout: timeout))
        }
        return decodeResponse(line)
    }

    /// What the agent reads when no answer line arrived.
    static func failure(_ end: LineReader.End?, timeout: TimeInterval) -> String {
        switch end {
        case .timedOut:
            return "Pressto did not answer in time (\(Int(timeout)) s)."
        case .tooLong:
            return "Pressto's answer was too large for the relay."
        case .closed, .failed, .none:
            return "Pressto closed the connection before answering (did it quit, or was MCP switched off?)."
        }
    }

    /// Bounds a request line on the app side and an answer on the relay side,
    /// so a stray client cannot grow a buffer without end.
    static let maximumRequestLength = 1 << 20
    static let maximumResponseLength = 16 << 20

    // MARK: POSIX helpers

    static func configure(_ fd: Int32, timeout: TimeInterval? = nil) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if let timeout {
            var value = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    /// Fills a `sockaddr_un` for `path` and runs `body` with it; nil when the
    /// path does not fit.
    static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func connect(_ fd: Int32, to path: String) -> Bool {
        withAddress(path) { Darwin.connect(fd, $0, $1) == 0 } ?? false
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buffer in
            guard var pointer = buffer.baseAddress else {
                return true
            }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(fd, pointer, remaining)
                if written < 0 && errno == EINTR {
                    continue
                }
                guard written > 0 else {
                    return false
                }
                remaining -= written
                pointer += written
            }
            return true
        }
    }

    /// Newline-delimited reads from a socket.
    struct LineReader {

        /// Why `next()` returned nil.
        enum End: Equatable {
            case closed
            case timedOut
            case tooLong
            case failed(Int32)
        }

        let fd: Int32

        let maximumLineLength: Int

        private(set) var end: End?

        private var buffer = Data()

        init(fd: Int32, maximumLineLength: Int = MCPSocket.maximumRequestLength) {
            self.fd = fd
            self.maximumLineLength = maximumLineLength
        }

        /// The next line without its newline, or nil at end of stream,
        /// timeout, error or past `maximumLineLength` (see `end`).
        mutating func next() -> Data? {
            guard end == nil else {
                return nil
            }
            while true {
                if let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    guard line.count <= maximumLineLength else {
                        end = .tooLong
                        return nil
                    }
                    return Data(line)
                }
                guard buffer.count <= maximumLineLength else {
                    end = .tooLong
                    return nil
                }
                var chunk = [UInt8](repeating: 0, count: 64 * 1024)
                let count = read(fd, &chunk, chunk.count)
                if count < 0 {
                    let error = errno
                    if error == EINTR {
                        continue
                    }
                    end = (error == EAGAIN || error == EWOULDBLOCK) ? .timedOut : .failed(error)
                    return nil
                }
                guard count > 0 else {
                    end = .closed
                    return nil
                }
                buffer.append(contentsOf: chunk[0..<count])
            }
        }
    }
}

/// Listens on `MCPSocket.path` inside the running app. Each connection gets a
/// thread; `handler` runs the request (it may block) and returns the answer.
final class MCPSocketServer: @unchecked Sendable {

    private let path: String

    private let handler: @Sendable (Data) -> MCPToolResult

    private let lock = NSLock()

    private var listener: Int32 = -1

    /// Open connections, shut down on `stop()`.
    private var clients: Set<Int32> = []

    /// Agents run one relay each; more than this at once is a runaway client.
    let maximumConnections: Int

    init(path: String = MCPSocket.path,
         maximumConnections: Int = 8,
         handler: @escaping @Sendable (Data) -> MCPToolResult) {
        self.path = path
        self.maximumConnections = maximumConnections
        self.handler = handler
    }

    /// Creates the socket (owner-only), replacing a stale file left by a crash.
    func start() throws {

        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        unlink(path)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw MCPError(message: "socket() failed: \(String(cString: strerror(errno)))")
        }

        // Owner-only before anyone can connect: a connect() before listen()
        // is refused, so chmod in between leaves no usable window (and the
        // directory is 0700 anyway). No process-wide umask flip.
        let bound = MCPSocket.withAddress(path) { bind(fd, $0, $1) == 0 } ?? false

        guard bound, chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let reason = String(cString: strerror(errno))
            close(fd)
            unlink(path)
            throw MCPError(message: "Cannot listen on \(path): \(reason)")
        }

        locked { listener = fd }

        let thread = Thread { [weak self] in
            self?.acceptLoop(fd)
        }
        thread.name = "Pressto MCP listener"
        thread.start()
    }

    /// Closes the socket, removes its file and hangs up on open connections.
    func stop() {
        let fd: Int32 = locked {
            let fd = listener
            listener = -1
            // Shut down, not close, and under the lock: a connection thread
            // closes its own fd only after removing it here, so every fd still
            // in the set is open and cannot be a reused number.
            if fd >= 0 {
                for client in clients {
                    shutdown(client, SHUT_RDWR)
                }
            }
            return fd
        }
        guard fd >= 0 else {
            return
        }
        shutdown(fd, SHUT_RDWR)
        close(fd)
        unlink(path)
    }

    var connectionCount: Int {
        locked { clients.count }
    }

    /// `NSLock.withLock` needs macOS 13; the app still runs on 12.
    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private var isListening: Bool {
        locked { listener >= 0 }
    }

    private func acceptLoop(_ fd: Int32) {
        while isListening {
            let client = accept(fd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR {
                    continue
                }
                break
            }
            MCPSocket.configure(client)
            let admitted: Bool = locked {
                guard listener >= 0, clients.count < maximumConnections else {
                    return false
                }
                clients.insert(client)
                return true
            }
            guard admitted else {
                close(client)
                continue
            }
            let thread = Thread { [weak self] in
                if let self {
                    self.serve(client)
                    self.locked { _ = self.clients.remove(client) }
                }
                close(client)
            }
            thread.name = "Pressto MCP connection"
            thread.start()
        }
    }

    private func serve(_ client: Int32) {
        var reader = MCPSocket.LineReader(fd: client)
        while isListening, let line = reader.next() {
            let result = handler(line)
            guard MCPSocket.writeAll(client, MCPSocket.encodeResponse(result) + Data([0x0A])) else {
                return
            }
        }
    }
}
