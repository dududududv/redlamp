import Darwin
import Foundation

/// One local, user-authorized conversation. No discovery service or persistent token.
/// The directory is owner-only. The second UUID stays off disk and is checked for every request.
public final class DesktopLink: Sendable {
    public enum Failure: Error { case unavailable, invalid, oversized }
    public let code: String
    private let source: any DispatchSourceRead
    private static let maxRequest = 16384
    private static let maxReply = 2_097_152

    private static func directory(_ id: UUID) -> String {
        "/private/tmp/redlamp-\(id.uuidString)"
    }

    private static func stream() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        return fd
    }

    private static func configure(_ fd: Int32, timeout: Int) throws {
        var uid = uid_t(), gid = gid_t()
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        var one: Int32 = 1
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout.size(ofValue: limit))) == 0
        else { throw Failure.unavailable }
    }

    private static func endpoint(_ id: UUID, _ action: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let path = (directory(id) + "/editor").utf8CString
        try withUnsafeMutableBytes(of: &address.sun_path) { bytes in
            guard path.count <= bytes.count else { throw Failure.invalid }
            bytes.copyBytes(from: path.map { UInt8(bitPattern: $0) })
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                action($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw Failure.unavailable }
    }

    private static func receive(_ fd: Int32, limit: Int) throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 8192)
        var message = Data()
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 {
                return message
            }
            if count < 0, errno == EINTR {
                continue
            }
            guard count > 0 else { throw Failure.unavailable }
            guard message.count + count <= limit else { throw Failure.oversized }
            message.append(contentsOf: buffer.prefix(count))
        }
    }

    private static func send(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw Failure.invalid }
            var sent = 0
            while sent < bytes.count {
                let n = write(fd, base.advanced(by: sent), bytes.count - sent)
                if n < 0, errno == EINTR {
                    continue
                }
                guard n > 0 else { throw Failure.unavailable }
                sent += n
            }
        }
        shutdown(fd, SHUT_WR)
    }

    public init(respond: @escaping @MainActor @Sendable (Data) async -> Data) throws {
        let id = UUID(), secret = UUID().uuidString
        code = id.uuidString + "." + secret
        let dir = Self.directory(id)
        let server = try Self.stream()
        guard mkdir(dir, 0o700) == 0 else {
            close(server)
            throw Failure.unavailable
        }
        do {
            try Self.endpoint(id) { bind(server, $0, $1) }
            guard listen(server, 4) == 0, fcntl(server, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.unavailable }
        } catch {
            close(server)
            unlink(dir + "/editor")
            rmdir(dir)
            throw error
        }
        let queue = DispatchQueue(label: "app.redlamp.editor-link", qos: .userInitiated)
        source = DispatchSource.makeReadSource(fileDescriptor: server, queue: queue)
        let slots = DispatchSemaphore(value: 2)
        source.setEventHandler {
            let client = accept(server, nil, nil)
            guard client >= 0 else { return }
            guard slots.wait(timeout: .now()) == .success else { close(client); return }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard fcntl(client, F_SETFL, 0) == 0 else { throw Failure.unavailable }
                    try Self.configure(client, timeout: 3)
                    let packet = try Self.receive(client, limit: Self.maxRequest)
                    guard packet.starts(with: secret.utf8) else { throw Failure.invalid }
                    let request = Data(packet.dropFirst(secret.utf8.count))
                    Task.detached {
                        defer { close(client); slots.signal() }
                        let reply = await respond(request)
                        if reply.count <= Self.maxReply {
                            try? Self.send(reply, to: client)
                        }
                    }
                } catch {
                    close(client)
                    slots.signal()
                }
            }
        }
        source.setCancelHandler {
            close(server)
            unlink(dir + "/editor")
            rmdir(dir)
        }
        source.resume()
    }

    deinit { source.cancel() }

    /// Blocking stdio client. Connecting never launches Redlamp.
    public static func request(_ data: Data, code: String) throws -> Data {
        let parts = code.components(separatedBy: ".")
        guard parts.count == 2, let id = UUID(uuidString: parts[0]),
              UUID(uuidString: parts[1]) != nil, data.count <= maxRequest - 36 else { throw Failure.invalid }
        var info = stat()
        guard lstat(directory(id), &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        let client = try stream()
        defer { close(client) }
        try endpoint(id) { connect(client, $0, $1) }
        try configure(client, timeout: 30)
        try send(Data(parts[1].utf8) + data, to: client)
        let reply = try receive(client, limit: maxReply)
        guard !reply.isEmpty else { throw Failure.unavailable }
        return reply
    }
}
