import Foundation
import GuardCore

/// Подкоманды vpn-guard.sh, которые мост вправе запускать. set-conf, second-user, daemon и watchdog сюда намеренно не входят.
public enum ScriptAction: String, CaseIterable, Sendable {
    case status, test, on, off, use, profiles
    case proxyOn = "proxy-on", proxyOff = "proxy-off"
    case addServer = "add-server", removeServer = "remove-server"

    var needsServer: Bool { self == .use || self == .removeServer }
    var changesState: Bool { self != .status && self != .test }

    /// Сколько мост ждёт ответа. status и test по истечении прерываются, on и off - нет.
    var timeout: TimeInterval {
        switch self {
        case .status: 25
        case .test: 50
        case .on, .use, .profiles: 130
        case .off: 270
        case .proxyOn, .proxyOff: 100
        case .addServer, .removeServer: 40
        }
    }

    /// Аварийный предел для on и off. Внутренние пределы off складываются примерно в 10 минут,
    /// дольше работает только зависший скрипт.
    static let hardLimit: TimeInterval = 900

    /// Наибольшее время ответа вместе с ожиданием метки и завершением группы.
    var worstCase: TimeInterval { timeout + ProcessGroup.termGrace + ProcessGroup.killGrace + 2 * OperationLock.patience }
}

public struct ScriptResult: Equatable, Sendable {
    public var exitCode: Int32
    public var output: String
    public init(exitCode: Int32, output: String) {
        self.exitCode = exitCode
        self.output = output
    }
}

public struct BridgeError: Error, Equatable {
    public let failure: BridgeFailure
    public init(_ failure: BridgeFailure) { self.failure = failure }
}

public protocol GuardExecuting: Sendable {
    /// status и test: возвращается, только когда не осталось ни одного процесса команды.
    /// `limit` может лишь сократить обычный предел времени.
    ///
    /// on и off: `limit` и `cancellation` действуют только до запуска. Начатая команда доводится до конца,
    /// даже если вызов уже вернул `stillRunning`.
    /// `expected` - поколение, для которого дано согласие: если с тех пор была другая команда, бросает `stateChanged`.
    ///
    /// `server` нужен только для use и removeServer. Есть ли он в списке, проверяет сам скрипт.
    /// `config` нужен только для addServer: скрипт читает его из stdin и проверяет сам.
    func run(_ action: ScriptAction, server: ServerName?, config: Data?, profileMode: ProfileMode?, limit: TimeInterval?, cancellation: Cancellation, expected: Generation??) throws -> ScriptResult
    func generation() -> Generation?
    /// Идёт чья-то команда, в том числе запущенная из терминала или прежним мостом.
    func isBusy() -> Bool
    func journal() throws -> String
}

/// Запускает установленный vpn-guard.sh. Путь - константа. Из запроса в аргументы попадает только элемент enum и проверенные `ServerName` или `ProfileMode`,
/// файлы WireGuard идут через stdin.
public struct GuardScript: GuardExecuting {
    public static let path = "/Library/Application Support/vpn-guard/vpn-guard.sh"
    public static let logs = ["/var/log/vpn-guard.log", "/var/log/vpn-guard-watchdog.log"]
    /// Тот же файл, что LOCK в vpn-guard.sh. Писать в его папку может только root.
    public static let lockPath = (path as NSString).deletingLastPathComponent + "/operation.lock"
    /// Папка сокета: её создаёт мост, и писать в неё тоже может только root.
    public static let scratch = (BridgeProtocol.socketPath as NSString).deletingLastPathComponent
    static let outputLimit = 256 * 1024
    static let logTail = 64 * 1024

    private let path: String
    private let lockPath: String
    private let logs: [String]
    private let logOwner: uid_t
    private let scratch: String
    private let timeout: TimeInterval?
    private let hardLimit: TimeInterval
    private let clock: BridgeClock
    private let signal: @Sendable (pid_t, Int32) -> Void
    private let check: @Sendable (String) -> RootPath.Verdict
    /// Застрявшие status и test. Пока они живы, новые не запускаются: иначе каждый опрос добавлял бы процесс.
    private let stuck = StuckGroups()

    public init() {
        self.init(path: Self.path, lockPath: Self.lockPath, scratch: Self.scratch, logs: Self.logs, logOwner: 0, timeout: nil, check: { RootPath.check($0) })
    }

    /// Для тестов на временных файлах.
    package init(path: String, lockPath: String, scratch: String, logs: [String], logOwner: uid_t, timeout: TimeInterval?,
                 hardLimit: TimeInterval = ScriptAction.hardLimit, clock: BridgeClock = BridgeClock(),
                 signal: @escaping @Sendable (pid_t, Int32) -> Void = { kill($0, $1) },
                 check: @escaping @Sendable (String) -> RootPath.Verdict) {
        self.path = path
        self.lockPath = lockPath
        self.logs = logs
        self.logOwner = logOwner
        self.scratch = scratch
        self.timeout = timeout
        self.hardLimit = hardLimit
        self.clock = clock
        self.signal = signal
        self.check = check
    }

    /// Ошибку здесь не прячем за «занято»: её назовёт сам запуск.
    public func isBusy() -> Bool { (try? OperationLock(path: lockPath).isFree()) == false }
    public func generation() -> Generation? { OperationLock(path: lockPath).generation() }

    public func run(_ action: ScriptAction, server: ServerName? = nil, config: Data? = nil, profileMode: ProfileMode? = nil, limit: TimeInterval? = nil, cancellation: Cancellation = .never,
                    expected: Generation?? = nil) throws -> ScriptResult {
        switch check(path) {
        case .trusted: break
        case .missing: throw BridgeError(.guardMissing)
        case .unsafe: throw BridgeError(.guardUnsafe)
        }
        guard action.needsServer == (server != nil), (action == .addServer) == (config != nil),
              (action == .profiles) == (profileMode != nil), profileMode?.isValid != false else { throw BridgeError(.badRequest) }
        let full = timeout ?? action.timeout, limit = min(limit ?? full, full)
        do {
            return action.changesState
                ? try change(action, server, config, profileMode, limit, cancellation, expected)
                : try observe(action, limit, cancellation)
        } catch is UnixSocket.Failure {
            throw BridgeError(.internalError)
        }
    }

    private func start(_ action: ScriptAction, _ server: ServerName?, _ config: Data? = nil, _ profileMode: ProfileMode? = nil, inherited: Int32?) throws -> ProcessGroup {
        let arguments = profileMode?.arguments ?? server.map { [$0.text] } ?? config.map { _ in ["-"] } ?? []
        return try ProcessGroup(["/bin/bash", path, action.rawValue] + arguments, environment: ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"],
                         input: config, scratch: scratch, outputLimit: Self.outputLimit, inherited: inherited, signal: signal)
    }

    /// Ничего не меняет, поэтому прерывать можно в любой момент.
    private func observe(_ action: ScriptAction, _ limit: TimeInterval, _ cancellation: Cancellation) throws -> ScriptResult {
        let lock = OperationLock(path: lockPath), before = lock.generation()
        guard try lock.isFree() else { throw BridgeError(.busy) }
        if cancellation.isCancelled() { throw BridgeError(.cancelled) }
        guard stuck.isEmpty else { throw BridgeError(.helperStuck) }
        let group = try start(action, nil, inherited: nil)
        let interrupted = group.wait(until: clock.uptime() + limit, clock: clock, cancellation: cancellation)
        guard let code = group.finish(stuck: stuck) else { throw BridgeError(.helperStuck) }
        switch interrupted {
        case .cancelled: throw BridgeError(.cancelled)
        case .timedOut: throw BridgeError(.timedOut)
        case .exited, nil: break
        }
        // Команда могла начаться, а то и закончиться, пока status собирал ответ: он видел середину.
        guard try lock.isFree(), before == nil || lock.generation() == before else { throw BridgeError(.busy) }
        return ScriptResult(exitCode: code, output: group.text())
    }

    private func change(_ action: ScriptAction, _ server: ServerName?, _ config: Data?, _ profileMode: ProfileMode?, _ limit: TimeInterval, _ cancellation: Cancellation,
                        _ expected: Generation??) throws -> ScriptResult {
        let lock = OperationLock(path: lockPath)
        guard let held = try lock.acquire() else { throw BridgeError(.busy) }
        let group: ProcessGroup
        do {
            // Проверка после захвата: теперь состояние уже никто не изменит.
            if let expected, !matches(lock, held, expected) { throw BridgeError(.stateChanged) }
            if cancellation.isCancelled() { throw BridgeError(.cancelled) }
            try OperationLock.mark(held)
            group = try start(action, server, config, profileMode, inherited: held)
        } catch {
            close(held)
            throw error
        }
        // Отсюда команду не прерывают ни уход клиента, ни остановка моста, ни срок ответа: половина off хуже долгого off.
        let started = clock.uptime()
        if group.wait(until: started + limit, clock: clock, cancellation: cancellation) != nil {
            Thread.detachNewThread { [hardLimit, clock] in
                _ = group.wait(until: started + hardLimit, clock: clock, cancellation: .never)
                _ = group.finish()
                close(held)
            }
            throw BridgeError(.stillRunning)
        }
        let code = group.finish()
        close(held)
        // Метка всё ещё занята: потомок ушёл из группы и может менять сеть.
        guard let code, try lock.isFree() else { throw BridgeError(.helperStuck) }
        return ScriptResult(exitCode: code, output: group.text())
    }

    /// Файл метки создаёт сам захват, поэтому «команд ещё не было» - это пустой файл.
    private func matches(_ lock: OperationLock, _ held: Int32, _ expected: Generation?) -> Bool {
        if let expected { return lock.generation() == expected }
        var info = stat()
        return fstat(held, &info) == 0 && info.st_size == 0
    }

    public func journal() throws -> String {
        logs.map { "== \($0)\n" + (tail($0) ?? "(нет файла или он недоступен)") }.joined(separator: "\n")
    }

    /// Конец файла. O_NOFOLLOW и проверка владельца не дают подсунуть вместо журнала ссылку на чужой файл.
    private func tail(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == logOwner else { return nil }
        let start = max(0, info.st_size - off_t(Self.logTail))
        var buffer = [UInt8](repeating: 0, count: Self.logTail)
        let count = pread(fd, &buffer, buffer.count, start)
        guard count >= 0 else { return nil }
        var data = Data(buffer[..<count])
        // Первая строка обрезана посередине: отбрасываем её.
        if start > 0, let newline = data.firstIndex(of: 0x0A) { data = data[data.index(after: newline)...] }
        return String(decoding: data, as: UTF8.self)
    }
}
