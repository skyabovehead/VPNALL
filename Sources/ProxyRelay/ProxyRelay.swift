import Foundation
import Network
import os

/// Посредник на 127.0.0.1. Программы приходят к нему без пароля, а он входит на прокси владельца.
/// Напрямую не соединяет никогда: не ответил прокси - не открылся и сайт.
public final class ProxyRelay: Sendable {
    /// Тот же номер, что PROXY_PORT в vpn-guard.sh. Постоянный, чтобы ничего не передавать через мост.
    public static let port: UInt16 = 17895
    static let sessionLimit = 400

    private struct State {
        var listener: NWListener?
        var sessions: [ObjectIdentifier: NWConnection] = [:]
    }
    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let upstream: Upstream
    private let headDeadline: Double
    /// Как прошла очередная попытка: nil, если прокси соединил. Отказ одного сайта сюда не попадает.
    private let report: @Sendable (ProxyFailure?) -> Void

    public convenience init(_ settings: ProxySettings, report: @escaping @Sendable (ProxyFailure?) -> Void) {
        self.init(Upstream(settings: settings), headDeadline: 30, report: report)
    }

    init(_ upstream: Upstream, headDeadline: Double, report: @escaping @Sendable (ProxyFailure?) -> Void) {
        self.upstream = upstream
        self.headDeadline = headDeadline
        self.report = report
    }

    deinit { stop() }

    /// Проверка прокси до включения: вход и соединение с сайтом Apple, без отправки ему данных.
    public static func check(_ settings: ProxySettings) async -> ProxyFailure? { await check(Upstream(settings: settings), site: "www.apple.com") }

    static func check(_ upstream: Upstream, site: String) async -> ProxyFailure? {
        do { try await upstream.connect(to: site, 443).connection.cancel(); return nil }
        catch { return error as? ProxyFailure ?? .unreachable }
    }

    /// Возвращается, когда порт уже слушается. Ошибка - порт занят.
    @discardableResult
    public func start(port: UInt16 = ProxyRelay.port) async throws -> UInt16 {
        Self.raiseFileLimit()
        let parameters = Link.parameters()
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            accept(connection)
        }
        state.withLockUnchecked { $0.listener = listener }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let waiting = OSAllocatedUnfairLock(uncheckedState: Optional(continuation))
            let finish = { @Sendable (result: Result<Void, any Error>) in
                waiting.withLockUnchecked { let value = $0; $0 = nil; return value }?.resume(with: result)
            }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .waiting(let error), .failed(let error): listener.cancel(); finish(.failure(error))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "vpnall.proxy.listener"))
        }
        return listener.port?.rawValue ?? port
    }

    public func stop() {
        let (listener, sessions) = state.withLockUnchecked { state in
            defer { state = State() }
            return (state.listener, Array(state.sessions.values))
        }
        listener?.cancel()
        for connection in sessions { connection.cancel() }
    }

    /// Программе с окнами macOS даёт 256 открытых файлов, а браузер держит сотни соединений.
    private static func raiseFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 4096 else { return }
        limit.rlim_cur = min(4096, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    /// Соединения, которые рвёт stop. false - посредник остановлен или соединений слишком много.
    private func track(_ connection: NWConnection) -> Bool {
        state.withLockUnchecked { state in
            guard state.listener != nil, state.sessions.count < Self.sessionLimit * 2 else { return false }
            state.sessions[ObjectIdentifier(connection)] = connection
            return true
        }
    }

    private func forget(_ connection: NWConnection) {
        state.withLockUnchecked { _ = $0.sessions.removeValue(forKey: ObjectIdentifier(connection)) }
        connection.cancel()
    }

    var sessionCount: Int { state.withLockUnchecked { $0.sessions.count } }

    private func accept(_ client: NWConnection) {
        guard track(client) else { client.cancel(); return }
        Task { [self] in
            defer { forget(client) }
            do {
                try await client.becomeReady()
                try await serve(Link(client))
            } catch {}
        }
    }

    private func serve(_ client: Link) async throws {
        let head = try await within(headDeadline, client.connection) { try await client.readHead() }
        guard let request = HTTPHead(head) else { return try await refuse(client, "400 Bad Request", "Непонятный запрос.") }
        let site: Link
        do {
            site = try await open(request)
            report(nil)
        } catch let failure as ProxyFailure {
            if failure == .siteRefused { report(nil) } else { report(failure) }
            return try await refuse(client, "502 Bad Gateway", Self.explain(failure))
        }
        guard track(site.connection) else { site.connection.cancel(); return }
        defer { forget(site.connection) }
        if request.path == nil { try await client.connection.send(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)) }
        // Остаток после заголовка: начало данных, которое программа прислала, не дожидаясь ответа.
        let fromClient = client.takeRest(), fromSite = site.takeRest()
        let a = client.connection, b = site.connection
        // Обычный запрос прокси проверяет не при соединении, а в ответе.
        let mayRefuse = request.path != nil && upstream.settings.kind == .http
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await Self.upload(fromClient, a, b) }
            group.addTask { [self] in await download(fromSite, b, a, mayRefuse: mayRefuse) }
        }
    }

    /// Соединение, готовое к данным. Для обычного запроса заголовок уже отправлен.
    private func open(_ request: HTTPHead) async throws -> Link {
        guard request.path != nil else { return try await upstream.connect(to: request.host, request.port) }
        let full = upstream.settings.kind == .http
        let link = try await full
            ? Link.open(host: upstream.settings.host, port: upstream.settings.port)
            : upstream.connect(to: request.host, request.port)
        do {
            try await link.connection.send(request.forwarded(full: full, authorization: upstream.authorization))
            return link
        } catch {
            link.connection.cancel()
            throw ProxyFailure.unreachable
        }
    }

    private static func upload(_ first: Data, _ client: NWConnection, _ site: NWConnection) async {
        do {
            var next: Data? = first
            while let data = next {
                // Сайт вправе не дочитать запрос и всё же ответить: ответу это не мешает.
                do { if !data.isEmpty { try await site.send(data) } } catch { return }
                next = try await client.receive()
            }
            try? await site.finishSending()
        } catch {
            // Программа ушла: сайт держать незачем.
            site.cancel()
        }
    }

    private func download(_ first: Data, _ site: NWConnection, _ client: NWConnection, mayRefuse: Bool) async {
        do {
            var start = first
            if mayRefuse {
                while start.count < 12, let more = try await site.receive() { start.append(more) }
                // 407 показывать нельзя: браузер стал бы спрашивать пароль, который посредник и так знает.
                if HTTPHead.status(start) == 407 {
                    report(.badLogin)
                    site.cancel()
                    try await refuse(Link(client), "502 Bad Gateway", Self.explain(.badLogin))
                    client.cancel()
                    return
                }
            }
            if !start.isEmpty { try await client.send(start) }
            while let data = try await site.receive() { try await client.send(data) }
            try await client.finishSending()
        } catch {
            // Ответ оборвался. Программа должна увидеть обрыв, а не обычный конец.
            site.cancel()
            client.forceCancel()
        }
    }

    private func refuse(_ client: Link, _ status: String, _ text: String) async throws {
        let body = Data("<!doctype html><meta charset=utf-8><title>VPNALL</title><h1>VPNALL</h1><p>\(text)".utf8)
        try await client.connection.send(Data("HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8) + body)
        try await client.connection.finishSending()
        // Дать программе дочитать ответ: сразу оборванное соединение она приняла бы за сбой.
        _ = try? await within(2, client.connection) { while try await client.connection.receive() != nil {} }
    }

    private static func explain(_ failure: ProxyFailure) -> String {
        switch failure {
        case .unreachable: "Прокси не отвечает."
        case .silent: "Прокси не ответил вовремя."
        case .badLogin: "Прокси не принял логин или пароль."
        case .notAProxy: "По этому адресу отвечает не прокси или прокси другого вида."
        case .siteRefused: "Прокси не смог открыть этот сайт."
        }
    }
}
