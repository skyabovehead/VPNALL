import Foundation
import Testing
@testable import GuardCore

private func hasRussian(_ text: String) -> Bool { text.contains(/[а-яА-ЯёЁ]/) }
private func english(_ text: String) -> String { Language.$local.withValue(.en) { ScriptText.show(text) } }

@Suite struct LanguageTests {
    /// Каждое сообщение из самого vpn-guard.sh. Новое сообщение без перевода уронит этот тест.
    @Test func everyScriptMessageIsTranslated() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appending(path: "vpn-guard/vpn-guard.sh"), encoding: .utf8)
        // Эти команды работают только в Терминале, приложение их вывода не видит.
        let terminalOnly = ["set_conf", "add_servers", "second_user", "usage"]
        // Куски, из которых складываются сообщения. Целиком они проверены в `assembled` и `realStatuses`.
        let pieces = [" и ещё ", " (повторов: ", "и ещё разных сообщений: ", "Запрет проверен пробным пакетом X с назадX"]
        var function = "", checked = 0
        for line in script.split(separator: "\n") {
            if let match = line.prefixMatch(of: /([a-z_]+)\(\)/) { function = String(match.1) }
            guard !terminalOnly.contains(function), !line.contains(/^\s*#/) else { continue }
            for message in Self.strings(String(line)) where hasRussian(message) && !pieces.contains(message) {
                checked += 1
                #expect(!hasRussian(english(message)), "нет перевода: \(message)")
            }
        }
        // Если разбор строк сломается, пустая проверка не должна пройти.
        #expect(checked > 180)
    }

    /// Строки в кавычках, где подстановки bash заменены на X.
    private static func strings(_ line: String) -> [String] {
        var line = line.replacing(/[ \t]#[ \t].*$/, with: "")
        while let match = line.firstMatch(of: /\$\([^()]*\)|\$\{[^{}]*\}/) { line.replaceSubrange(match.range, with: "X") }
        line = line.replacing(/\$[A-Za-z_]+|\$[0-9*?]|%s/, with: "X")
        return line.matches(of: /"([^"]*)"|'([^']*)'/).map { String($0.1 ?? $0.2 ?? "").replacingOccurrences(of: "\\n", with: "") }
    }

    @Test(arguments: [
        ("mac: ещё работает - Finder (640), loginwindow (412) и ещё 118", "mac: still running - Finder (640), loginwindow (412) and 118 more"),
        ("Режим: closed (VPN не работает: сервер VPN молчит 190 с), обновлён 2 с назад", "Mode: closed (the VPN is not working: the VPN server has been silent for 190 s), updated 2 s ago"),
        ("2026-12-25 16:51:50 Режим: failed. pf не включается. Сеть закрыта запасным барьером",
         "2026-12-25 16:51:50 Mode: failed. pf does not turn on. The network is blocked by the fallback barrier"),
        ("ОШИБКА VPN: нет сети. Сеть закрыта, повтор через 4 с", "VPN ERROR: no network. The network is blocked, retrying in 4 s"),
        ("ПЛОХО: VPN: нет туннеля", "BAD: VPN: no tunnel"),
        ("ПЛОХО: проверка не ответила: файрвол (pfctl)", "BAD: check did not answer: firewall (pfctl)"),
        ("ОШИБКА (124): launchctl print system :: не ответила за 3 с", "ERROR (124): launchctl print system :: no answer in 3 s"),
        ("ОШИБКА: прокси не включён: macOS не применила прокси. Настройка возвращена", "ERROR: the proxy was not turned on: macOS did not apply the proxy. The setting was put back"),
        ("wireguard-go: ERROR: peer (повторов: 12)", "wireguard-go: ERROR: peer (repeated: 12)"),
        ("wireguard-go: и ещё разных сообщений: 3", "wireguard-go: and other messages: 3"),
        ("== /var/log/vpn-guard.log\n(нет файла или он недоступен)", "== /var/log/vpn-guard.log\n(the file is missing or cannot be read)"),
        ("Запрет проверен пробным пакетом 7 с назад, но только внутри Mac", "Block tested with a probe packet 7 s ago, but only inside the Mac"),
        ("что-то новое", "что-то новое"), ("", ""), ("a\n\nb\n", "a\n\nb\n"),
    ])
    func assembled(russian: String, translated: String) {
        #expect(english(russian) == translated)
        #expect(Language.$local.withValue(.ru) { ScriptText.show(russian) } == russian)
    }

    /// Пропусков в обоих языках поровну, иначе часть сообщения пропала бы.
    @Test func templatesMatch() {
        for (russian, english) in ScriptText.table {
            #expect(russian.components(separatedBy: "{}").count == english.components(separatedBy: "{}").count, "\(russian)")
            #expect(!hasRussian(english) && !english.isEmpty)
        }
        #expect(Set(ScriptText.table.map(\.0)).count == ScriptText.table.count)
    }

    @Test func realStatuses() throws {
        let fixtures = try #require(Bundle.module.url(forResource: "Fixtures", withExtension: nil))
        for file in try FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil) {
            let text = english(try String(contentsOf: file, encoding: .utf8))
            #expect(!hasRussian(text), "\(file.lastPathComponent): \(text)")
        }
        #expect(!hasRussian(english(InstallationProbe { _ in true }.report() + "\n" + InstallationProbe { _ in false }.report())))
    }

    @Test func errors() {
        let failures: [BridgeFailure] = [.badRequest, .notAuthorized, .rightMissing, .busy, .guardMissing, .guardUnsafe, .timedOut, .internalError, .cancelled,
                                         .unconfirmed, .helperStuck, .authorizationExpired, .stillRunning, .stateChanged]
        let commands: [GuardCommand] = GuardCommand.allCases
        let errors: [GuardError] = [.guardNotInstalled, .bridgeNotInstalled, .accessDenied, .untrustedBridge, .timedOut, .malformedResponse, .versionMismatch(2), .io("x")]
            + failures.map(GuardError.rejected) + commands.map { .commandFailed($0, output: "Выбран сервер X\nОШИБКА: pf остался выключен\n") }
        Language.$local.withValue(.en) {
            for error in errors { #expect(!hasRussian(error.message + (error.hint ?? "")), "\(error)") }
            #expect(errors.last?.hint == "ERROR: pf is still off")
        }
        // Причина, а не совет удалить исходники, который прежний скрипт печатал последним.
        let old = GuardError.commandFailed(.addServer, output: "ОШИБКА: не добавлен -: нет файла или это не конфиг WireGuard\nИсходные файлы содержат ключи: удали их сам.\n")
        let oldProfiles = GuardError.commandFailed(.profiles, output: "vpn-guard.sh status   состояние\n")
        #expect(Language.$local.withValue(.en) { oldProfiles.hint?.contains("older") == true })
        #expect(Language.$local.withValue(.ru) { old.hint }?.contains("старее приложения") == true && Language.$local.withValue(.en) { !hasRussian(old.hint ?? "я") })
        #expect(Language.$local.withValue(.ru) { GuardError.commandFailed(.use, output: "ОШИБКА: причина\nСовет\n").hint } == "ОШИБКА: причина")
        Language.$local.withValue(.ru) { #expect(errors.last?.hint == "ОШИБКА: pf остался выключен") }
    }

    @Test(arguments: [
        (["en-US", "ru-CH"], Language.en), (["ru-CH", "en-US"], .ru), (["de-DE", "ru"], .ru), (["de-DE", "fr"], .en), ([], .en),
    ])
    func systemLanguage(system: [String], language: Language) { #expect(Language.preferred(system) == language) }

    @Test func choiceIsRemembered() throws {
        let name = "vpnall-test-\(UUID().uuidString)", preferences = try #require(UserDefaults(suiteName: name))
        defer { preferences.removePersistentDomain(forName: name) }
        Language.ru.save(to: preferences, system: ["en-US", "ru-CH", "de-DE"])
        #expect(preferences.stringArray(forKey: "AppleLanguages") == ["ru-CH", "en-US", "de-DE"])
        Language.en.save(to: preferences, system: ["ru-CH"])
        #expect(preferences.stringArray(forKey: "AppleLanguages") == ["en", "ru-CH"])
    }

    @Test func phraseFollowsLanguage() {
        let phrase = Language.$local.withValue(.ru) { Phrase { tr("да", "yes") } }
        #expect(Language.$local.withValue(.en) { phrase.text } == "yes")
        #expect(Language.$local.withValue(.ru) { phrase.text } == "да")
    }
}
