import Foundation
import GuardCore
import os

/// Повод прервать команду: клиент отключился или мост завершается.
public struct Cancellation: Sendable {
    public let isCancelled: @Sendable () -> Bool
    public init(_ isCancelled: @escaping @Sendable () -> Bool) { self.isCancelled = isCancelled }
    public static let never = Cancellation { false }
}

/// Двое часов моста. Во сне Mac `uptime` стоит, `elapsed` идёт. Подменяются только в тестах.
package struct BridgeClock: Sendable {
    var uptime: @Sendable () -> TimeInterval = MonotonicClock.uptime
    var elapsed: @Sendable () -> TimeInterval = MonotonicClock.now
    package init() {}
}

/// Программа в собственной группе процессов.
///
/// Foundation.Process здесь не годится: он умеет завершить лишь саму программу, а её потомки работали бы дальше.
/// Вывод идёт в безымянный временный файл, а не в канал: если мост умрёт, запись в канал без читателя
/// убила бы скрипт сигналом SIGPIPE посреди off.
final class ProcessGroup: @unchecked Sendable {
    enum End: Equatable { case exited(Int32), timedOut, cancelled }

    /// Сколько ждать после SIGTERM и после SIGKILL.
    static let termGrace: TimeInterval = 2
    static let killGrace: TimeInterval = 5

    private let leader: pid_t
    private let output: Int32
    private let outputLimit: Int
    private let signal: @Sendable (pid_t, Int32) -> Void

    /// `inherited` достаётся программе и всем её потомкам под номером 3. `scratch` - папка для файлов ввода и вывода.
    /// `input` программа читает из stdin; без него там /dev/null.
    init(_ arguments: [String], environment: [String], input: Data? = nil, scratch: String, outputLimit: Int, inherited: Int32? = nil,
         signal: @escaping @Sendable (pid_t, Int32) -> Void = { kill($0, $1) }) throws {
        let source = try input.map { try Self.inputFile($0, scratch) }
        defer { if let source { close(source) } }
        let file = try Self.namelessFile(scratch, O_APPEND)
        do { leader = try Self.spawn(arguments, environment, input: source, output: file, inherited: inherited) } catch {
            close(file)
            throw error
        }
        output = file
        self.outputLimit = outputLimit
        self.signal = signal
    }

    deinit { close(output) }

    /// Имя удаляется сразу, права 0600: содержимое видит только мост и его программа.
    private static func namelessFile(_ scratch: String, _ flags: Int32) throws -> Int32 {
        var template = Array((scratch + "/.output.XXXXXX").utf8CString)
        let file = mkostemp(&template, flags | O_CLOEXEC)
        guard file >= 0 else { throw UnixSocket.Failure() }
        // Файл с именем остался бы на диске вместе с ключами.
        guard unlink(template) == 0 else {
            let failure = UnixSocket.Failure()
            close(file)
            throw failure
        }
        return file
    }

    /// Файл, а не канал: канал меньше самого большого запроса, и запись в него ждала бы читателя.
    private static func inputFile(_ data: Data, _ scratch: String) throws -> Int32 {
        let file = try namelessFile(scratch, 0)
        let written = data.withUnsafeBytes { pwrite(file, $0.baseAddress, $0.count, 0) }
        guard written == data.count else { close(file); throw UnixSocket.Failure(code: written < 0 ? errno : ENOSPC) }
        return file
    }

    /// Ждёт выхода программы, но не трогает её: что делать по сроку или отмене, решает вызывающий.
    func wait(until deadline: TimeInterval, clock: BridgeClock, cancellation: Cancellation) -> End? {
        while !Self.hasExited(leader) {
            if cancellation.isCancelled() { return .cancelled }
            if clock.uptime() >= deadline { return .timedOut }
            trim()
            usleep(20_000)
        }
        return nil
    }

    /// Завершает всех, кто остался в группе, и ждёт их. nil: кто-то пережил SIGKILL (завис внутри ядра).
    ///
    /// Пока leader не забран waitpid, его номер занят, и сигнал группе не попадёт в чужие процессы.
    /// Такая группа числится в `stuck`, пока не исчезнет сама.
    func finish(stuck: StuckGroups? = nil) -> Int32? {
        guard terminate(leader) else {
            stuck?.add()
            Thread.detachNewThread { [leader] in
                // Сначала дождаться всех: забранный leader отдал бы номер группы чужим процессам.
                while !Self.isGone(leader) { usleep(200_000) }
                _ = Self.reap(leader)
                stuck?.remove()
            }
            return nil
        }
        return Self.reap(leader)
    }

    /// Начало вывода.
    func text() -> String {
        var buffer = [UInt8](repeating: 0, count: outputLimit)
        let count = pread(output, &buffer, buffer.count, 0)
        return String(decoding: buffer[..<max(0, count)], as: UTF8.self)
    }

    /// Не даёт болтливой команде занять диск. O_APPEND: после обрезки она продолжит с нового конца.
    private func trim() {
        var info = stat()
        if fstat(output, &info) == 0, info.st_size > off_t(outputLimit) * 4 { ftruncate(output, off_t(outputLimit)) }
    }

    private static func spawn(_ arguments: [String], _ environment: [String], input: Int32?, output: Int32, inherited: Int32?) throws -> pid_t {
        func check(_ code: Int32) throws { if code != 0 { throw UnixSocket.Failure(code: code) } }
        var attributes: posix_spawnattr_t?, actions: posix_spawn_file_actions_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }

        // Мост сам игнорирует SIGTERM, программа не должна это унаследовать.
        var defaults = sigset_t(), mask = sigset_t()
        sigemptyset(&defaults)
        for signal in [SIGTERM, SIGINT, SIGHUP, SIGQUIT, SIGPIPE, SIGCHLD] { sigaddset(&defaults, signal) }
        sigemptyset(&mask)
        try check(posix_spawnattr_setsigdefault(&attributes, &defaults))
        try check(posix_spawnattr_setsigmask(&attributes, &mask))
        try check(posix_spawnattr_setpgroup(&attributes, 0))
        // CLOEXEC_DEFAULT: программа получает только перечисленные ниже дескрипторы.
        try check(posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK)))

        // Номера выше 3, чтобы dup2 не затёр один источник другим.
        let source = fcntl(output, F_DUPFD_CLOEXEC, 10)
        guard source >= 0 else { throw UnixSocket.Failure() }
        defer { close(source) }
        func copy(_ fd: Int32) throws -> Int32 {
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 10)
            guard copy >= 0 else { throw UnixSocket.Failure() }
            return copy
        }
        let extra = try inherited.map(copy)
        defer { if let extra { close(extra) } }
        let stdin = try input.map(copy)
        defer { if let stdin { close(stdin) } }
        if let stdin { try check(posix_spawn_file_actions_adddup2(&actions, stdin, 0)) }
        else { try check(posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)) }
        try check(posix_spawn_file_actions_adddup2(&actions, source, 1))
        try check(posix_spawn_file_actions_adddup2(&actions, source, 2))
        if let extra { try check(posix_spawn_file_actions_adddup2(&actions, extra, 3)) }
        try check(posix_spawn_file_actions_addchdir_np(&actions, "/"))

        var argv = arguments.map { strdup($0) } + [nil], envp = environment.map { strdup($0) } + [nil]
        defer { (argv + envp).forEach { free($0) } }
        var pid: pid_t = 0
        try check(posix_spawn(&pid, arguments[0], &actions, &attributes, &argv, &envp))
        return pid
    }

    /// Не забирает код возврата: процесс остаётся зомби и держит номер группы.
    private static func hasExited(_ pid: pid_t) -> Bool {
        var info = siginfo_t()
        let result = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT | WNOHANG)
        guard result == 0 else { return errno != EINTR }
        // macOS сообщает и об остановке (SIGSTOP), хотя запрошен только WEXITED.
        return info.si_pid != 0 && [CLD_EXITED, CLD_KILLED, CLD_DUMPED].contains(info.si_code)
    }

    /// Смерть от сигнала - не код возврата: у SIGHUP он тоже 1.
    private static func reap(_ pid: pid_t) -> Int32 {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 { if errno != EINTR { return -1 } }
        let signal = status & 0x7F
        return signal == 0 ? (status >> 8) & 0xFF : 128 + signal
    }

    private func terminate(_ group: pid_t) -> Bool {
        if Self.isGone(group) { return true }
        signal(-group, SIGTERM)
        let killAt = MonotonicClock.uptime() + Self.termGrace
        while MonotonicClock.uptime() < killAt {
            usleep(10_000)
            if Self.isGone(group) { return true }
        }
        // Повторяем: процесс мог успеть создать потомка между списком и сигналом.
        let giveUp = MonotonicClock.uptime() + Self.killGrace
        while MonotonicClock.uptime() < giveUp {
            signal(-group, SIGKILL)
            usleep(10_000)
            if Self.isGone(group) { return true }
        }
        return false
    }

    /// В группе остались только зомби или никого. Если список не прочитать, считаем, что кто-то жив.
    private static func isGone(_ group: pid_t) -> Bool {
        var query = [CTL_KERN, KERN_PROC, KERN_PROC_PGRP, group]
        let stride = MemoryLayout<kinfo_proc>.stride
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&query, 4, nil, &size, nil, 0) == 0 else { return false }
            var list = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 16)
            size = list.count * stride
            if sysctl(&query, 4, &list, &size, nil, 0) == 0 {
                return list[..<(size / stride)].allSatisfy { Int32($0.kp_proc.p_stat) == SZOMB }
            }
            guard errno == ENOMEM else { return false }
        }
        return false
    }
}

/// Счётчик групп, переживших SIGKILL.
final class StuckGroups: Sendable {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    func add() { count.withLock { $0 += 1 } }
    func remove() { count.withLock { $0 -= 1 } }
    var isEmpty: Bool { count.withLock { $0 == 0 } }
}

/// Метка «on или off ещё выполняется», общая для моста, терминала и установщика: тот же файл берёт acquire_lock в vpn-guard.sh.
/// Это flock на файле, дескриптор которого наследуют все потомки команды.
///
/// Ядро снимает её, когда завершится последний из них. Поэтому метка верна, даже если мост убили посреди off
/// и launchd запустил новый, и даже если потомок ушёл из группы процессов.
struct OperationLock {
    let path: String
    /// Краткая проверка isFree может совпасть с захватом, поэтому отказ не мгновенный.
    static let patience: TimeInterval = 1

    /// nil, если метку держит другая команда. Дескриптор закрывает вызывающий.
    func acquire() throws -> Int32? {
        let fd = open(path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UnixSocket.Failure() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            close(fd)
            throw UnixSocket.Failure(code: EPERM)
        }
        let deadline = MonotonicClock.uptime() + Self.patience
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR, MonotonicClock.uptime() < deadline else {
                close(fd)
                return nil
            }
            usleep(10_000)
        }
        // Пока ждали, uninstall мог удалить файл. Метка на удалённом файле никого не останавливает.
        var current = stat()
        guard lstat(path, &current) == 0, current.st_ino == info.st_ino, current.st_dev == info.st_dev else {
            close(fd)
            throw UnixSocket.Failure(code: ESTALE)
        }
        return fd
    }

    /// Меняется с каждой командой, откуда бы её ни запустили. nil - команд ещё не было.
    func generation() -> Generation? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return Generation(inode: info.st_ino, seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    /// Отмечает начало команды. vpn-guard.sh сделает то же, но мост не должен зависеть от его версии.
    static func mark(_ held: Int32) throws {
        let text = Array("bridge\n".utf8)
        guard pwrite(held, text, text.count, 0) == text.count, futimens(held, nil) == 0 else { throw UnixSocket.Failure() }
    }

    func isFree() throws -> Bool {
        guard let fd = try acquire() else { return false }
        close(fd)
        return true
    }
}

public struct Generation: Equatable, Sendable {
    var inode: UInt64
    var seconds: Int
    var nanoseconds: Int
}
