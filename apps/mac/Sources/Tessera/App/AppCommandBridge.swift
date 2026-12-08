import Darwin
import Foundation

/// The app's side of one request: receives the request line (no trailing newline) on the main
/// actor and returns the JSON reply. Decoding, routing and error shaping are the caller's.
typealias AppCommandHandler = @MainActor @Sendable (Data) async -> Data

/// Wire-level limits for `AppCommandBridge`. Top-level so the socket queues can read them
/// without crossing the main actor.
struct AppCommandBridgeLimits: Sendable, Equatable {
    /// A request line longer than this is refused before the app sees it.
    var maxRequestBytes: Int = 1 << 20
    /// A reply larger than this is replaced by a `response_too_large` error.
    var maxResponseBytes: Int = 32 << 20
    var readTimeout: TimeInterval = 10
    var dispatchTimeout: TimeInterval = 30
    var writeTimeout: TimeInterval = 10
    var maxConnections: Int = 8

    static let standard = AppCommandBridgeLimits()
}

/// Opt-in local command socket for driving the running app from another local process.
///
/// One Unix-domain stream socket, created only when the app asks for it: no TCP, no network
/// interface, no default path. Every accepted connection is checked with `getpeereid` and must
/// belong to the same user; each reads exactly one JSON line capped at
/// `Limits.maxRequestBytes`, hands the raw bytes to the app's dispatch closure (which owns
/// decoding and routing), and replies with one JSON line before closing. Reads, the app's turn
/// and writes are all bounded, so a stuck or malicious client cannot hold a connection open.
///
/// Startup never removes an existing entry: the socket's parent directory must already be
/// private (owner-only, `0700` by default) and owned by this user, and a bind that hits an
/// existing file or socket fails instead of unlinking whatever is there. `stop()` closes the
/// listener and unlinks the socket only while it is still the inode this bridge created.
///
/// Request:  `{"version": 1, "command": "…", "params": {…}}`
/// Response: `{"ok": …}` or `{"error": {"code": "…", "message": "…"}}`
@MainActor
final class AppCommandBridge {
    typealias RequestHandler = AppCommandHandler
    typealias Limits = AppCommandBridgeLimits

    nonisolated let socketPath: String
    nonisolated let limits: AppCommandBridgeLimits
    private nonisolated let listener: CommandSocketListener

    /// Validates and binds `socketPath`, then starts accepting. Throws `AppCommandBridgeError`
    /// without replacing anything already on disk when the path or its directory is unusable.
    init(socketPath: String, limits: Limits = .standard,
         handler: @escaping RequestHandler) throws {
        self.socketPath = socketPath
        self.limits = limits
        let listener = try CommandSocketListener(path: socketPath, limits: limits, handler: handler)
        self.listener = listener
        listener.start()
    }

    var isRunning: Bool { listener.isActive }

    /// Closes the listener and removes the socket file if it is still ours. Idempotent.
    func stop() { listener.stop() }

    deinit { listener.stop() }
}

enum AppCommandBridgeError: Error, Equatable, CustomStringConvertible {
    case invalidSocketPath(String)
    case parentDirectoryUnusable(String)
    case parentDirectoryNotOwned(String)
    case parentDirectoryNotPrivate(String)
    case socketPathOccupied(String)
    case socketCreationFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case socketPermissionsFailed(Int32)
    case socketIdentityFailed(Int32)

    var description: String {
        switch self {
        case .invalidSocketPath(let path):
            return "Command socket path '\(path)' must be absolute and shorter than 104 bytes."
        case .parentDirectoryUnusable(let path):
            return "Command socket directory '\(path)' must exist, be a directory and be writable by its owner."
        case .parentDirectoryNotOwned(let path):
            return "Command socket directory '\(path)' is not owned by the current user."
        case .parentDirectoryNotPrivate(let path):
            return "Command socket directory '\(path)' must be owner-only (chmod 700), not group or other."
        case .socketPathOccupied(let path):
            return "Command socket path '\(path)' already exists; refusing to replace an existing file or socket."
        case .socketCreationFailed(let code):
            return "Could not create the command socket (errno \(code))."
        case .bindFailed(let code):
            return "Could not bind the command socket (errno \(code))."
        case .listenFailed(let code):
            return "Could not listen on the command socket (errno \(code))."
        case .socketPermissionsFailed(let code):
            return "Could not restrict the command socket to the current user (errno \(code))."
        case .socketIdentityFailed(let code):
            return "Could not inspect the command socket it created (errno \(code))."
        }
    }
}

/// Transport-level error replies, so a refused or failed request still satisfies the wire contract.
enum AppCommandWire {
    static func errorReply(code: String, message: String) -> Data {
        let envelope: [String: Any] = ["error": ["code": code, "message": message]]
        var payload = (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]))
            ?? Data(#"{"error":{"code":"internal_error","message":"reply could not be encoded"}}"#.utf8)
        payload.append(0x0A)
        return payload
    }

    static func makesErrorReply(_ data: Data, code: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return false }
        return error["code"] as? String == code
    }
}

/// Bounded single-request Unix socket server behind `AppCommandBridge`.
///
/// Socket work runs on plain dispatch queues, never the main actor, so a slow client cannot
/// stall the app; the request handler is hopped onto the main actor and waited on with a timeout.
final class CommandSocketListener: @unchecked Sendable {
    private struct SocketIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private enum Readiness {
        case ready
        case timedOut
        case failed(Int32)
    }

    private enum ReadOutcome {
        case line(Data)
        case tooLarge
        case timedOut
        case closed
        case failed(Int32)
    }

    private let path: String
    private let limits: AppCommandBridgeLimits
    private let handler: AppCommandHandler
    private let listenFD: Int32
    private let identity: SocketIdentity
    private let acceptQueue = DispatchQueue(label: "dev.tessera.command-socket.accept",
                                           qos: .userInitiated)
    private let connectionQueue = DispatchQueue(label: "dev.tessera.command-socket.connection",
                                                qos: .userInitiated, attributes: .concurrent)
    private let slots: DispatchSemaphore
    private let stateLock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var stopping = false
    private var closed = false

    init(path: String, limits: AppCommandBridgeLimits,
         handler: @escaping AppCommandHandler) throws {
        let addressLength = try CommandSocketListener.validate(path: path)
        self.path = path
        self.limits = limits
        self.handler = handler
        self.slots = DispatchSemaphore(value: max(1, limits.maxConnections))

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppCommandBridgeError.socketCreationFailed(errno) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        let bound: Int32 = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(fd, socketAddress, socklen_t(addressLength))
            }
        }
        guard bound == 0 else {
            let code = errno
            _ = close(fd)
            if code == EADDRINUSE || code == EEXIST {
                throw AppCommandBridgeError.socketPathOccupied(path)
            }
            throw AppCommandBridgeError.bindFailed(code)
        }
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            _ = close(fd)
            _ = unlink(path)
            throw AppCommandBridgeError.socketPermissionsFailed(code)
        }
        guard listen(fd, 16) == 0 else {
            let code = errno
            _ = close(fd)
            _ = unlink(path)
            throw AppCommandBridgeError.listenFailed(code)
        }
        var info = stat()
        guard lstat(path, &info) == 0 else {
            let code = errno
            _ = close(fd)
            _ = unlink(path)
            throw AppCommandBridgeError.socketIdentityFailed(code)
        }
        self.listenFD = fd
        self.identity = SocketIdentity(device: info.st_dev, inode: info.st_ino)
    }

    deinit { stop() }

    var isActive: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !closed
    }

    func start() {
        acceptQueue.async { self.acceptLoop() }
    }

    func stop() {
        stateLock.lock()
        let alreadyStopping = stopping
        stopping = true
        stateLock.unlock()
        guard !alreadyStopping else { return }
        if finished.wait(timeout: .now() + 2) == .timedOut {
            closeListenSocket()
        }
    }

    // MARK: - Destination checks

    /// Absolute path that fits in `sun_path`, inside an existing owner-only directory owned by
    /// this user. Creates, removes and replaces nothing.
    private static func validate(path: String) throws -> Int {
        let pathCapacity = MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        guard path.hasPrefix("/"), path.utf8.count < pathCapacity else {
            throw AppCommandBridgeError.invalidSocketPath(path)
        }
        let parent = (path as NSString).deletingLastPathComponent
        let parentPath = parent.isEmpty ? "/" : parent
        var info = stat()
        guard stat(parentPath, &info) == 0 else {
            throw AppCommandBridgeError.parentDirectoryUnusable(parentPath)
        }
        guard (info.st_mode & 0o170000) == 0o040000, access(parentPath, W_OK | X_OK) == 0 else {
            throw AppCommandBridgeError.parentDirectoryUnusable(parentPath)
        }
        guard info.st_uid == getuid() else {
            throw AppCommandBridgeError.parentDirectoryNotOwned(parentPath)
        }
        guard (info.st_mode & 0o077) == 0 else {
            throw AppCommandBridgeError.parentDirectoryNotPrivate(parentPath)
        }
        return MemoryLayout<sockaddr_un>.size
    }

    // MARK: - Accepting

    private var isStopping: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopping
    }

    private func acceptLoop() {
        while !isStopping {
            switch CommandSocketListener.awaitReady(listenFD, events: Int16(POLLIN),
                                                    deadline: nil, milliseconds: 200) {
            case .ready:
                let connection = accept(listenFD, nil, nil)
                if connection < 0 {
                    if errno == EINTR || errno == ECONNABORTED { continue }
                    if isStopping { break }
                    usleep(10_000)
                    continue
                }
                CommandSocketListener.configure(connection)
                guard slots.wait(timeout: .now()) == .success else {
                    send(AppCommandWire.errorReply(code: "busy",
                                                   message: "Too many command connections."),
                         to: connection)
                    _ = close(connection)
                    continue
                }
                connectionQueue.async { [self] in
                    defer { slots.signal() }
                    serve(connection)
                }
            case .timedOut:
                continue
            case .failed:
                if isStopping { break }
                usleep(10_000)
            }
        }
        closeListenSocket()
        finished.signal()
    }

    private func closeListenSocket() {
        stateLock.lock()
        let shouldClose = !closed
        closed = true
        stateLock.unlock()
        guard shouldClose else { return }
        _ = close(listenFD)
        var info = stat()
        if lstat(path, &info) == 0,
           SocketIdentity(device: info.st_dev, inode: info.st_ino) == identity {
            _ = unlink(path)
        }
    }

    // MARK: - One request per connection

    private func serve(_ fd: Int32) {
        defer { _ = close(fd) }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0, peerUID == getuid() else {
            send(AppCommandWire.errorReply(code: "peer_not_permitted",
                                           message: "This socket serves the current user only."),
                 to: fd)
            return
        }
        switch readRequest(fd) {
        case .line(let request):
            send(reply(for: request), to: fd)
        case .tooLarge:
            send(AppCommandWire.errorReply(
                code: "request_too_large",
                message: "Request lines are limited to \(limits.maxRequestBytes) bytes."), to: fd)
        case .timedOut:
            send(AppCommandWire.errorReply(
                code: "request_timeout",
                message: "No complete request line arrived within \(Int(limits.readTimeout)) s."), to: fd)
        case .closed, .failed:
            return
        }
    }

    private func reply(for request: Data) -> Data {
        let box = ReplyBox()
        let semaphore = DispatchSemaphore(value: 0)
        let handler = self.handler
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let answer = await handler(request)
            box.store(answer)
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + limits.dispatchTimeout) == .success else {
            task.cancel()
            return AppCommandWire.errorReply(
                code: "dispatch_timeout",
                message: "The app did not answer within \(Int(limits.dispatchTimeout)) s.")
        }
        let answer = box.value
        guard !answer.isEmpty else {
            return AppCommandWire.errorReply(code: "empty_response",
                                             message: "The app returned no reply.")
        }
        guard answer.count + 1 <= limits.maxResponseBytes else {
            return AppCommandWire.errorReply(
                code: "response_too_large",
                message: "Replies are limited to \(limits.maxResponseBytes) bytes.")
        }
        guard answer.last != 0x0A else { return answer }
        var framed = answer
        framed.append(0x0A)
        return framed
    }

    private func readRequest(_ fd: Int32) -> ReadOutcome {
        let deadline = Date().addingTimeInterval(limits.readTimeout)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let length = buffer.distance(from: buffer.startIndex, to: newline)
                guard length <= limits.maxRequestBytes else { return .tooLarge }
                return .line(Data(buffer[buffer.startIndex..<newline]))
            }
            guard buffer.count <= limits.maxRequestBytes else { return .tooLarge }
            switch CommandSocketListener.awaitReady(fd, events: Int16(POLLIN), deadline: deadline,
                                                    milliseconds: nil) {
            case .ready:
                break
            case .timedOut:
                return .timedOut
            case .failed(let code):
                return .failed(code)
            }
            let count = chunk.withUnsafeMutableBytes { pointer in
                read(fd, pointer.baseAddress, pointer.count)
            }
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                // A client that shuts down its write side still counts as one complete request.
                guard buffer.count <= limits.maxRequestBytes else { return .tooLarge }
                return buffer.isEmpty ? .closed : .line(buffer)
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                return .failed(errno)
            }
        }
    }

    private func send(_ payload: Data, to fd: Int32) {
        let deadline = Date().addingTimeInterval(limits.writeTimeout)
        payload.withUnsafeBytes { raw in
            guard var base = raw.baseAddress, raw.count > 0 else { return }
            var remaining = raw.count
            while remaining > 0 {
                switch CommandSocketListener.awaitReady(fd, events: Int16(POLLOUT),
                                                         deadline: deadline, milliseconds: nil) {
                case .ready:
                    break
                case .timedOut, .failed:
                    return
                }
                let written = write(fd, base, remaining)
                if written > 0 {
                    base = base.advanced(by: written)
                    remaining -= written
                } else if written < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                } else {
                    return
                }
            }
        }
    }

    // MARK: - Polling

    private static func awaitReady(_ fd: Int32, events: Int16, deadline: Date?,
                                   milliseconds interval: Int32?) -> Readiness {
        while true {
            let timeout: Int32
            if let interval {
                timeout = interval
            } else if let deadline {
                let remaining = deadline.timeIntervalSinceNow
                let rounded = (remaining * 1000).rounded(.up)
                guard rounded > 0 else { return .timedOut }
                timeout = Int32(min(rounded, Double(Int32.max - 1)))
            } else {
                return .timedOut
            }
            var entry = pollfd(fd: fd, events: events, revents: 0)
            let result = poll(&entry, 1, timeout)
            if result < 0 {
                if errno == EINTR { continue }
                return .failed(errno)
            }
            if result == 0 { return .timedOut }
            if entry.revents & Int16(POLLNVAL) != 0 { return .failed(EBADF) }
            if entry.revents & Int16(POLLERR) != 0 { return .failed(ECONNRESET) }
            return .ready
        }
    }

    private static func configure(_ fd: Int32) {
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled,
                       socklen_t(MemoryLayout<Int32>.size))
    }
}

/// Carries the app's reply from the main actor back to the socket queue.
private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Data?

    func store(_ data: Data) {
        lock.lock()
        stored = data
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return stored ?? Data()
    }
}
