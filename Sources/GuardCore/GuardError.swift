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
        case .guardNotInstalled: "vpn-guard не установлен"
        case .bridgeNotInstalled: "Мост к службе не установлен или не запущен"
        case .accessDenied: "Нет доступа к мосту"
        case .untrustedBridge: "На адресе моста отвечает не root"
        case .timedOut: "Мост не ответил вовремя"
        case .malformedResponse: "Непонятный ответ моста"
        case .versionMismatch(let version): "Мост другой версии: \(version), нужна \(BridgeProtocol.version)"
        case .rejected(let failure):
            switch failure {
            case .badRequest: "Мост не принял запрос"
            case .notAuthorized: "Действие не подтверждено паролем администратора"
            case .rightMissing: "Право на отключение защиты не настроено"
            case .busy: "Мост выполняет другое действие"
            case .guardMissing: "Мост не нашёл vpn-guard"
            case .guardUnsafe: "Файл vpn-guard может менять не только root"
            case .timedOut: "vpn-guard не закончил работу вовремя"
            case .internalError: "Внутренняя ошибка моста"
            case .cancelled: "Команда прервана"
            case .unconfirmed: "Результат команды не подтверждён"
            case .helperStuck: "Процесс vpn-guard не завершился"
            case .authorizationExpired: "Пароль введён слишком поздно"
            case .stillRunning: "Команда ещё выполняется"
            case .stateChanged: "Состояние изменилось, пока вводился пароль"
            }
        case .commandFailed(let command, _):
            switch command {
            case .on: "Включить защиту не удалось"
            case .off: "Выключить защиту полностью не удалось"
            case .use: "Сменить сервер не удалось"
            case .proxyOn: "Включить прокси не удалось"
            case .proxyOff: "Выключить прокси не удалось"
            default: "Команда не выполнена"
            }
        case .io(let text): "Ошибка связи с мостом: \(text)"
        }
    }

    public var hint: String? {
        switch self {
        case .guardNotInstalled, .rejected(.guardMissing):
            "Для реальных действий требуется установка vpn-guard и моста. Пока доступен демо-режим."
        case .bridgeNotInstalled:
            "Без моста приложение не видит состояние. Проверить вручную: sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh' status"
        case .accessDenied: "Управлять защитой могут только администраторы этого Mac."
        case .untrustedBridge: "Ничего не отправлено. Это может быть подмена: проверь, кто создал \(BridgeProtocol.socketPath)."
        case .versionMismatch: "Обнови приложение и мост вместе."
        case .rejected(.rightMissing): "Без отдельного права мост не выключает защиту. Настройка описана в README."
        case .rejected(.guardUnsafe): "Мост отказался запускать такой файл от root. Переустанови vpn-guard."
        case .rejected(.busy): "Подожди и повтори."
        case .rejected(.timedOut), .rejected(.cancelled): "Команда могла выполниться частично. Проверь состояние."
        case .rejected(.stillRunning): "Результат пока неизвестен. Она закончит сама, повторять её не нужно. Состояние появится после этого."
        case .rejected(.stateChanged): "Защита не выключалась. Посмотри на новое состояние и, если нужно, повтори."
        case .rejected(.unconfirmed): "Не считай защиту включённой или выключенной, пока это не покажет состояние."
        case .rejected(.helperStuck): "Он ещё может менять сеть. Мост не примет новые команды, пока процесс не завершится. Если это надолго, перезагрузи Mac."
        case .rejected(.authorizationExpired): "Ничего не изменено. Повтори и введи пароль сразу."
        case .commandFailed(_, let output):
            output.split(separator: "\n").last { !$0.allSatisfy(\.isWhitespace) }.map(String.init)
        default: nil
        }
    }
}
