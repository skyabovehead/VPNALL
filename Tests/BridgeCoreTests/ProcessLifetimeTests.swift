import Foundation
import GuardCore
import Testing
@testable import BridgeCore

/// Прерванный status не оставляет процессов, а начатые on и off не прерывает никто.
@Suite struct ProcessLifetimeTests {
    @Test(arguments: ["hang", "stubborn", "stopped"])
    func timeoutStopsWholeTree(how: String) throws {
        let helper = try RealHelper()
        try helper.behave(how, on: .status)
        #expect(throws: BridgeError(.timedOut)) { try helper.script(timeout: 1.5).run(.status) }
        #expect(helper.treeIsReady)
        #expect(helper.pids.count == 3)
        #expect(helper.alive.isEmpty)
        #expect(try helper.lock.isFree())
    }

    @Test(arguments: [ScriptAction.status, .test])
    func cancellationStopsWholeTree(action: ScriptAction) async throws {
        let helper = try RealHelper(), flag = Flag()
        try helper.behave("stubborn", on: action)
        async let result = background { Result { try helper.script().run(action, cancellation: flag.cancellation) } }
        try await eventually { helper.treeIsReady }
        #expect(helper.alive.count == 3)
        flag.set()
        let outcome = await result
        #expect(throws: BridgeError(.cancelled)) { try outcome.get() }
        #expect(helper.alive.isEmpty)
    }

    /// R2, R7: срок ответа вышел, но команда доходит до конца. До этого всё остальное получает «занято».
    @Test(arguments: [ScriptAction.on, .off, .profiles])
    func slowChangeIsNotInterrupted(action: ScriptAction) async throws {
        let helper = try RealHelper(state: "partial"), script = helper.script(timeout: 0.5)
        try helper.behave("slow", on: action)
        let profileMode: ProfileMode? = action == .profiles ? .one : nil
        #expect(throws: BridgeError(.stillRunning)) { try script.run(action, profileMode: profileMode) }
        #expect(helper.alive.count == 1)
        for next in [ScriptAction.on, .off, .status] { #expect(throws: BridgeError(.busy)) { try script.run(next) } }
        #expect(helper.log == ["begin \(action.rawValue)"])
        try helper.letGo()
        try await eventually { helper.log.count == 2 && helper.alive.isEmpty }
        #expect(helper.state == action.rawValue)
        try await eventually { !script.isBusy() }
        try helper.normal(action)
        #expect(try helper.script().run(action, profileMode: profileMode).exitCode == 0)
    }

    @Test func cancellationDoesNotInterruptChange() async throws {
        let helper = try RealHelper(), flag = Flag()
        try helper.behave("slow", on: .off)
        async let result = background { Result { try helper.script().run(.off, cancellation: flag.cancellation) } }
        try await eventually { helper.treeIsReady }
        flag.set()
        let outcome = await result
        #expect(throws: BridgeError(.stillRunning)) { try outcome.get() }
        try helper.letGo()
        try await eventually { helper.log == ["begin off", "end off"] }
    }

    /// R8: Mac спал 5 минут посреди off. Срок команды во сне стоит.
    @Test func sleepDoesNotCountAsTimeout() async throws {
        let helper = try RealHelper(), slept = Flag()
        var clock = BridgeClock()
        clock.elapsed = { MonotonicClock.now() + (slept.isSet ? 300 : 0) }
        try helper.behave("slow", on: .off)
        async let result = background { [clock] in Result { try helper.script(timeout: 20, clock: clock).run(.off) } }
        try await eventually { helper.treeIsReady }
        slept.set()
        try await Task.sleep(for: .milliseconds(200))
        #expect(helper.alive.count == 1)
        try helper.letGo()
        #expect(try await result.get().exitCode == 0)
    }

    /// Аварийный предел: зависший навсегда скрипт всё же завершается целиком, иначе метка осталась бы занятой.
    @Test func hardLimitStopsHungChange() async throws {
        let helper = try RealHelper(), script = helper.script(timeout: 0.3, hardLimit: 1.5)
        try helper.behave("stubborn", on: .off)
        #expect(throws: BridgeError(.stillRunning)) { try script.run(.off) }
        try await eventually(15) { !script.isBusy() }
        #expect(helper.pids.count == 3)
        #expect(helper.alive.isEmpty)
        #expect(helper.state == "off" && helper.log.isEmpty)
    }

    /// Вывод - файл: он ограничен, даже если команда пишет без остановки.
    @Test func endlessOutputIsBounded() throws {
        let directory = try TemporaryDirectory()
        let path = try directory.write("echo начало; exec /usr/bin/yes", to: "x.sh")
        let script = GuardScript(path: path, lockPath: directory.file("lock"), scratch: directory.path, logs: [], logOwner: getuid(), timeout: 0.5, check: { _ in .trusted })
        #expect(throws: BridgeError(.timedOut)) { try script.run(.status) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["lock", "x.sh"])
    }

    @Test func consentIsBoundToGeneration() throws {
        let helper = try RealHelper(), script = helper.script()
        let before = script.generation()
        #expect(before == nil)
        #expect(try script.run(.on).exitCode == 0)
        #expect(throws: BridgeError(.stateChanged)) { try script.run(.off, expected: .some(before)) }
        let current = script.generation()
        #expect(try script.run(.status).output.contains("closed"))
        #expect(try script.run(.off, expected: .some(current)).exitCode == 0)
    }

    @Test func cancelledBeforeStartRunsNothing() throws {
        let helper = try RealHelper()
        #expect(throws: BridgeError(.cancelled)) { try helper.script().run(.off, cancellation: Cancellation { true }) }
        #expect(helper.pids.isEmpty)
    }

    /// Потомок держит вывод открытым, но ждать его до конца срока незачем.
    @Test func leftoverChildIsStoppedAfterSuccess() throws {
        let helper = try RealHelper(), started = MonotonicClock.now()
        try helper.behave("leftover", on: .on)
        #expect(try helper.script(timeout: 60).run(.on) == ScriptResult(exitCode: 0, output: "done\n"))
        #expect(MonotonicClock.now() - started < 30)
        #expect(helper.pids.count == 3)
        #expect(helper.alive.isEmpty)
    }

    /// Ушедшего из группы сигнал не достанет. Мост обязан это заметить и не начинать новые действия поверх.
    @Test func escapedChildBlocksNextCommands() async throws {
        let helper = try RealHelper()
        try helper.behave("escaped", on: .off)
        #expect(throws: BridgeError(.helperStuck)) { try helper.script().run(.off) }
        let escaped = try #require(helper.escaped.first)
        #expect(RealHelper.isRunning(escaped))
        // Новый GuardScript - это как мост, перезапущенный launchd: метка пережила прежний.
        for action in ScriptAction.allCases { #expect(throws: BridgeError(.busy)) { try helper.script().run(action) } }
        kill(escaped, SIGKILL)
        try await eventually { (try? helper.lock.isFree()) == true }
        #expect(try helper.script().run(.on).exitCode == 0)
    }

    /// Процесс, застрявший в ядре, изображает сигнал, который не доходит. Опрос не должен копить такие процессы.
    @Test func stuckStatusIsNotStartedAgain() async throws {
        let helper = try RealHelper()
        try helper.behave("hang", on: .status)
        let script = helper.script(timeout: 1, signal: { _, _ in })
        #expect(throws: BridgeError(.helperStuck)) { try script.run(.status) }
        let first = helper.pids
        #expect(!helper.alive.isEmpty)
        for action in [ScriptAction.status, .test, .status] { #expect(throws: BridgeError(.helperStuck)) { try script.run(action) } }
        #expect(helper.pids == first)
        // Включить защиту застрявшее чтение не мешает.
        #expect(try script.run(.on).exitCode == 0)
        // Застрявшие исчезли - чтение снова работает.
        try helper.normal(.status)
        for pid in helper.alive { kill(pid, SIGKILL) }
        try await eventually { (try? script.run(.status))?.exitCode == 0 }
    }

    @Test func helperGetsOnlyKnownDescriptorsAndDefaultSignals() throws {
        let directory = try TemporaryDirectory()
        let leaked = fcntl(STDIN_FILENO, F_DUPFD, 100) // Намеренно без CLOEXEC.
        try #require(leaked >= 100)
        defer { close(leaked) }
        let path = try directory.write("echo /dev/fd/*; kill -TERM $$; echo жив", to: "x.sh")
        func run(_ action: ScriptAction) throws -> ScriptResult {
            try GuardScript(path: path, lockPath: directory.file("lock"), scratch: directory.path, logs: [], logOwner: getuid(), timeout: 10, check: { _ in .trusted }).run(action)
        }
        let on = try run(.on), status = try run(.status)
        #expect(on.exitCode == 128 + SIGTERM && status.exitCode == 128 + SIGTERM)
        #expect(!on.output.contains("жив"))
        let numbers = Set(on.output.split(whereSeparator: \.isWhitespace).compactMap { Int32($0.dropFirst("/dev/fd/".count)) })
        #expect(numbers.contains(3))
        // 4 и 255 открывает сам bash: папку /dev/fd и текст скрипта.
        #expect(numbers.isSubset(of: [0, 1, 2, 3, 4, 255]))
    }

    /// Ожидали метку, а uninstall тем временем удалил файл: занимать удалённый нельзя.
    @Test func lockOnDeletedFileIsRefused() async throws {
        let directory = try TemporaryDirectory(), lock = OperationLock(path: directory.file("lock"))
        let held = try #require(try lock.acquire())
        async let waiting = background { Result { try lock.acquire() } }
        try await Task.sleep(for: .milliseconds(300))
        unlink(lock.path)
        close(held)
        let result = await waiting
        #expect(throws: UnixSocket.Failure(code: ESTALE)) { try result.get() }
        #expect(try lock.isFree())
    }

    /// Файл метки непонятного вида: команда не запускается вовсе.
    @Test func unknownLockFileMeansNoCommand() throws {
        let helper = try RealHelper()
        try FileManager.default.createDirectory(atPath: helper.lock.path, withIntermediateDirectories: false)
        for action in ScriptAction.allCases { #expect(throws: BridgeError(.internalError)) { try helper.script().run(action) } }
        #expect(helper.pids.isEmpty)
    }

    @Test func lockRefusesLinksAndMissingFolder() throws {
        let directory = try TemporaryDirectory()
        let target = try directory.write("важное", to: "target")
        try FileManager.default.createSymbolicLink(atPath: directory.file("link"), withDestinationPath: target)
        #expect(throws: UnixSocket.Failure.self) { try OperationLock(path: directory.file("link")).acquire() }
        #expect(throws: UnixSocket.Failure.self) { try OperationLock(path: directory.file("none/lock")).acquire() }
    }
}

/// Мост целиком: настоящие клиент, сервер, обработчик и процессы.
@Suite struct BridgeOperationTests {
    private func serve(_ helper: RealHelper, _ handler: BridgeHandler) throws -> (server: BridgeServer, client: BridgeClient) {
        let path = helper.directory.file("run/s")
        let server = BridgeServer(path: path, group: nil, handler: handler, allowPeer: { $0 == getuid() })
        try server.start()
        return (server, BridgeClient(path: path, trustedUID: getuid(), timeout: 30))
    }

    /// Собранная программа лежит рядом с .xctest, а ресурсы бывают и внутри него.
    private func testHost() throws -> URL {
        var folder = Bundle.module.bundleURL
        while folder.path != "/" {
            folder.deleteLastPathComponent()
            let file = folder.appending(path: "bridge-test-host")
            if FileManager.default.isExecutableFile(atPath: file.path) { return file }
        }
        throw CocoaError(.fileNoSuchFile)
    }

    @Test func onAndOffAreConfirmedAndRepeatable() async throws {
        let helper = try RealHelper(), (server, client) = try serve(helper, helper.handler())
        defer { server.stop() }
        for command in [GuardCommand.on, .on, .off, .off, .on] {
            #expect(try await client.send(command).exitCode == 0)
            #expect(helper.state == command.rawValue)
        }
    }

    /// use при включённой и выключенной защите. Код 0 без нового сервера в status успехом не считается.
    @Test(arguments: ["on", "off"]) func useIsConfirmed(state: String) async throws {
        let helper = try RealHelper(state: state), (bridge, client) = try serve(helper, helper.handler(confirm: 0.6))
        defer { bridge.stop() }
        #expect(try await client.send(.use, server: server).exitCode == 0)
        #expect(helper.state == state && helper.log == ["begin use", "end use"])
        try helper.behave("liar", on: .use)
        await #expect(throws: GuardError.rejected(.unconfirmed)) { try await client.send(.use, server: ServerName("JP-5")) }
    }

    @Test(arguments: ["on", "off"]) func profilesAreConfirmed(state: String) async throws {
        let helper = try RealHelper(state: state), (bridge, client) = try serve(helper, helper.handler(confirm: 0.6))
        defer { bridge.stop() }
        for mode in [ProfileMode.one, .all, .second("home")] {
            #expect(try await client.send(.profiles, profileMode: mode).exitCode == 0)
            #expect(helper.state == state)
        }
        try helper.behave("liar", on: .profiles)
        await #expect(throws: GuardError.rejected(.unconfirmed)) { try await client.send(.profiles, profileMode: .second("other")) }
    }

    /// Код 0 - ещё не успех. Половина служб, ничего не сделано, непригодный status - всё это «не подтверждено».
    @Test(arguments: [("partial", GuardCommand.on, ScriptAction.on), ("liar", .on, .on), ("partial", .off, .off), ("liar", .off, .off),
                      ("error", .on, .status), ("hang", .off, .status)])
    func exitCodeZeroIsNotEnough(how: String, command: GuardCommand, action: ScriptAction) async throws {
        let helper = try RealHelper(state: command == .on ? "off" : "on")
        try helper.behave(how, on: action)
        let (server, client) = try serve(helper, helper.handler(confirm: 0.6))
        defer { server.stop() }
        await #expect(throws: GuardError.rejected(.unconfirmed)) { try await client.send(command) }
        #expect(helper.alive.isEmpty)
    }

    /// Клиент узнаёт, что результата ещё нет, а не что команда провалилась или удалась.
    @Test func slowCommandIsReportedAndNextOneWorks() async throws {
        let helper = try RealHelper(state: "on"), (server, client) = try serve(helper, helper.handler(timeout: 1))
        defer { server.stop() }
        try helper.behave("slow", on: .off)
        await #expect(throws: GuardError.rejected(.stillRunning)) { try await client.send(.off) }
        await #expect(throws: GuardError.rejected(.busy)) { try await client.send(.status) }
        try helper.normal(.off)
        try helper.letGo()
        try await eventually { helper.log.count == 2 && (try? helper.lock.isFree()) == true }
        #expect(try await client.send(.off).exitCode == 0)
    }

    /// R5: клиент ушёл после старта off. Команда дошла до последнего шага, другие до этого получали «занято».
    @Test(arguments: [GuardCommand.on, .off, .profiles])
    func disconnectedClientDoesNotInterrupt(command: GuardCommand) async throws {
        let helper = try RealHelper(state: "partial"), (server, client) = try serve(helper, helper.handler())
        defer { server.stop() }
        try helper.behave("slow", on: try #require(ScriptAction(rawValue: command.rawValue)))
        let fd = try UnixSocket.open()
        try UnixSocket.withAddress(helper.directory.file("run/s")) { connect(fd, $0, $1) }
        try UnixSocket.write(request(command).encoded(), to: fd, deadline: MonotonicClock.uptime() + 5)
        try await eventually { helper.treeIsReady }
        close(fd)
        try await Task.sleep(for: .milliseconds(200))
        #expect(helper.alive.count == 1)
        for next in [GuardCommand.on, .off, .status] {
            await #expect(throws: GuardError.rejected(.busy)) { try await client.send(next) }
        }
        try helper.letGo()
        try await eventually { helper.log == ["begin \(command.rawValue)", "end \(command.rawValue)"] }
        #expect(helper.state == command.rawValue)
    }

    @Test func disconnectedClientCancelsStatus() async throws {
        let helper = try RealHelper(state: "on"), (server, _) = try serve(helper, helper.handler())
        defer { server.stop() }
        try helper.behave("stubborn", on: .status)
        let fd = try UnixSocket.open()
        try UnixSocket.withAddress(helper.directory.file("run/s")) { connect(fd, $0, $1) }
        try UnixSocket.write(request(.status).encoded(), to: fd, deadline: MonotonicClock.uptime() + 5)
        try await eventually { helper.treeIsReady }
        close(fd)
        try await eventually { helper.alive.isEmpty }
    }

    /// R6: мост - настоящий отдельный процесс. SIGTERM или kill -9 посреди off, а команда потом пишет вывод,
    /// и сама, и через дочернюю программу. С каналом вместо файла её убил бы SIGPIPE.
    @Test(arguments: [SIGTERM, SIGKILL])
    func bridgeDeathDoesNotInterruptOff(signal: Int32) async throws {
        let helper = try RealHelper(state: "on")
        try helper.behave("slow", on: .off)
        let host = Process()
        host.executableURL = try testHost()
        host.arguments = [helper.directory.path]
        try host.run()
        defer { if host.isRunning { kill(host.processIdentifier, SIGKILL) } }
        let path = helper.directory.file("run/s")
        try await eventually { RootPath.facts(path)?.mode == 0o660 }
        let answer = Task { try await BridgeClient(path: path, trustedUID: getuid(), timeout: 30).send(.off) }
        try await eventually { helper.treeIsReady }
        kill(host.processIdentifier, signal)
        try await eventually { !host.isRunning }
        if signal == SIGTERM {
            #expect(host.terminationReason == .exit && host.terminationStatus == 0)
            await #expect(throws: GuardError.rejected(.stillRunning)) { try await answer.value }
        } else {
            await #expect(throws: GuardError.self) { try await answer.value }
        }
        #expect(helper.alive.count == 1)
        // Новый мост на том же месте.
        let (server, client) = try serve(helper, helper.handler())
        defer { server.stop() }
        for next in [GuardCommand.on, .off, .status] {
            await #expect(throws: GuardError.rejected(.busy)) { try await client.send(next) }
        }
        try helper.letGo()
        try await eventually { helper.log == ["begin off", "end off"] && (try? helper.lock.isFree()) == true }
        #expect(try await client.send(.on).exitCode == 0)
    }

    /// Команды наперегонки: on и off не пересекаются, а status никогда не показывает середину.
    @Test func racingCommandsNeverOverlap() async throws {
        let helper = try RealHelper(), handler = helper.handler()
        let answers = await withTaskGroup(of: [BridgeResponse].self) { group in
            for command in [GuardCommand.on, .off, .on, .off, .status, .status, .diagnostics] {
                group.addTask {
                    await background { (0..<6).map { _ in handler.handle(request(command)) } }
                }
            }
            return await group.reduce(into: []) { $0 += $1 }
        }
        #expect(answers.count == 42)
        for answer in answers {
            #expect(answer.failure == nil || answer.failure == .busy)
            guard answer.failure == nil, answer.command == .status else { continue }
            let status = GuardStatus(parsing: answer.output, exitCode: answer.exitCode ?? -1)
            #expect(status.switchedOff || status.indicator == .closed)
        }
        #expect(answers.contains { $0.failure == nil && $0.command != .status })
        let log = helper.log
        #expect(!log.isEmpty && log.count % 2 == 0)
        for index in stride(from: 0, to: log.count - 1, by: 2) {
            #expect(log[index].hasPrefix("begin ") && log[index + 1] == "end " + log[index].dropFirst(6))
        }
        #expect(helper.alive.isEmpty)
    }
}

/// Метка моста и acquire_lock из настоящего vpn-guard.sh - одно и то же. Скрипт только подключается, папка временная.
@Suite struct SharedLockTests {
    private static let guardScript = URL(filePath: #filePath).appending(path: "../../../vpn-guard/vpn-guard.sh").standardized.path

    /// Команда, которая берёт метку кодом vpn-guard.sh и держит её до файла go.
    private func write(_ directory: TemporaryDirectory) throws -> String {
        try FileManager.default.copyItem(atPath: Self.guardScript, toPath: directory.file("vpn-guard.sh"))
        return try directory.write("""
        D=${0%/*}; . "$D/vpn-guard.sh"
        BASE=$D; set_paths; LOG=$D/log
        acquire_lock
        [ "${1:-}" != off ] || { : > "$D/ready"; while [ ! -f "$D/go" ]; do sleep 0.02; done; }
        echo "метка взята"
        """, to: "command.sh")
    }

    @Test func pathsAreTheSame() throws {
        let text = try String(contentsOfFile: Self.guardScript, encoding: .utf8)
        #expect(text.contains("BASE=\"" + (GuardScript.path as NSString).deletingLastPathComponent + "\""))
        #expect(text.contains("LOCK=\"$BASE/operation.lock\""))
        #expect(GuardScript.lockPath.hasSuffix("/vpn-guard/operation.lock"))
    }

    /// R17: off из терминала и on из моста. Второй получает отказ, а согласие, данное до off, больше не действует.
    @Test func terminalCommandBlocksBridge() async throws {
        let directory = try TemporaryDirectory(), path = try write(directory)
        let script = GuardScript(path: path, lockPath: directory.file("operation.lock"), scratch: directory.path, logs: [], logOwner: getuid(),
                                 timeout: 10, check: { _ in .trusted })
        #expect(try script.run(.on) == ScriptResult(exitCode: 0, output: "метка взята\n"))
        let agreed = script.generation()
        let terminal = Process()
        terminal.executableURL = URL(filePath: "/bin/bash")
        terminal.arguments = [path, "off"]
        terminal.standardOutput = FileHandle.nullDevice
        try terminal.run()
        defer { if terminal.isRunning { terminal.terminate() } }
        try await eventually { FileManager.default.fileExists(atPath: directory.file("ready")) }
        for action in ScriptAction.allCases { #expect(throws: BridgeError(.busy)) { try script.run(action) } }
        _ = try directory.write("", to: "go")
        try await eventually { !terminal.isRunning }
        #expect(terminal.terminationStatus == 0)
        #expect(throws: BridgeError(.stateChanged)) { try script.run(.off, expected: .some(agreed)) }
        #expect(try script.run(.on).exitCode == 0)
    }

    /// Обратное: команда моста идёт, терминал получает отказ и ничего не делает.
    @Test func bridgeCommandBlocksTerminal() async throws {
        let directory = try TemporaryDirectory(), path = try write(directory)
        let script = GuardScript(path: path, lockPath: directory.file("operation.lock"), scratch: directory.path, logs: [], logOwner: getuid(),
                                 timeout: 20, check: { _ in .trusted })
        async let bridge = background { Result { try script.run(.off) } }
        try await eventually { FileManager.default.fileExists(atPath: directory.file("ready")) }
        let terminal = Process(), pipe = Pipe()
        terminal.executableURL = URL(filePath: "/bin/bash")
        terminal.arguments = [path, "on"]
        terminal.standardError = pipe
        terminal.standardOutput = pipe
        try terminal.run()
        let output = await background { String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        try await eventually { !terminal.isRunning }
        #expect(terminal.terminationStatus == 1)
        #expect(output.contains("ещё выполняется") && !output.contains("взята"))
        _ = try directory.write("", to: "go")
        #expect(try await bridge.get().exitCode == 0)
    }
}
