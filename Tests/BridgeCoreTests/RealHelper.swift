import Foundation
import GuardCore
import Testing
@testable import BridgeCore

/// Настоящий bash-скрипт Helpers/fake-guard.sh во временной папке. Root не нужен, система не меняется.
final class RealHelper: Sendable {
    /// Имя с пробелом и $(...) доказывает, что путь не проходит через разбор shell.
    let directory: TemporaryDirectory
    let path: String
    var lock: OperationLock { OperationLock(path: directory.file("operation.lock")) }

    init(state: String = "off") throws {
        directory = try TemporaryDirectory()
        let source = try #require(Bundle.module.url(forResource: "fake-guard", withExtension: "sh", subdirectory: "Helpers"))
        path = try directory.write(String(contentsOf: source, encoding: .utf8), to: "guard $(touch pwned); x.sh")
        _ = try directory.write(state + "\n", to: "state")
        _ = try directory.write("", to: "log")
    }
    /// Проваленный тест не должен оставить процессы.
    deinit { for pid in pids + escaped where pid > 1 { kill(pid, SIGKILL) } }

    func behave(_ how: String, on action: ScriptAction) throws { _ = try directory.write(how + "\n", to: "how.\(action.rawValue)") }
    func normal(_ action: ScriptAction) throws { try FileManager.default.removeItem(atPath: directory.file("how.\(action.rawValue)")) }

    func script(timeout: TimeInterval? = 20, hardLimit: TimeInterval = 900, clock: BridgeClock = BridgeClock(),
                signal: @escaping @Sendable (pid_t, Int32) -> Void = { kill($0, $1) }) -> GuardScript {
        GuardScript(path: path, lockPath: lock.path, scratch: directory.path, logs: [], logOwner: getuid(), timeout: timeout,
                    hardLimit: hardLimit, clock: clock, signal: signal, check: { _ in .trusted })
    }

    func handler(_ authorization: any AuthorizationChecking = FakeAuthorization(), timeout: TimeInterval? = 20, confirm: TimeInterval = 10) -> BridgeHandler {
        BridgeHandler(script: script(timeout: timeout), authorization: authorization,
                      timing: .init(authorization: 5, confirmOn: confirm, confirmOff: confirm, pollInterval: 0.02, confirmGap: 0.1))
    }

    /// Отпускает команду, начатую в режиме slow.
    func letGo() throws { _ = try directory.write("", to: "go") }

    private func numbers(_ name: String) -> [pid_t] {
        (try? String(contentsOfFile: directory.file(name), encoding: .utf8))?.split(separator: "\n").compactMap { pid_t($0) } ?? []
    }
    var pids: [pid_t] { numbers("pids") }
    var escaped: [pid_t] { numbers("escaped") }
    var log: [String] { ((try? String(contentsOfFile: directory.file("log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    var state: String { ((try? String(contentsOfFile: directory.file("state"), encoding: .utf8)) ?? "").trimmingCharacters(in: .newlines) }
    var treeIsReady: Bool { FileManager.default.fileExists(atPath: directory.file("pids.ready")) }

    /// Живые процессы без зомби: зомби уже не выполняется, его лишь не забрал родитель.
    var alive: [pid_t] { pids.filter(Self.isRunning) }
    static func isRunning(_ pid: pid_t) -> Bool {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride, query = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&query, 4, &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) != SZOMB
    }
}

/// Блокирующий код вне пула Swift Concurrency.
func background<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
    await withCheckedContinuation { continuation in
        Thread.detachNewThread { continuation.resume(returning: body()) }
    }
}

func eventually(_ limit: TimeInterval = 10, _ condition: () -> Bool) async throws {
    let deadline = MonotonicClock.now() + limit
    while !condition() {
        try #require(MonotonicClock.now() < deadline, "не дождались")
        try await Task.sleep(for: .milliseconds(5))
    }
}

final class Flag: Sendable {
    private let semaphore = NSLock()
    nonisolated(unsafe) private var value = false
    func set() { semaphore.withLock { value = true } }
    var isSet: Bool { semaphore.withLock { value } }
    var cancellation: Cancellation { Cancellation { self.isSet } }
}
