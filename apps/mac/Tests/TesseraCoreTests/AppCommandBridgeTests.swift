import Darwin
import Foundation
import XCTest
@testable import Tessera

/// Transport contract of the opt-in command socket: one JSON line per connection, one reply per
/// line, a private owner-only socket that is never replaced on disk, and bounded reads, writes
/// and connection count. The app's dispatch closure is stubbed here, so these tests cover framing
/// and the socket's lifecycle rather than any command.
@MainActor
final class AppCommandBridgeTests: XCTestCase {
    private var directory: URL!
    private var socketPath = ""

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: "/tmp")
            .appendingPathComponent("tessera-cmd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        socketPath = directory.appendingPathComponent("app.sock").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Framing

    func testRoundTripDeliversOneLineOnTheMainActorAndFramesTheReply() async throws {
        let recorder = RequestRecorder()
        let bridge = try AppCommandBridge(socketPath: socketPath) { request in
            recorder.record(request)
            return Data(#"{"ok":{"pong":true}}"#.utf8)
        }
        defer { bridge.stop() }

        let request = Data(#"{"version":1,"command":"ping","params":{}}"#.utf8)
        let reply = try await roundTrip(to: socketPath, request: request)

        XCTAssertEqual(reply, "{\"ok\":{\"pong\":true}}\n")
        XCTAssertEqual(recorder.requests, [request])
        XCTAssertEqual(recorder.onMainThread, [true])
        XCTAssertTrue(bridge.isRunning)
    }

    func testReplyThatAlreadyEndsInANewlineIsNotDoubled() async throws {
        let bridge = try AppCommandBridge(socketPath: socketPath) { _ in
            Data("{\"ok\":true}\n".utf8)
        }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data("{}\n".utf8))
        XCTAssertEqual(reply, "{\"ok\":true}\n")
    }

    func testPayloadThatIsNotJSONReachesTheAppUnchanged() async throws {
        let recorder = RequestRecorder()
        let bridge = try AppCommandBridge(socketPath: socketPath) { request in
            recorder.record(request)
            return request
        }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data("not json at all".utf8))
        XCTAssertEqual(reply, "not json at all\n")
        XCTAssertEqual(recorder.requests, [Data("not json at all".utf8)])
    }

    func testEmptyReplyBecomesAnError() async throws {
        let bridge = try AppCommandBridge(socketPath: socketPath) { _ in Data() }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data("{}\n".utf8))
        XCTAssertTrue(AppCommandWire.makesErrorReply(Data(reply.utf8), code: "empty_response"))
    }

    // MARK: - Bounds

    func testRequestOverTheLineLimitIsRefusedWithoutReachingTheApp() async throws {
        let recorder = RequestRecorder()
        let bridge = try AppCommandBridge(socketPath: socketPath,
                                          limits: .init(maxRequestBytes: 256)) { request in
            recorder.record(request)
            return Data(#"{"ok":true}"#.utf8)
        }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data(repeating: 0x20, count: 4096))
        XCTAssertTrue(AppCommandWire.makesErrorReply(Data(reply.utf8), code: "request_too_large"))
        XCTAssertTrue(recorder.requests.isEmpty)
    }

    func testReplyOverTheSizeLimitBecomesAnError() async throws {
        let bridge = try AppCommandBridge(socketPath: socketPath,
                                          limits: .init(maxResponseBytes: 64)) { _ in
            Data(repeating: 0x31, count: 256)
        }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data("{}\n".utf8))
        XCTAssertTrue(AppCommandWire.makesErrorReply(Data(reply.utf8), code: "response_too_large"))
    }

    func testAppThatNeverAnswersTimesOut() async throws {
        let bridge = try AppCommandBridge(socketPath: socketPath,
                                          limits: .init(dispatchTimeout: 0.2)) { _ in
            try? await Task.sleep(for: .milliseconds(700))
            return Data(#"{"ok":true}"#.utf8)
        }
        defer { bridge.stop() }

        let reply = try await roundTrip(to: socketPath, request: Data("{}\n".utf8))
        XCTAssertTrue(AppCommandWire.makesErrorReply(Data(reply.utf8), code: "dispatch_timeout"))
    }

    func testConcurrentConnectionsEachGetTheirOwnReply() async throws {
        let bridge = try AppCommandBridge(socketPath: socketPath) { request in
            Data("{\"ok\":\"\(String(decoding: request, as: UTF8.self))\"}".utf8)
        }
        defer { bridge.stop() }

        let path = socketPath
        let replies = try await withThrowingTaskGroup(of: String.self) { group in
            for index in 0..<6 {
                group.addTask { try await roundTrip(to: path, request: Data("ping-\(index)".utf8)) }
            }
            var collected: [String] = []
            for try await reply in group { collected.append(reply) }
            return collected
        }

        XCTAssertEqual(replies.sorted(), (0..<6).map { "{\"ok\":\"ping-\($0)\"}\n" }.sorted())
    }

    // MARK: - Lifecycle and ownership

    func testSocketIsOwnerOnlyAndRemovedOnStop() throws {
        let bridge = try AppCommandBridge(socketPath: socketPath) { _ in Data(#"{"ok":true}"#.utf8) }
        let attributes = try FileManager.default.attributesOfItem(atPath: socketPath)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(permissions & 0o077, 0, "the socket must not be reachable by group or other")
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))

        bridge.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertFalse(bridge.isRunning)
    }

    func testExistingPathIsRefusedAndLeftOnDisk() throws {
        let existing = Data("keep me".utf8)
        try existing.write(to: URL(fileURLWithPath: socketPath))

        XCTAssertThrowsError(try AppCommandBridge(socketPath: socketPath) { _ in Data() }) { error in
            XCTAssertEqual(error as? AppCommandBridgeError, .socketPathOccupied(self.socketPath))
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: socketPath)), existing)
    }

    func testSecondBridgeOnTheSamePathIsRefusedAndTheFirstKeepsServing() async throws {
        let first = try AppCommandBridge(socketPath: socketPath) { _ in Data(#"{"ok":"first"}"#.utf8) }
        defer { first.stop() }
        let path = socketPath

        XCTAssertThrowsError(try AppCommandBridge(socketPath: path) { _ in Data() }) { error in
            XCTAssertEqual(error as? AppCommandBridgeError, .socketPathOccupied(path))
        }
        let reply = try await roundTrip(to: path, request: Data("{}\n".utf8))
        XCTAssertEqual(reply, "{\"ok\":\"first\"}\n")
    }

    func testDirectoryWithGroupOrOtherAccessIsRefused() throws {
        XCTAssertEqual(chmod(directory.path, 0o755), 0)
        XCTAssertThrowsError(try AppCommandBridge(socketPath: socketPath) { _ in Data() }) { error in
            XCTAssertEqual(error as? AppCommandBridgeError, .parentDirectoryNotPrivate(self.directory.path))
        }
    }

    func testMissingDirectoryIsRefused() throws {
        let path = directory.appendingPathComponent("absent/app.sock").path
        XCTAssertThrowsError(try AppCommandBridge(socketPath: path) { _ in Data() }) { error in
            XCTAssertEqual(error as? AppCommandBridgeError,
                           .parentDirectoryUnusable(directory.appendingPathComponent("absent").path))
        }
    }

    func testRelativePathIsRefused() throws {
        XCTAssertThrowsError(try AppCommandBridge(socketPath: "app.sock") { _ in Data() }) { error in
            XCTAssertEqual(error as? AppCommandBridgeError, .invalidSocketPath("app.sock"))
        }
    }
}

// MARK: - Client

/// Requests in these tests leave the main actor so the stubbed app handler can run on it while a
/// client waits on a socket read.
private func roundTrip(to path: String, request: Data, timeout: TimeInterval = 5) async throws -> String {
    let reply = try await Task.detached {
        try SocketClient.exchange(path: path, request: request, timeout: timeout)
    }.value
    return String(decoding: reply, as: UTF8.self)
}

private enum SocketClient {
    enum ClientError: Error, CustomStringConvertible {
        case socket(Int32)
        case connect(Int32)
        case timeout
        case closed

        var description: String {
            switch self {
            case .socket(let code): return "client socket failed (errno \(code))"
            case .connect(let code): return "client connect failed (errno \(code))"
            case .timeout: return "client timed out"
            case .closed: return "client read no reply"
            }
        }
    }

    static func exchange(path: String, request: Data, timeout: TimeInterval) throws -> Data {
        let fd = try connect(path: path)
        defer { _ = close(fd) }
        let deadline = Date().addingTimeInterval(timeout)
        // A refusal can arrive before the request is fully written, so a failed write is only
        // fatal if no reply follows.
        try? write(request, to: fd, deadline: deadline)
        if request.last != 0x0A {
            _ = shutdown(fd, SHUT_WR)
        }
        return try read(from: fd, deadline: deadline)
    }

    private static func connect(path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientError.socket(errno) }
        var enabled: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: Array(path.utf8))
        }
        let result: Int32 = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                Darwin.connect(fd, socketAddress, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let code = errno
            _ = close(fd)
            throw ClientError.connect(code)
        }
        return fd
    }

    private static func write(_ payload: Data, to fd: Int32, deadline: Date) throws {
        var failure: Int32 = 0
        payload.withUnsafeBytes { raw in
            guard var base = raw.baseAddress, raw.count > 0 else { return }
            var remaining = raw.count
            while remaining > 0 {
                guard ready(fd, events: Int16(POLLOUT), deadline: deadline) else {
                    failure = ETIMEDOUT
                    return
                }
                let written = Darwin.write(fd, base, remaining)
                if written > 0 {
                    base = base.advanced(by: written)
                    remaining -= written
                } else if written < 0, errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                } else {
                    failure = errno
                    return
                }
            }
        }
        if failure != 0 { throw ClientError.connect(failure) }
    }

    private static func read(from fd: Int32, deadline: Date) throws -> Data {
        var reply = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        while true {
            guard ready(fd, events: Int16(POLLIN), deadline: deadline) else { throw ClientError.timeout }
            let count = chunk.withUnsafeMutableBytes { pointer in
                Darwin.read(fd, pointer.baseAddress, pointer.count)
            }
            if count > 0 {
                reply.append(contentsOf: chunk[0..<count])
            } else if count == 0 {
                guard !reply.isEmpty else { throw ClientError.closed }
                return reply
            } else if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                continue
            } else {
                throw ClientError.connect(errno)
            }
        }
    }

    private static func ready(_ fd: Int32, events: Int16, deadline: Date) -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        var entry = pollfd(fd: fd, events: events, revents: 0)
        let timeout = Int32(min((remaining * 1000).rounded(.up), Double(Int32.max - 1)))
        let result = poll(&entry, 1, timeout)
        if result < 0 { return errno == EINTR }
        guard result > 0 else { return false }
        return entry.revents & (events | Int16(POLLHUP)) != 0
    }
}

/// Records what reached the app handler, from the main actor.
private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [Data] = []
    private var mainThread: [Bool] = []

    func record(_ request: Data, onMain: Bool = Thread.isMainThread) {
        lock.lock()
        lines.append(request)
        mainThread.append(onMain)
        lock.unlock()
    }

    var requests: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    var onMainThread: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return mainThread
    }
}
