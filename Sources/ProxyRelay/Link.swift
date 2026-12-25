import Foundation
import Network
import os

public enum ProxyFailure: Error, Equatable, Sendable {
    /// До прокси не достучаться.
    case unreachable
    /// Прокси не принял логин или пароль.
    case badLogin
    /// Отвечает не так, как прокси этого вида.
    case notAProxy
    /// Прокси принял просьбу и промолчал. По HTTP не понять, кто виноват: сайт или прокси.
    case silent
    /// Сам прокси работает, но этот сайт не открыл.
    case siteRefused
}

/// Соединение с чтением по частям. Одним `Link` пользуется одна задача, поэтому остаток не защищён.
final class Link {
    static let headLimit = 64 * 1024
    let connection: NWConnection
    private(set) var rest = Data()

    init(_ connection: NWConnection) { self.connection = connection }

    /// Без настройки прокси самой macOS: иначе посредник ходил бы сам в себя.
    static func parameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 15
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 60
        tcp.noDelay = true
        let parameters = NWParameters(tls: nil, tcp: tcp)
        parameters.preferNoProxies = true
        return parameters
    }

    static func open(host: String, port: UInt16) async throws -> Link {
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters())
        do { try await connection.becomeReady() } catch { connection.cancel(); throw ProxyFailure.unreachable }
        return Link(connection)
    }

    /// Заголовок до пустой строки включительно. То, что пришло следом, остаётся в `rest`.
    func readHead() async throws -> Data {
        var searched = 0
        while true {
            if let end = rest[(rest.startIndex + searched)...].range(of: Data("\r\n\r\n".utf8)) {
                let head = Data(rest[..<end.upperBound])
                rest = Data(rest[end.upperBound...])
                return head
            }
            searched = max(0, rest.count - 3)
            guard rest.count < Self.headLimit else { throw ProxyFailure.notAProxy }
            // Закрыл, не сказав ни слова, - это молчание, а оборвал на полуслове - непонятный ответ.
            guard let more = try await connection.receive() else { throw rest.isEmpty ? ProxyFailure.unreachable : .notAProxy }
            rest.append(more)
        }
    }

    func read(_ count: Int) async throws -> [UInt8] {
        while rest.count < count {
            guard let more = try await connection.receive() else { throw rest.isEmpty ? ProxyFailure.unreachable : .notAProxy }
            rest.append(more)
        }
        defer { rest = Data(rest.dropFirst(count)) }
        return Array(rest.prefix(count))
    }

    func takeRest() -> Data { defer { rest = Data() }; return rest }
}

/// Продолжение, которое сработает один раз, сколько бы раз ни сменилось состояние соединения.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, any Error>?
    init(_ continuation: CheckedContinuation<Void, any Error>) { self.continuation = continuation }
    func finish(_ result: Result<Void, any Error>) {
        lock.lock(); let waiting = continuation; continuation = nil; lock.unlock()
        waiting?.resume(with: result)
    }
}

extension NWConnection {
    func becomeReady() async throws {
        try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            stateUpdateHandler = { state in
                switch state {
                case .ready: once.finish(.success(()))
                // waiting: сети нет или отказ. Ждать нечего: браузер повторит сам.
                case .waiting(let error), .failed(let error): once.finish(.failure(error))
                case .cancelled: once.finish(.failure(CancellationError()))
                default: break
                }
            }
            start(queue: DispatchQueue(label: "vpnall.proxy.connection"))
        }
    }

    /// nil - другая сторона больше ничего не пришлёт.
    func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                // ENODATA - конец, о котором macOS уже сказала вместе с последними данными.
                else if case .posix(.ENODATA)? = error { continuation.resume(returning: nil) }
                else if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: isComplete ? nil : Data()) }
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Закрыть только свою половину: ответ ещё может идти.
    func finishSending() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }
}

/// Выполнить, но не дольше срока: по его истечении соединения рвутся, и ожидание внутри `body` заканчивается ошибкой `unreachable`.
func within<T>(_ seconds: Double, _ connections: NWConnection..., isolation: isolated (any Actor)? = #isolation, body: () async throws -> T) async throws -> T {
    let isLate = OSAllocatedUnfairLock(initialState: false)
    let timer = Task {
        try await Task.sleep(for: .seconds(seconds))
        isLate.withLock { $0 = true }
        for connection in connections { connection.cancel() }
    }
    defer { timer.cancel() }
    do { return try await body() } catch { throw isLate.withLock { $0 } ? ProxyFailure.unreachable : error }
}
