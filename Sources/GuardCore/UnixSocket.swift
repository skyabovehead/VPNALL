import Foundation

/// Минимальные обёртки над Unix-сокетом. Все ожидания ограничены общим сроком, а не сроком одного чтения:
/// иначе собеседник, присылающий по байту, держал бы соединение бесконечно.
/// Срок (`deadline`) - по MonotonicClock.uptime.
public enum UnixSocket {
    public struct Failure: Error, Equatable {
        public let code: Int32
        public init(code: Int32 = errno) { self.code = code }
        public var text: String { String(cString: strerror(code)) }
    }

    public static func open() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure() }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        disableSIGPIPE(fd)
        return fd
    }

    /// Запись в закрытое соединение должна вернуть ошибку, а не убить процесс.
    public static func disableSIGPIPE(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Вызывает connect или bind с адресом `path`.
    public static func withAddress(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure(code: ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else { throw Failure() }
    }

    public static func peerUID(_ fd: Int32) -> uid_t? {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 ? uid : nil
    }

    public static func write(_ data: Data, to fd: Int32, deadline: TimeInterval) throws {
        var rest = data[...]
        while !rest.isEmpty {
            try wait(fd, for: POLLOUT, deadline: deadline)
            // MSG_DONTWAIT: ядро возьмёт сколько есть места и вернёт управление.
            let count = rest.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if count >= 0 { rest = rest.dropFirst(count) }
            else if errno != EINTR && errno != EAGAIN { throw Failure() }
        }
    }

    /// Читает до конца потока. Лишнее сверх `limit` вычитывает и выбрасывает, чтобы пишущий не завис.
    public static func readToEnd(_ fd: Int32, limit: Int, deadline: TimeInterval) throws -> (data: Data, truncated: Bool) {
        var result = Data(), truncated = false
        while let chunk = try readChunk(fd, max: 65_536, deadline: deadline) {
            let room = limit - result.count
            result.append(chunk.prefix(room))
            if chunk.count > room { truncated = true }
        }
        return (result, truncated)
    }

    /// Читает одну строку вместе с \n. nil, если строка длиннее `limit` или поток кончился раньше.
    public static func readLine(_ fd: Int32, limit: Int, deadline: TimeInterval) throws -> Data? {
        var result = Data()
        while result.count < limit, let chunk = try readChunk(fd, max: limit - result.count, deadline: deadline) {
            result.append(chunk)
            if let end = result.firstIndex(of: 0x0A) { return end == result.index(before: result.endIndex) ? result : nil }
        }
        return nil
    }

    private static func readChunk(_ fd: Int32, max: Int, deadline: TimeInterval) throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: max)
        while true {
            try wait(fd, for: POLLIN, deadline: deadline)
            let count = read(fd, &buffer, max)
            if count > 0 { return Data(buffer[..<count]) }
            if count == 0 { return nil }
            if errno != EINTR && errno != EAGAIN { throw Failure() }
        }
    }

    private static func wait(_ fd: Int32, for events: Int32, deadline: TimeInterval) throws {
        while true {
            let left = deadline - MonotonicClock.uptime()
            guard left > 0 else { throw Failure(code: ETIMEDOUT) }
            var item = pollfd(fd: fd, events: Int16(events), revents: 0)
            let result = poll(&item, 1, Int32(min(left * 1000 + 1, 60_000)))
            if result > 0 { return }
            if result < 0 && errno != EINTR { throw Failure() }
        }
    }
}
