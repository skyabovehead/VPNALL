import Foundation
import GuardCore
import os

/// Слушает Unix-сокет. Одно соединение - один запрос.
public final class BridgeServer: @unchecked Sendable {
    static let requestDeadline: TimeInterval = 2
    static let responseDeadline: TimeInterval = 10

    private let path: String
    private let group: gid_t?
    private let handler: BridgeHandler
    private let allowPeer: @Sendable (uid_t) -> Bool
    /// Все соединения сразу. Молчащее живёт не дольше requestDeadline.
    static let maxConnections = 32
    /// Из них status, diagnostics и journal. Для on и off этого предела нет: их число ограничивает BridgeHandler,
    /// поэтому чтением нельзя вытеснить включение защиты.
    static let maxReads = 8
    private let connections = DispatchSemaphore(value: maxConnections)
    private let reads = DispatchSemaphore(value: maxReads)
    /// Соединения, которые ещё обслуживаются.
    private let active = DispatchGroup()
    /// Держится на всё время start и stop: они не пересекаются.
    private let lifecycle = NSLock()
    private var running: Running?

    /// Всё, что принадлежит одному запуску. Дескрипторы закрывает только stop и только после выхода потока приёма.
    private struct Running {
        let listener: Int32
        /// Запись в wakeWrite будит поток приёма, который ждёт на wakeRead.
        let wakeRead: Int32, wakeWrite: Int32
        let finished: DispatchSemaphore
        /// Ставит shutdown: этот запуск больше никого не ждёт.
        let cancelled: OSAllocatedUnfairLock<Bool>
        let socket: SocketID?
    }

    private struct SocketID: Equatable {
        let device: dev_t, inode: ino_t
        init?(_ path: String) {
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    public init(path: String = BridgeProtocol.socketPath, group: gid_t? = gid_t(PeerPolicy.adminGroup),
                handler: BridgeHandler, allowPeer: @escaping @Sendable (uid_t) -> Bool = PeerPolicy.isAdministrator) {
        self.path = path
        self.group = group
        self.handler = handler
        self.allowPeer = allowPeer
    }

    /// Повторный start без stop - ошибка EALREADY. После stop сервер можно запустить снова.
    public func start() throws {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard running == nil else { throw UnixSocket.Failure(code: EALREADY) }
        try prepareDirectory()
        try removeStaleSocket()
        let fd = try UnixSocket.open()
        var wake: [Int32] = [-1, -1]
        var socket: SocketID?
        do {
            // До listen подключиться нельзя, поэтому права успевают встать раньше первого соединения.
            // umask не трогаем: он общий на весь процесс и испортил бы файлы других потоков.
            try UnixSocket.withAddress(path) { bind(fd, $0, $1) }
            socket = SocketID(path)
            if let group { try check(chown(path, geteuid(), group)) }
            try check(chmod(path, 0o660))
            // Клиент может отключиться между poll и accept: блокирующий accept тогда завис бы.
            guard fcntl(fd, F_SETFL, O_NONBLOCK) >= 0 else { throw UnixSocket.Failure() }
            try check(pipe(&wake))
            for end in wake { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
            try check(listen(fd, Int32(Self.maxConnections)))
        } catch {
            for item in [fd] + wake where item >= 0 { close(item) }
            removeSocket(socket)
            throw error
        }
        let current = Running(listener: fd, wakeRead: wake[0], wakeWrite: wake[1],
                              finished: DispatchSemaphore(value: 0),
                              cancelled: OSAllocatedUnfairLock(initialState: false), socket: socket)
        running = current
        Thread.detachNewThread { [self] in
            acceptLoop(current)
            current.finished.signal()
        }
    }

    /// После возврата новых соединений нет, поток приёма завершён, дескрипторы закрыты. Повторный вызов безвреден.
    /// Уже начатые запросы не ждёт: они закончатся сами и ответят, у каждого своё соединение.
    public func stop() { stop(cancelling: false) }

    /// stop, но без ожидания команд: status прерывается, а начатые on и off доработают сами в своей группе процессов.
    /// false, если за `timeout` закончились не все соединения: например, открыто окно пароля.
    public func shutdown(timeout: TimeInterval) -> Bool {
        stop(cancelling: true)
        return active.wait(timeout: .now() + timeout) == .success
    }

    /// launchd останавливает мост сигналом SIGTERM. Срок меньше ExitTimeOut в plist.
    package func exitOnTermination() -> any DispatchSourceSignal {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        source.setEventHandler { [self] in exit(shutdown(timeout: 12) ? 0 : 1) }
        source.resume()
        return source
    }

    private func stop(cancelling: Bool) {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        if cancelling { running?.cancelled.withLock { $0 = true } }
        guard let current = running else { return }
        running = nil
        // Именно запись, а не одно закрытие: копия дескриптора могла попасть в дочерний процесс и задержать конец потока.
        var byte: UInt8 = 0
        while write(current.wakeWrite, &byte, 1) < 0 && errno == EINTR {}
        close(current.wakeWrite)
        current.finished.wait()
        // Только теперь: пока поток жив, номер закрытого дескриптора мог бы достаться чужому сокету.
        close(current.listener)
        close(current.wakeRead)
        removeSocket(current.socket)
    }

    /// Не трогает адрес, если его уже занял другой сервер.
    private func removeSocket(_ socket: SocketID?) {
        if let socket, SocketID(path) == socket { unlink(path) }
    }

    /// Папка должна быть нашей: /var/run доступна для записи не только root.
    private func prepareDirectory() throws {
        let directory = (path as NSString).deletingLastPathComponent
        if mkdir(directory, 0o750) != 0 && errno != EEXIST { throw UnixSocket.Failure() }
        guard let facts = RootPath.facts(directory), !facts.isLink, facts.owner == geteuid(), facts.mode & 0o022 == 0
        else { throw UnixSocket.Failure(code: EPERM) }
        if let group { try check(chown(directory, geteuid(), group)) }
        try check(chmod(directory, 0o750))
    }

    /// Удаляет только сокет. Обычный файл на этом месте - повод остановиться.
    private func removeStaleSocket() throws {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK else { throw UnixSocket.Failure(code: EEXIST) }
        try check(unlink(path))
    }

    private func check(_ result: Int32) throws {
        guard result == 0 else { throw UnixSocket.Failure() }
    }

    /// После запроса клиент только ждёт. Закрыл соединение или прислал что-то ещё - запрос отменён.
    private static func hasLeft(_ client: Int32) -> Bool {
        var byte: UInt8 = 0
        let count = recv(client, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count >= 0 || (errno != EAGAIN && errno != EINTR)
    }

    private func acceptLoop(_ run: Running) {
        let fd = run.listener
        while true {
            var items = [pollfd(fd: run.wakeRead, events: Int16(POLLIN), revents: 0),
                         pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
            let ready = poll(&items, 2, -1)
            if items[0].revents != 0 { return }
            let client = ready > 0 ? accept(fd, nil, nil) : -1
            guard client >= 0 else {
                // Временная нехватка дескрипторов не должна превращаться в холостой цикл. stop заметим на следующем круге.
                if errno != EINTR && errno != EAGAIN { usleep(50_000) }
                continue
            }
            guard connections.wait(timeout: .now()) == .success else {
                // Запрос не читаем: поток приёма ждать не должен. Короткий ответ целиком помещается в пустой буфер.
                UnixSocket.disableSIGPIPE(client)
                Self.send(BridgeResponse(command: nil, failure: .busy), to: client, within: 0.1)
                close(client)
                continue
            }
            active.enter()
            // Поток, а не очередь: у очередей общий предел потоков, и ожидающие соединения заняли бы его целиком.
            Thread.detachNewThread { [self] in
                defer { close(client); connections.signal(); active.leave() }
                serve(client, cancelled: run.cancelled)
            }
        }
    }

    private func serve(_ client: Int32, cancelled: OSAllocatedUnfairLock<Bool>) {
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        UnixSocket.disableSIGPIPE(client)
        guard let uid = UnixSocket.peerUID(client), allowPeer(uid) else { return }
        let cancellation = Cancellation { cancelled.withLock { $0 } || Self.hasLeft(client) }
        let line = try? UnixSocket.readLine(client, limit: BridgeProtocol.maxRequestBytes,
                                            deadline: MonotonicClock.uptime() + Self.requestDeadline)
        let response = line.flatMap(BridgeRequest.decode).map { answer($0, cancellation) }
            ?? BridgeResponse(command: nil, failure: .badRequest)
        Self.send(response, to: client, within: Self.responseDeadline)
    }

    private func answer(_ request: BridgeRequest, _ cancellation: Cancellation) -> BridgeResponse {
        switch request.command {
        case .on, .off, .use, .proxyOn, .proxyOff, .addServer, .removeServer, .profiles: return handler.handle(request, cancellation: cancellation)
        case .status, .diagnostics, .journal:
            guard reads.wait(timeout: .now()) == .success else { return BridgeResponse(command: request.command, failure: .busy) }
            defer { reads.signal() }
            return handler.handle(request, cancellation: cancellation)
        }
    }

    private static func send(_ response: BridgeResponse, to client: Int32, within limit: TimeInterval) {
        guard let data = try? JSONEncoder().encode(response) else { return }
        try? UnixSocket.write(data, to: client, deadline: MonotonicClock.uptime() + limit)
    }
}
