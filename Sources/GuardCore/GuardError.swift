import Foundation

public enum GuardError: Error, Equatable, Sendable {
    case guardNotInstalled
    case bridgeNotInstalled
    case accessDenied
    case untrustedBridge
    case timedOut
    case malformedResponse
    case versionMismatch(Int)
    case rejected(BridgeFailure)
    case commandFailed(GuardCommand, output: String)
    case io(String)

    public var message: String {
        switch self {
        case .guardNotInstalled: tr("vpn-guard не установлен", "vpn-guard is not installed")
        case .bridgeNotInstalled: tr("Мост к службе не установлен или не запущен", "The bridge to the service is not installed or not running")
        case .accessDenied: tr("Нет доступа к мосту", "No access to the bridge")
        case .untrustedBridge: tr("На адресе моста отвечает не root", "Something other than root answers at the bridge address")
        case .timedOut: tr("Мост не ответил вовремя", "The bridge did not answer in time")
        case .malformedResponse: tr("Непонятный ответ моста", "Unexpected answer from the bridge")
        case .versionMismatch(let version):
            tr("Мост другой версии: \(version), нужна \(BridgeProtocol.version)",
               "Wrong bridge version: \(version), need \(BridgeProtocol.version)")
        case .rejected(let failure):
            switch failure {
            case .badRequest: tr("Мост не принял запрос", "The bridge did not accept the request")
            case .notAuthorized: tr("Действие не подтверждено паролем администратора", "Not confirmed with an administrator password")
            case .rightMissing: tr("Право на изменение защиты не настроено", "The right to change protection is not set up")
            case .busy: tr("Мост выполняет другое действие", "The bridge is busy with another action")
            case .guardMissing: tr("Мост не нашёл vpn-guard", "The bridge did not find vpn-guard")
            case .guardUnsafe: tr("Файл vpn-guard может менять не только root", "Others than root can change the vpn-guard file")
            case .timedOut: tr("vpn-guard не закончил работу вовремя", "vpn-guard did not finish in time")
            case .internalError: tr("Внутренняя ошибка моста", "Internal bridge error")
            case .cancelled: tr("Команда прервана", "The command was interrupted")
            case .unconfirmed: tr("Результат команды не подтверждён", "The result of the command is not confirmed")
            case .helperStuck: tr("Процесс vpn-guard не завершился", "The vpn-guard process did not quit")
            case .authorizationExpired: tr("Пароль введён слишком поздно", "The password was entered too late")
            case .stillRunning: tr("Команда ещё выполняется", "The command is still running")
            case .stateChanged: tr("Состояние изменилось, пока вводился пароль", "The state changed while the password was being entered")
            }
        case .commandFailed(let command, _):
            switch command {
            case .on: tr("Включить защиту не удалось", "Could not turn protection on")
            case .off: tr("Выключить защиту полностью не удалось", "Could not fully turn protection off")
            case .use: tr("Сменить сервер не удалось", "Could not change the server")
            case .proxyOn: tr("Включить прокси не удалось", "Could not turn the proxy on")
            case .proxyOff: tr("Выключить прокси не удалось", "Could not turn the proxy off")
            case .addServer: tr("Добавить VPN не удалось", "Could not add the VPN")
            case .removeServer: tr("Удалить VPN не удалось", "Could not delete the VPN")
            case .profiles: tr("Не удалось настроить профили", "Could not configure accounts")
            default: tr("Команда не выполнена", "The command failed")
            }
        case .io(let text): tr("Ошибка связи с мостом: \(text)", "Bridge connection error: \(text)")
        }
    }

    public var hint: String? {
        switch self {
        case .guardNotInstalled, .rejected(.guardMissing):
            tr("Что для этого нужно, написано в «Настройки» > «Помощь».", "Settings > Help explains what you need.")
        case .bridgeNotInstalled:
            tr("Без моста приложение не видит состояние. Проверить вручную: sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' status",
               "Without the bridge the app cannot see the state. Check by hand: sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' status")
        case .accessDenied:
            tr("Управлять защитой могут только администраторы этого Mac.",
               "Only administrators of this Mac can control the protection.")
        case .untrustedBridge:
            tr("Ничего не отправлено. Это может быть подмена: проверь, кто создал \(BridgeProtocol.socketPath).",
               "Nothing was sent. This may be an impostor: check who created \(BridgeProtocol.socketPath).")
        case .rejected(.badRequest):
            tr("Скорее всего, мост старее приложения. Как обновить: «Настройки» > «Помощь».",
               "The bridge is probably older than the app. How to update it: Settings > Help.")
        case .versionMismatch: tr("Обнови приложение и мост вместе.", "Update the app and the bridge together.")
        case .rejected(.rightMissing):
            tr("Для этого действия мосту нужно отдельное право. Поставь мост заново через «Настройки» > «Помощь».",
               "The bridge needs a separate right for this action. Reinstall the bridge using Settings > Help.")
        case .rejected(.guardUnsafe):
            tr("Мост отказался запускать такой файл от root. Переустанови vpn-guard.",
               "The bridge refused to run such a file as root. Reinstall vpn-guard.")
        case .rejected(.busy): tr("Подожди и повтори.", "Wait and try again.")
        case .rejected(.timedOut), .rejected(.cancelled):
            tr("Команда могла выполниться частично. Проверь состояние.",
               "The command may have been partly carried out. Check the state.")
        case .rejected(.stillRunning):
            tr("Результат пока неизвестен. Она закончит сама, повторять её не нужно. Состояние появится после этого.",
               "The result is not known yet. It will finish by itself, do not repeat it. The state will appear after that.")
        case .rejected(.stateChanged):
            tr("Ничего не изменено. Посмотри на новое состояние и, если нужно, повтори.",
               "Nothing was changed. Look at the new state and repeat if needed.")
        case .rejected(.unconfirmed):
            tr("Не считай защиту включённой или выключенной, пока это не покажет состояние.",
               "Do not assume protection is on or off until the state shows it.")
        case .rejected(.helperStuck):
            tr("Он ещё может менять сеть. Мост не примет новые команды, пока процесс не завершится. Если это надолго, перезагрузи Mac.",
               "It may still change the network. The bridge accepts no new commands until the process quits. If this takes long, restart the Mac.")
        case .rejected(.authorizationExpired):
            tr("Ничего не изменено. Повтори и введи пароль сразу.",
               "Nothing was changed. Try again and enter the password right away.")
        case .commandFailed(.profiles, let output) where output.contains("vpn-guard.sh status"):
            tr("Защита старее приложения. Обнови её по инструкции в «Настройки» > «Помощь».",
               "The protection is older than the app. Update it using the instructions in Settings > Help.")
        case .commandFailed(_, let output):
            if output.contains("не добавлен -:") {
                // Прежняя защита не умеет принимать файлы от приложения и искала файл с именем «-».
                tr("Защита старее приложения. Как обновить: «Настройки» > «Помощь». Исходный файл не удаляй.",
                   "The protection is older than the app. How to update it: Settings > Help. Keep the original file.")
            } else {
                // Причина важнее последней строки: за ней может идти общий совет.
                Self.reason(in: output).map { ScriptText.show(String($0)) }
            }
        default: nil
        }
    }

    private static func reason(in output: String) -> Substring? {
        let lines = output.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        return lines.last { $0.hasPrefix("ОШИБКА") || $0.hasPrefix("КРИТИЧНО") } ?? lines.last
    }
}
