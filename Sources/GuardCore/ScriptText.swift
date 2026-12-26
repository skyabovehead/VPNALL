import Foundation
import os

/// Перевод сообщений vpn-guard.sh и моста для показа. Решения приложение принимает только по русскому оригиналу.
/// Незнакомая строка показывается как есть: лучше непереведённое сообщение, чем потерянное.
public enum ScriptText {
    /// Весь вывод: построчно, время в начале строки журнала остаётся на месте.
    public static func show(_ text: String) -> String {
        guard Language.current == .en else { return text }
        return text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { line(String($0)) }.joined(separator: "\n")
    }

    /// Одно сообщение без времени.
    public static func message(_ text: String) -> String {
        guard Language.current == .en else { return text }
        if let known = cache.withLock({ $0[text] }) { return known }
        let result = translate(Array(text.utf8), depth: 0)
        cache.withLock { cache in
            // Имена и номера процессов меняются без конца, память под них не нужна.
            if cache.count >= 2000 { cache.removeAll() }
            cache[text] = result
        }
        return result
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [String: String]())

    private static func line(_ text: String) -> String {
        let bytes = Array(text.utf8.prefix(20))
        // `2026-12-25 16:51:50 `
        guard bytes.count == 20, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x20, bytes[13] == 0x3A, bytes[16] == 0x3A, bytes[19] == 0x20
        else { return message(text) }
        return String(decoding: bytes, as: UTF8.self) + message(String(decoding: text.utf8.dropFirst(20), as: UTF8.self))
    }

    private static func translate(_ text: [UInt8], depth: Int) -> String {
        // Нечего переводить: команды, пути и номера.
        guard depth < 6, text.contains(where: { $0 == 0xD0 || $0 == 0xD1 }) else { return String(decoding: text, as: UTF8.self) }
        for template in templates {
            guard let values = template.match(text) else { continue }
            var result = template.english[0]
            for (value, tail) in zip(values, template.english.dropFirst()) { result += translate(value, depth: depth + 1) + tail }
            return result
        }
        return String(decoding: text, as: UTF8.self)
    }

    /// Сообщение с пропусками `{}`. Пропуски в обоих языках идут в одном порядке, каждый переводится сам.
    struct Template: Sendable {
        let pieces: [[UInt8]]
        let english: [String]
        let weight: Int

        init(_ russian: String, _ english: String) {
            pieces = russian.components(separatedBy: "{}").map { Array($0.utf8) }
            self.english = english.components(separatedBy: "{}")
            weight = pieces.reduce(0) { $0 + $1.count }
        }

        func match(_ text: [UInt8]) -> [[UInt8]]? {
            let first = pieces[0], last = pieces[pieces.count - 1]
            guard pieces.count > 1 else { return text == first ? [] : nil }
            guard text.count >= weight, text.starts(with: first), text.suffix(last.count).elementsEqual(last) else { return nil }
            let end = text.count - last.count
            var from = first.count, values: [[UInt8]] = []
            for piece in pieces[1..<(pieces.count - 1)] {
                guard let at = Self.find(piece, in: text, from: from, to: end) else { return nil }
                values.append(Array(text[from..<at]))
                from = at + piece.count
            }
            guard from <= end else { return nil }
            return values + [Array(text[from..<end])]
        }

        private static func find(_ piece: [UInt8], in text: [UInt8], from: Int, to end: Int) -> Int? {
            guard end - piece.count >= from else { return nil }
            return (from...(end - piece.count)).first { text[$0] == piece[0] && text[$0..<($0 + piece.count)].elementsEqual(piece) }
        }
    }

    /// Сначала самые подробные: общее «ОШИБКА: {}» подошло бы ко всему.
    static let templates = table.map(Template.init).sorted { $0.weight > $1.weight }

    static let table: [(String, String)] = [
        // Отчёт самого приложения
        ("Видно без root:", "Visible without root:"), ("Отчёт vpn-guard:", "vpn-guard report:"), ("нет данных", "no data"), ("есть  {}", "yes   {}"), ("НЕТ   {}", "NO    {}"),
        ("Папка vpn-guard: {}", "vpn-guard folder: {}"), ("Служба: {}", "Service: {}"), ("Сторож: {}", "Watchdog: {}"), ("Сокет моста: {}", "Bridge socket: {}"),
        // Общие начала
        ("ПЛОХО: {}", "BAD: {}"), ("ПЛОХО {}", "BAD   {}"), ("ок    {}", "ok    {}"), ("ВНИМАНИЕ: {}", "WARNING: {}"),
        ("ОШИБКА: {}", "ERROR: {}"), ("ОШИБКА ({}): {}", "ERROR ({}): {}"), ("КРИТИЧНО: {}", "CRITICAL: {}"),
        ("{} :: не ответила за {} с", "{} :: no answer in {} s"), ("не ответила за {} с", "no answer in {} s"),
        // status
        ("Служба {}: загружена", "Service {}: loaded"), ("служба {} НЕ загружена", "service {} is NOT loaded"),
        ("автозапуск службы {} отключён, после перезагрузки её не будет", "service {} will not start at boot, so it will be gone after a restart"),
        ("не проверить автозапуск службы {}", "cannot check whether service {} starts at boot"),
        ("автозапуск службы {} не отключён, после перезагрузки она вернётся", "service {} still starts at boot and will return after a restart"),
        ("launchd не отвечает, загружена ли служба {}", "launchd does not say whether service {} is loaded"),
        ("Сервер VPN: {}", "VPN server: {}"), ("Можно выбрать: {}", "Available: {}"),
        ("Прокси: включён", "Proxy: on"), ("Прокси: выключен", "Proxy: off"),
        ("Прокси: в macOS стоит другой", "Proxy: macOS is set to a different one"), ("Прокси: не проверить", "Proxy: cannot check"),
        ("На экране: {}", "Using the Mac: {}"),
        ("Профиль с VPN: {}", "VPN account: {}"), ("Второй профиль: {}", "Second account: {}"), ("не задан", "not set"),
        ("Вариант профилей: {}", "Account mode: {}"),
        ("{}: вышел полностью", "{}: fully logged out"), ("{}: ещё работает - {}", "{}: still running - {}"), ("{}: не проверить, вышел ли", "{}: cannot check whether logged out"),
        ("вышел полностью", "fully logged out"), ("ещё работает - {}", "still running - {}"), ("не проверить, вышел ли", "cannot check whether logged out"),
        ("{} и ещё {}", "{} and {} more"), ("вход в списке who", "a login listed by who"), ("графический сеанс", "a graphical session"),
        ("Быстрое переключение: выключено", "Fast user switching: off"),
        ("быстрое переключение включено, у {} сети не будет", "fast user switching is on, {} will have no internet"),
        ("Режим: {} ({}), обновлён {} с назад", "Mode: {} ({}), updated {} s ago"), ("Режим: {}. {}", "Mode: {}. {}"),
        ("служба давно не отвечала", "the service has not answered for a while"),
        ("Файрвол: включён, правила совпадают", "Firewall: on, rules match"), ("файрвол выключен или правила другие", "the firewall is off or its rules are different"),
        ("Запрет проверен пробным пакетом {} с назад", "Block tested with a probe packet {} s ago"),
        ("Запрет проверен пробным пакетом {} с назад, но только внутри Mac", "Block tested with a probe packet {} s ago, but only inside the Mac"),
        ("Запрет пока проверен только внутри Mac, без пакета к роутеру", "The block has only been tested inside the Mac so far, without a packet to the router"),
        ("запрет давно не проверялся пробным пакетом", "the block has not been tested with a probe packet for a while"),
        ("VPN: работает через {}", "VPN: working through {}"), ("VPN: {}", "VPN: {}"),
        ("режим неизвестен, основная служба не работает", "mode unknown, the main service is not running"),
        ("Запасной барьер: выключены сетевые службы: {}", "Fallback barrier: network services turned off: {}"),
        ("Пробный срок вышел: у {} сеть закрыта. on - оставить защиту, off - снять", "The trial is over: {} has no internet. on - keep the protection, off - remove it"),
        ("Пробный режим до: {}", "Trial until: {}"),
        ("не создать файл диагностики в {}", "cannot create a diagnostics file in {}"),
        ("нет {}, общий срок status не обеспечен", "{} is missing, status has no overall time limit"),
        ("нет {}, общий срок test не обеспечен", "{} is missing, test has no overall time limit"),
        ("проверка не ответила: {} ({})", "check did not answer: {} ({})"), ("срок истёк, не проверено: {} ({})", "out of time, not checked: {} ({})"),
        ("проверка не ответила", "check did not answer"), ("срок истёк, не проверено", "out of time, not checked"),
        ("не определить uid root: команда id не ответила за {} с", "cannot get the uid of root: id did not answer in {} s"), ("нужен sudo", "sudo is required"),
        // Названия проверок
        ("служба {}", "service {}"), ("автозапуск службы {}", "start at boot of service {}"), ("настройки", "settings"), ("прокси", "proxy"), ("команда", "command"),
        ("остатки процессов {}", "remaining processes of {}"), ("текущий пользователь", "current user"), ("быстрое переключение", "fast user switching"), ("файрвол", "firewall"),
        ("права {}", "permissions of {}"), ("доступ к ключу", "access to the key"), ("сервер {}", "server {}"), ("синтаксис правил {}", "rule syntax {}"), ("список сетевых служб", "list of network services"),
        // test
        ("только root: {}", "root only: {}"), ("права: {}", "permissions: {}"), ("ключ закрыт", "the key is protected"), ("ключ открыт", "the key is NOT protected"),
        ("профили {}", "accounts {}"), ("конфиг WireGuard", "WireGuard config"), ("синтаксис правил: {}", "rule syntax: {}"),
        ("список сетевых служб читается", "the list of network services can be read"), ("networksetup: запасной барьер не сработает", "networksetup: the fallback barrier will not work"),
        ("пределы времени команд", "command time limits"), ("--- текущее состояние", "--- current state"),
        ("срок test истёк, текущее состояние не проверено", "test ran out of time, the current state was not checked"),
        // Настройки, файлы и конфиг
        ("нет файла настроек {}", "no settings file {}"), ("неизвестная настройка {}", "unknown setting {}"), ("неверные имена профилей", "invalid account names"),
        ("нет пользователя {}", "no user {}"), ("{} - системный пользователь", "{} is a system user"),
        ("{} - ссылка", "{} is a link"), ("не прочитать права {}", "cannot read the permissions of {}"), ("владелец {} не root", "{} is not owned by root"),
        ("{} может менять не только root ({})", "others than root can change {} ({})"), ("{} доступен не только root ({})", "others than root can read {} ({})"),
        ("конфиг WireGuard: {}", "WireGuard config: {}"), ("два раздела Interface", "two Interface sections"), ("нужен ровно один Peer", "exactly one Peer is needed"),
        ("неизвестный раздел, строка {}", "unknown section, line {}"), ("ошибка в строке {}", "error in line {}"), ("запрещённый параметр, строка {}", "forbidden parameter, line {}"),
        ("повтор параметра, строка {}", "repeated parameter, line {}"), ("нет верного PrivateKey", "no valid PrivateKey"), ("нет верного PublicKey", "no valid PublicKey"),
        ("неверный PresharedKey", "invalid PresharedKey"), ("нужен Address IPv4 с маской /32", "an IPv4 Address with mask /32 is needed"), ("нужен DNS IPv4", "an IPv4 DNS is needed"),
        ("AllowedIPs должен содержать 0.0.0.0/0", "AllowedIPs must contain 0.0.0.0/0"), ("Endpoint должен быть вида IPv4:порт, не имя", "Endpoint must be IPv4:port, not a name"), ("неверный MTU", "invalid MTU"),
        // Почему сеть закрыта
        ("настройки не прочитаны", "settings could not be read"), ("не определить, кто на экране", "cannot tell who is using the Mac"),
        ("на экране не {} и не {}", "neither {} nor {} is using the Mac"), ("на экране не {}", "{} is not using the Mac"), ("включено быстрое переключение пользователей", "fast user switching is on"),
        ("закрываю фоновые службы {}", "closing background services of {}"), ("фоновые службы {} не закрываются: {}", "background services of {} do not close: {}"),
        ("{} вышел, закрываю оставшиеся фоновые службы: {}", "{} has logged out, closing the background services left: {}"), ("фоновые службы {} не закрыты: {}", "background services of {} were not closed: {}"),
        ("проверяю, что {} вышел полностью", "checking that {} has fully logged out"), ("{} ещё работает: {}", "{} is still running: {}"), ("не проверить, вышел ли {}", "cannot check whether {} has logged out"),
        ("запуск", "starting"), ("переход к {}", "switching to {}"), ("поднимаю VPN", "starting the VPN"), ("жду Wi-Fi", "waiting for Wi-Fi"), ("жду повтора VPN", "waiting to retry the VPN"),
        ("профиль сменился", "the account changed"), ("сеть сменилась", "the network changed"), ("конфиг WireGuard не годится", "the WireGuard config is not usable"),
        ("жду проверки запрета: {}", "waiting for the block to be tested: {}"), ("открытый режим не подтверждён: {}", "open mode not confirmed: {}"),
        ("обычный интернет для {}", "normal internet for {}"), ("VPN через {}", "VPN through {}"), ("VPN не работает: {}", "the VPN is not working: {}"),
        ("пробный срок вышел: on - оставить защиту, off - снять", "the trial is over: on - keep the protection, off - remove it"),
        // VPN
        ("нет сети", "no network"), ("scutil не ответил", "scutil did not answer"), ("основной канал {}: работает другой VPN, отключи его и его On Demand", "main connection {}: another VPN is running, turn it off together with its On Demand"),
        ("не определён шлюз", "gateway not found"), ("сервер VPN ещё не ответил", "the VPN server has not answered yet"), ("часы Mac ушли назад", "the Mac's clock went back"),
        ("сервер VPN молчит {} с", "the VPN server has been silent for {} s"), ("нет туннеля", "no tunnel"), ("процесс wireguard-go не работает", "wireguard-go is not running"),
        ("у {} нет адреса {}", "{} has no address {}"), ("маршрут {} не через {}", "route {} does not go through {}"), ("маршрут к серверу VPN не через {}", "the route to the VPN server does not go through {}"),
        ("DNS туннеля не настроен", "the tunnel's DNS is not set"), ("не проверить, работает ли wireguard-go", "cannot check whether wireguard-go is running"),
        ("непонятный список процессов wireguard-go", "unexpected list of wireguard-go processes"), ("wireguard-go не завершился, останавливаю принудительно", "wireguard-go did not quit, forcing it to stop"),
        ("wireguard-go не остановлен", "wireguard-go was not stopped"), ("DNS туннеля не убран", "the tunnel's DNS was not removed"), ("туннель не создан", "the tunnel was not created"),
        ("wireguard-go не создал utun", "wireguard-go did not create utun"), ("wg setconf не принял конфиг", "wg setconf rejected the config"), ("wg setconf не принял конфиг: {}", "wg setconf rejected the config: {}"),
        ("scutil не записал DNS", "scutil did not save the DNS"),
        ("wireguard-go: {}", "wireguard-go: {}"), ("{} (повторов: {})", "{} (repeated: {})"), ("и ещё разных сообщений: {}", "and other messages: {}"),
        // Файрвол и запасной барьер
        ("pfctl не читает правила: {}", "pfctl cannot read the rules: {}"), ("pfctl не отдал основные правила", "pfctl did not return the main rules"),
        ("В pf нет системной точки com.apple/*: загружаю штатный /etc/pf.conf", "pf has no com.apple/* anchor: loading the standard /etc/pf.conf"), ("не загрузить /etc/pf.conf", "cannot load /etc/pf.conf"),
        ("точка com.apple/* в pf: {}, а должна быть первым правилом", "com.apple/* anchor in pf: {}, but it must be the first rule"),
        ("pf не включается", "pf does not turn on"), ("pf не включается: {}", "pf does not turn on: {}"), ("pfctl -E не вернул токен", "pfctl -E did not return a token"), ("не записать токен pf", "cannot save the pf token"),
        ("pf остался выключен", "pf is still off"), ("Правила изменены или сброшены: восстанавливаю", "The rules were changed or reset: restoring them"),
        ("правила pf не загрузились", "the pf rules did not load"), ("правила не появились в pf", "the rules did not appear in pf"), ("старые соединения не сброшены", "old connections were not dropped"),
        ("pfctl не отдал счётчики правил", "pfctl did not return the rule counters"), ("пробный пакет к {} прошёл сквозь запрет", "a probe packet to {} got through the block"), ("непонятные счётчики pf", "unexpected pf counters"),
        ("pf не заметил пробный пакет к {}: правила загружены, но не действуют", "pf did not notice the probe packet to {}: the rules are loaded but have no effect"),
        ("{}. Выключаю сетевые службы", "{}. Turning network services off"), ("{}. Сеть закрыта запасным барьером", "{}. The network is blocked by the fallback barrier"),
        ("{}. Запасной барьер сработал не полностью, защита НЕ гарантирована: выключи Wi-Fi и вынь кабель", "{}. The fallback barrier only partly worked, protection is NOT guaranteed: turn off Wi-Fi and unplug the cable"),
        ("{}. Нужна перезагрузка Mac", "{}. The Mac needs a restart"),
        ("ifconfig не отдал список интерфейсов", "ifconfig did not return the list of interfaces"), ("networksetup не отдал список служб", "networksetup did not return the list of services"),
        ("сетевые службы не выключились", "network services did not turn off"), ("Службы '{}' больше нет, пропускаю", "Service '{}' no longer exists, skipping"), ("служба '{}' не включилась", "service '{}' did not turn on"),
        // Журнал
        ("Запуск", "Starting"), ("Остановка: закрываю сеть, сетевые службы выключены до следующего запуска", "Stopping: blocking the network, network services stay off until the next start"),
        ("Запрет pf проверен, сетевые службы включены", "The pf block has been tested, network services are on"), ("не все сетевые службы включены, повторю", "not all network services are on, will retry"),
        ("сетевые службы выключены не полностью", "not all network services were turned off"), ("Жду Wi-Fi. Сеть закрыта", "Waiting for Wi-Fi. The network is blocked"),
        ("ОШИБКА VPN: {}. Сеть закрыта, повтор через {} с", "VPN ERROR: {}. The network is blocked, retrying in {} s"),
        ("не записать состояние", "cannot save the state"), ("повреждён {}, считаю срок вышедшим", "{} is damaged, treating the trial as over"),
        ("туннель не убран, сеть остаётся закрытой", "the tunnel was not removed, the network stays blocked"),
        ("Основная служба работает", "The main service is running"), ("Основная служба не отвечает или ещё не запущена: закрываю сеть", "The main service does not answer or has not started yet: blocking the network"),
        ("Основная служба зависла: перезапускаю", "The main service is stuck: restarting it"),
        ("vpn-guard: ротация журнала не удалась", "vpn-guard: could not rotate the log"), ("vpn-guard: нет {} или она чужая", "vpn-guard: {} is missing or is not ours"),
        ("(нет файла или он недоступен)", "(the file is missing or cannot be read)"),
        // on, off, use
        ("нет {}: vpn-guard не установлен", "no {}: vpn-guard is not installed"), ("{} создан не нами, ничего не изменено", "{} was not created by us, nothing was changed"), ("не открыть {}", "cannot open {}"),
        ("другая команда vpn-guard ещё выполняется, ничего не изменено", "another vpn-guard command is still running, nothing was changed"), ("не занять {} (код {}), ничего не изменено", "cannot lock {} (code {}), nothing was changed"),
        ("{} заменён во время ожидания, ничего не изменено. Повтори", "{} was replaced while waiting, nothing was changed. Try again"), ("не записать {}", "cannot write {}"),
        ("туннель не убран, запрет НЕ снят", "the tunnel was not removed, the block is STILL on"), ("не проверить, сняты ли правила: {}", "cannot check whether the rules were removed: {}"), ("правила остались в pf", "the rules are still in pf"),
        ("включи службы сам: Системные настройки > Сеть, список в {}", "turn the services on yourself: System Settings > Network, the list is in {}"),
        ("убери прокси сам: Системные настройки > Сеть > Подробнее > Прокси", "remove the proxy yourself: System Settings > Network > Details > Proxies"),
        ("bootout вернул ошибку, проверяю результат", "bootout returned an error, checking the result"),
        ("launchd не отвечает, загружена ли служба {}. Ничего не изменено", "launchd does not say whether service {} is loaded. Nothing was changed"),
        ("launchd не отвечает, загружена ли служба. Ничего не изменено", "launchd does not say whether the service is loaded. Nothing was changed"),
        ("{} ещё работает ({}). После отката его программы выйдут в интернет напрямую.", "{} is still running ({}). After this its programs will connect directly."), ("не проверить", "cannot check"),
        ("не подтверждено, что сторож остановился. Запрет не снят, повтори off", "no confirmation that the watchdog stopped. The block is still on, repeat off"), ("сторож не возвращён", "the watchdog was not restored"),
        ("не подтверждено, что служба {} остановилась. Запрет не снят. Повтори off или перезагрузи Mac: защита вернётся сама", "no confirmation that service {} stopped. The block is still on. Repeat off or restart the Mac: the protection will return by itself"),
        ("откат выполнен не полностью, см. сообщения выше. Повтори off. После перезагрузки защита вернётся сама", "not everything was undone, see the messages above. Repeat off. After a restart the protection will return by itself"),
        ("не удалён {}", "{} was not deleted"), ("сеть открыта, но автозапуск не отключён:{}. После перезагрузки защита вернётся. Повтори off", "the network is open, but these still start at boot:{}. After a restart the protection will return. Repeat off"),
        ("не подтверждено, что служба {} выгружена. Проверь: status", "no confirmation that service {} is unloaded. Check: status"),
        ("Защита ВЫКЛЮЧЕНА, откат проверен. Все профили, включая {}, теперь выходят в обычный интернет.", "Protection is OFF, and this was checked. All accounts, including {}, now have normal internet."),
        ("служба {} не включена", "service {} was not enabled"), ("за {} с нет подтверждения, что обе службы работают. Сеть может быть закрыта. Проверь status и {}", "no confirmation in {} s that both services are running. The network may be blocked. Check status and {}"),
        ("Обе службы работают. Проверь: status", "Both services are running. Check: status"),
        ("конфиг не заменён", "the config was not replaced"), ("Защита выключена: новый сервер заработает после on.", "Protection is off: the new server will be used after on."),
        ("конфиг заменён, но служба не перезапущена. Перезагрузи Mac", "the config was replaced, but the service was not restarted. Restart the Mac"),
        ("укажи сервер из списка в status: use ИМЯ", "name a server from the list in status: use NAME"), ("сервера {} нет в списке, ничего не изменено", "server {} is not in the list, nothing was changed"),
        ("файл сервера {} испорчен, ничего не изменено", "the file of server {} is damaged, nothing was changed"),
        ("прежний конфиг не сохранён, ничего не изменено", "the previous config was not saved, nothing was changed"), ("нынешнему серверу не дать имя, ничего не изменено", "the current server could not be named, nothing was changed"), ("Выбран сервер {}", "Server {} selected"),
        // Список серверов
        ("Новый файл этого сервера ещё не действует: use {}", "The new file of this server is not in use yet: use {}"),
        ("не записать {}, ничего не добавлено", "cannot write {}, nothing was added"),
        ("файлов нет или они слишком большие, ничего не добавлено", "there are no files or they are too large, nothing was added"),
        ("это не файлы WireGuard, ничего не добавлено", "these are not WireGuard files, nothing was added"), ("файл WireGuard не подошёл, ничего не добавлено", "a WireGuard file is not suitable, nothing was added"),
        ("в файле WireGuard нет имени сервера, ничего не добавлено", "a WireGuard file has no server name, nothing was added"), ("сервер {} прислан дважды, ничего не добавлено", "server {} was sent twice, nothing was added"),
        ("список серверов не записан полностью, проверь его и повтори", "the server list was not fully saved, check it and try again"), ("Добавлен сервер {}", "Server {} added"),
        ("укажи сервер из списка в status: remove-server ИМЯ", "name a server from the list in status: remove-server NAME"), ("сервера {} нет в списке", "server {} is not in the list"),
        ("сервер {} сейчас выбран, сначала выбери другой", "server {} is in use now, choose another one first"), ("сервер {} не удалён", "server {} was not deleted"), ("Удалён сервер {}", "Server {} deleted"),
        // Профили
        ("профиля {} нет в macOS, обычного интернета у него не будет", "account {} was not found on this Mac, it will not get normal internet"),
        ("профиля {} нет в macOS", "account {} was not found on this Mac"),
        ("{} вышел, но ещё работают: {}", "{} logged out but some programs are still running: {}"),
        ("служба {} загружена, но не работает", "service {} is loaded but not running"),
        ("режим записан прежней службой", "the mode was written by a previous service"),
        ("режим меняется, повтори status", "the mode is changing, run status again"),
        ("запрет ещё стоит, повтори off", "the block is still in place, run off again"),
        ("не проверить, снят ли запрет, повтори off", "cannot check whether the block was removed, run off again"),
        ("сеть открыта, но автозапуск сторожа не отключён. После перезагрузки он закроет сеть, а VPN не включится. Повтори off", "the network is open, but the watchdog still starts with the Mac. After a restart it will close the network and the VPN will not turn on. Run off again"),
        ("в macOS выключены все сетевые службы. Включи Wi-Fi: Системные настройки > Сеть", "all network services are turned off in macOS. Turn on Wi-Fi: System Settings > Network"),
        ("добавление серверов прервалось, список остался прежним. Добавь файлы ещё раз, а до этого их не удаляй", "adding servers was interrupted, the list has not changed. Add the files again and do not delete them before that"),
        ("у сервера {} слишком много прежних файлов, удали лишние", "server {} has too many previous files, delete the ones you do not need"),
        ("прежний файл сервера не сохранён, ничего не добавлено", "the previous server file was not saved, nothing was added"),
        ("диск полон, не записать, какие сетевые службы выключены", "the disk is full, cannot save which network services are off"),
        ("эта сеть выдаёт за роутер сам Mac, подключись к другой", "this network names the Mac itself as the router, connect to another one"),
        ("не найти профиль {} в macOS", "cannot find account {} on this Mac"),
        ("профиль {} создан заново, перечитываю настройки", "account {} was created again, reading the settings"),
        ("ping не ответил, запрет не проверить", "ping did not answer, cannot check the block"),
        ("не проверить, включён ли pf: {}", "cannot check whether pf is on: {}"),
        ("у службы '{}' стоит другой прокси", "service '{}' uses a different proxy"),
        ("Прежний файл остался в списке: {}", "The previous file is still in the list: {}"),
        ("прежний список серверов не восстановлен, его копия в {}", "the previous server list was not restored, its copy is in {}"),
        ("список серверов не записан полностью, прежний вернёт следующая команда со списком", "the server list was not fully saved, the next list command will restore the previous one"),
        ("служба не перезапущена, прежний конфиг оставлен", "the service did not restart, the previous config was kept"),
        ("прокси приложения удалён: VPNALL не работает", "the app proxy was removed: VPNALL is not running"),
        ("на экране нет обычного профиля", "no regular account is using the Mac"),
        ("перезагрузи Mac, чтобы выключить быстрое переключение во всех сеансах", "restart the Mac to turn off fast user switching in all sessions"),
        ("не подтверждено отключение прокси приложения, проверь настройки сети", "could not verify that the app proxy is off, check network settings"),
        ("убираю прокси приложения", "removing the app proxy"),
        ("Пробный срок вышел: сеть закрыта во всех профилях. on - оставить защиту, off - снять", "The trial is over. All accounts are offline. on - keep protection, off - remove it"),
        ("после отката программы всех профилей выйдут в интернет напрямую.", "after rollback, apps in all accounts will connect directly to the internet."),
        ("Защита ВЫКЛЮЧЕНА, откат проверен. Все профили теперь выходят в обычный интернет.", "Protection is OFF and rollback was verified. All accounts now have normal internet."),
        ("неверное имя второго профиля, нужно до 32 знаков", "invalid second account name, use up to 32 characters"),
        ("укажи вариант: profiles one, profiles second ИМЯ или profiles all", "choose a mode using profiles one, profiles second NAME or profiles all"),
        ("профиль не подошёл, ничего не изменено", "invalid account, nothing was changed"),
        ("не удалось проверить обе службы, сначала выполни on или off", "could not verify both services, run on or off first"),
        ("настройка профилей не завершена, повтори profiles", "account setup is incomplete, repeat profiles"),
        ("не подтверждено отключение быстрого переключения. Повтори profiles и перезагрузи Mac", "could not verify that fast user switching is off. Repeat profiles and restart the Mac"),
        ("настройки записаны, но служба не перезапущена. Перезагрузи Mac", "settings saved but the service did not restart. Restart the Mac"),
        ("Во всех обычных профилях интернет только через VPN. Прокси приложения недоступен.", "All regular accounts use the VPN only. The app proxy is unavailable."),
        ("Второй профиль: {}. У него будет обычный интернет, когда {} выйдет полностью.", "Second account: {}. It will have normal internet when {} logs out completely."),
        ("включено быстрое переключение пользователей. Пока оно включено, у {} сети не будет.", "fast user switching is on. While it is on, {} will have no internet."),
        ("Быстрое переключение выключено. Перезагрузи Mac, чтобы применить это во всех сеансах.", "Fast user switching is now off. Restart the Mac to apply this to all sessions."),
        ("Быстрое переключение уже выключено. Повторная перезагрузка не нужна.", "Fast user switching is already off. No additional restart is needed."),
        ("Второй профиль убран: интернет есть только у {}, через VPN.", "Second account removed. Only {} has internet access, through the VPN."),
        ("Защита выключена. Настройка заработает после on.", "Protection is off. This setting takes effect after on."),
        ("прокси приложения недоступен, когда все профили используют VPN", "the app proxy is unavailable when all accounts use the VPN"),
        // Прокси
        ("прокси не убран, networksetup не отдал список служб", "the proxy was not removed, networksetup did not return the list of services"), ("прокси не убран у службы '{}'", "the proxy was not removed from service '{}'"),
        ("не прочитать прокси службы '{}'", "cannot read the proxy of service '{}'"), ("настройка сети не принята", "the network setting was not accepted"), ("macOS не применила прокси", "macOS did not apply the proxy"),
        ("прокси убран не полностью, см. сообщения выше. Повтори proxy-off", "the proxy was not fully removed, see the messages above. Repeat proxy-off"), ("Прокси выключен", "Proxy is off"), ("Прокси включён", "Proxy is on"),
        ("прокси включается только поверх работающего VPN. Ничего не изменено", "the proxy only turns on over a working VPN. Nothing was changed"),
        ("в настройках сети уже стоит другой прокси, сначала выключи его. Ничего не изменено", "a different proxy is already set in the network settings, turn it off first. Nothing was changed"),
        ("не прочитать нынешние настройки прокси, ничего не изменено", "cannot read the current proxy settings, nothing was changed"),
        ("прокси не включён: {}. Настройка убрана не полностью, повтори proxy-off", "the proxy was not turned on: {}. The setting was not fully removed, repeat proxy-off"),
        ("прокси не включён: {}. Настройка возвращена", "the proxy was not turned on: {}. The setting was put back"), ("VPN отключился, прокси убран", "the VPN disconnected, the proxy was removed"),
    ]
}
