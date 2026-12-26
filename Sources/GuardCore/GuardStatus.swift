import Foundation

/// Четыре состояния индикатора.
public enum GuardIndicator: String, CaseIterable, Sendable {
    /// Прямой выход в сеть перекрыт и это проверено. Сюда входит и работающий VPN.
    case closed
    /// Обычный интернет: либо так решила служба, либо защита выключена.
    case open
    /// Защита не гарантирована.
    case failed
    /// Нет свежих или полных данных.
    case unknown
}

/// Разобранный вывод `vpn-guard.sh status`.
///
/// `closed` показывается только при полном наборе подтверждений. Если формат скрипта изменится
/// и строка потеряется, получится `unknown`, а не ложное «закрыто».
public struct GuardStatus: Equatable, Sendable {
    public enum Mode: String, Sendable { case closed, tunnel, open, failed }

    public private(set) var mode: Mode?
    public private(set) var detail = ""
    public private(set) var modeAge: Int?
    public private(set) var mainLoaded: Bool?
    public private(set) var watchdogLoaded: Bool?
    public private(set) var consoleUser: String?
    public private(set) var guardedUser: String?
    public private(set) var guardedSession: String?
    /// Второй профиль, с обычным интернетом. Пустая строка: не задан. nil: прежний vpn-guard об этом не говорит.
    public private(set) var secondUser: String?
    /// nil у старой защиты и при неполном или противоречивом ответе.
    public var profileMode: ProfileMode? {
        guard !contradictory, hasGuardedUserLine, let guardedUser, let secondUser, guardedUser != secondUser else { return nil }
        switch (profileKind, secondUser.isEmpty) {
        case ("one", true): return .one
        case ("second", false): return .second(secondUser)
        case ("all", true): return .all
        default: return nil
        }
    }
    private var profileKind: String?
    private var hasGuardedUserLine = false
    private var switchingOff = false
    public private(set) var firewallVerified = false
    public private(set) var probe: String?
    public private(set) var vpnInterface: String?
    /// Выбранный сервер и остальные из списка root. nil и пусто, если vpn-guard старый или в файле Proton нет имени.
    public private(set) var server: ServerName?
    public private(set) var otherServers: [ServerName] = []
    /// Для нынешнего сервера добавлен новый файл, но VPN ещё работает со старым.
    public private(set) var hasNewFile = false
    /// Куда ведёт системная настройка прокси. nil, если vpn-guard старый или не смог узнать.
    public enum Proxy: String, Sendable {
        case on = "включён", off = "выключен", other = "в macOS стоит другой"
    }
    public private(set) var proxy: Proxy?
    public private(set) var disabledServices: [String] = []
    public private(set) var trial: String?
    public private(set) var warnings: [String] = []
    public private(set) var problems: [String] = []
    public let exitCode: Int32
    public let rawText: String
    private var contradictory = false

    public init(parsing text: String, exitCode: Int32) {
        rawText = text
        self.exitCode = exitCode
        // Строки разделяет только \n, как в самом скрипте. isNewline делит ещё и по \r или U+2028,
        // а они могут прийти в имени чужой программы и подделать строку.
        for line in text.unicodeScalars.split(separator: "\n") {
            parse(String(line).trimmingCharacters(in: .whitespaces))
        }
    }

    /// Работает хотя бы одна из двух служб.
    public var guardRunning: Bool { mainLoaded == true || watchdogLoaded == true }

    /// Обе службы выгружены и ничего не держит сеть закрытой.
    public var switchedOff: Bool {
        mainLoaded == false && watchdogLoaded == false && mode == nil && disabledServices.isEmpty && !blockRemains && !contradictory
    }

    /// off оборвался: служб уже нет, а запрет файрвола остался, и сайты могут не открываться.
    public var blockRemains: Bool { mainLoaded == false && watchdogLoaded == false && problems.contains(where: Self.blockProblems.contains) }
    /// Не узнать, снят ли запрет, - то же самое: обещать обычный интернет нельзя.
    static let blockProblems = ["запрет ещё стоит, повтори off", "не проверить, снят ли запрет, повтори off"]
    static let profilesProblem = "настройка профилей не завершена, повтори profiles"
    /// У выключенной защиты status возвращает ненулевой код и эти три штатные строки «ПЛОХО».
    static let offProblems = ["служба local.vpn-guard НЕ загружена", "служба local.vpn-guard-watchdog НЕ загружена", "режим неизвестен, основная служба не работает"]
    /// Проблемы, о которых не говорит сам заголовок состояния.
    public var otherProblems: [String] {
        let known = [Self.profilesProblem] + (switchedOff || blockRemains ? Self.offProblems + Self.blockProblems : [])
        return problems.filter { !known.contains($0) }
    }

    /// Пока оно включено, во втором профиле сети нет.
    public var fastSwitching: Bool { warnings.contains { $0.hasPrefix("быстрое переключение включено") } }

    /// В уже открытых сеансах настройка быстрого переключения может ещё не действовать.
    public var profileRestartRequired: Bool {
        warnings.contains("перезагрузи Mac, чтобы выключить быстрое переключение во всех сеансах")
    }

    /// Прошлая смена варианта оборвалась: сеть закрыта, пока её не повторят.
    public var profilesUnfinished: Bool { problems.contains(Self.profilesProblem) }

    /// Второй профиль выбран, но в macOS его больше нет.
    public var secondUserMissing: Bool { warnings.contains { $0.hasPrefix("профиля ") && $0.contains(" нет в macOS, ") } }

    /// off не довёл дело до конца: службы выгружены, но перезагрузка их вернёт.
    public var returnsAfterReboot: Bool { warnings.contains { $0.hasPrefix("автозапуск службы ") } }

    public var indicator: GuardIndicator {
        guard !contradictory, let mainLoaded, let watchdogLoaded else { return .unknown }
        if switchedOff { return .open }
        if !mainLoaded || !watchdogLoaded || !problems.isEmpty || exitCode != 0 || mode == .failed { return .failed }
        guard firewallVerified, probe != nil else { return .unknown }
        switch mode {
        case .open: return .open
        case .closed: return .closed
        case .tunnel: return vpnInterface == nil ? .unknown : .closed
        case .failed: return .failed
        case nil: return .unknown
        }
    }

    /// Доказывает ли этот статус, что команда достигла цели. `elapsed` - сколько секунд прошло с начала команды:
    /// режим, записанный раньше, мог остаться от прежней службы.
    public func confirms(_ command: GuardCommand, server chosen: ServerName? = nil, profileMode requested: ProfileMode? = nil, elapsed: TimeInterval) -> Bool {
        switch command {
        case .off: return switchedOff && !returnsAfterReboot
        case .on:
            guard mode != nil, let modeAge, Double(modeAge) <= elapsed + 1 else { return false }
            return indicator == .closed || indicator == .open
        case .use:
            // При выключенной защите меняется только конфиг. При включённой служба должна заново всё проверить, как после on.
            return chosen != nil && server == chosen && (switchedOff || confirms(.on, elapsed: elapsed))
        case .proxyOn: return proxy == .on
        case .proxyOff: return proxy == .off || proxy == .other
        case .profiles:
            guard let requested, requested.isValid, profileMode == requested else { return false }
            if case .second = requested {
                guard switchingOff, !fastSwitching else { return false }
            } else if mode == .open { return false }
            if requested == .all, !confirms(.proxyOff, elapsed: elapsed) { return false }
            if switchedOff {
                return !returnsAfterReboot && exitCode == 1 && problems == Self.offProblems
            }
            return (modeAge ?? -1) >= 0 && confirms(.on, elapsed: elapsed)
        case .status, .journal, .diagnostics, .addServer, .removeServer: return false
        }
    }

    // MARK: - Разбор строк

    private mutating func parse(_ line: String) {
        switch line {
        case "Служба local.vpn-guard: загружена": set(\.mainLoaded, true)
        case "Служба local.vpn-guard-watchdog: загружена": set(\.watchdogLoaded, true)
        case "Файрвол: включён, правила совпадают": firewallVerified = true
        case "Быстрое переключение: выключено": switchingOff = true
        case "ПЛОХО: служба local.vpn-guard НЕ загружена": set(\.mainLoaded, false); addProblem(line)
        case "ПЛОХО: служба local.vpn-guard-watchdog НЕ загружена": set(\.watchdogLoaded, false); addProblem(line)
        default:
            if let rest = line.after("Режим: ") { parseMode(rest) }
            else if ["ПЛОХО: ", "ОШИБКА", "КРИТИЧНО"].contains(where: line.hasPrefix) { addProblem(line) }
            else if let rest = line.after("ВНИМАНИЕ: ") { warnings.append(rest) }
            else if let rest = line.after("На экране: ") { consoleUser = rest.isEmpty ? nil : rest }
            else if let rest = line.after("Профиль с VPN: "), Self.isUser(rest) {
                hasGuardedUserLine = true
                set(\.guardedUser, rest)
            }
            else if let rest = line.after("Второй профиль: ") { if rest == "не задан" { set(\.secondUser, "") } else if Self.isUser(rest) { set(\.secondUser, rest) } }
            else if let rest = line.after("Вариант профилей: ") { set(\.profileKind, rest) }
            else if line.hasPrefix("Запрет проверен пробным пакетом ") {
                probe = line
                if line.hasSuffix("только внутри Mac") { warnings.append("Запрет пока проверен только внутри Mac, без пакета к роутеру") }
            }
            else if let rest = line.after("VPN: работает через ") { vpnInterface = rest }
            else if let rest = line.after("Сервер VPN: ") {
                if let name = ServerName(rest) { set(\.server, name) } else { contradictory = true }
            }
            else if line.hasPrefix("Новый файл этого сервера ещё не действует") { hasNewFile = true }
            else if let rest = line.after("Можно выбрать: ") { otherServers = rest.split(separator: " ").compactMap { ServerName($0) } }
            else if let rest = line.after("Прокси: ") { if let value = Proxy(rawValue: rest) { set(\.proxy, value) } }
            else if let rest = line.after("Запасной барьер: выключены сетевые службы: ") {
                disabledServices = rest.split(separator: ";").map(String.init)
            } else if line.hasPrefix("Пробный ") { trial = line }
            else { parseSession(line) }
        }
    }

    /// Служба и режим встречаются в выводе один раз. Повтор значит, что тексту нельзя верить.
    private mutating func set<Value>(_ field: WritableKeyPath<GuardStatus, Value?>, _ value: Value) {
        if self[keyPath: field] != nil { contradictory = true }
        self[keyPath: field] = value
    }

    private mutating func addProblem(_ line: String) {
        problems.append(line.after("ПЛОХО: ") ?? line)
    }

    /// `closed (причина (может со скобками)), обновлён 3 с назад`
    private mutating func parseMode(_ text: String) {
        guard let match = text.wholeMatch(of: /([a-z]+) \((.*)\), обновлён (-?[0-9]+) с назад/),
              let value = Mode(rawValue: String(match.1)) else {
            contradictory = true
            return
        }
        set(\.mode, value)
        detail = String(match.2)
        modeAge = Int(match.3)
    }

    /// Имя попадает в команду для Терминала, поэтому правило то же, что в vpn-guard.sh.
    public static func isUser(_ name: String) -> Bool { name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9._-]*/) != nil }

    private mutating func parseSession(_ line: String) {
        guard let match = line.wholeMatch(of: /([A-Za-z_][A-Za-z0-9._-]*): (вышел полностью|ещё работает - .*|не проверить, вышел ли)/)
        else { return }
        if guardedUser == nil { guardedUser = String(match.1) }
        guardedSession = String(match.2)
    }
}

extension String {
    fileprivate func after(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}
