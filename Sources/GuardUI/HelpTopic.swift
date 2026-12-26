import Foundation
import GuardCore

/// Помощь внутри приложения: нужнее всего она, когда интернета нет и страницу проекта не открыть.
public enum HelpTopic: CaseIterable, Sendable {
    case install, noInternet, sites, secondAccount, otherAccount, bridge, localNetwork, update, turnOff

    public enum Line: Hashable, Sendable {
        case step(String), command(String), warning(String)
        case page
    }

    static let page = URL(string: "https://github.com/skyabovehead/VPNALL")!
    private static let script = ProfilesView.script

    public var title: String {
        switch self {
        case .install: tr("Как установить защиту", "How to install the protection")
        case .noInternet: tr("Нет интернета", "No internet")
        case .sites: tr("VPN работает, а сайты не открываются", "The VPN is on but websites do not open")
        case .secondAccount: tr("Нет интернета во втором профиле", "No internet in the second account")
        case .otherAccount: tr("Нет интернета в другом профиле", "No internet in another account")
        case .bridge: tr("Состояние неизвестно или мост не отвечает", "State unknown or the bridge does not answer")
        case .localNetwork: tr("Не работает принтер, AirDrop или локальная сеть", "The printer, AirDrop or local network does not work")
        case .update: tr("Как обновить защиту и мост", "How to update the protection and the bridge")
        case .turnOff: tr("Ничего не помогло: вернуть обычный интернет", "Nothing helped: bring normal internet back")
        }
    }

    public var lines: [Line] {
        switch self {
        case .install: [
            .step(tr("Нужны профиль администратора, файл WireGuard от Proton или другого VPN и программы wg и wireguard-go.",
                     "You need an administrator account, a WireGuard file from Proton or another VPN, and the wg and wireguard-go programs.")),
            .step(tr("Защита и мост ставятся командами в Терминале. Они есть на странице проекта и в файле с инструкцией внутри образа VPNALL.",
                     "The protection and the bridge are installed with Terminal commands. They are on the project page and in the instructions file inside the VPNALL disk image.")),
            .page,
        ]
        case .noInternet: [
            .step(tr("Подожди минуту: после сна, входа и смены страны VPN подключается заново.",
                     "Wait a minute: the VPN reconnects after sleep, login and changing country.")),
            .step(tr("Проверь, подключён ли Wi-Fi. Сеть гостиницы или кафе, где нужно войти через страницу, под защитой не заработает: возьми другую, например с телефона.",
                     "Check that Wi-Fi is connected. A hotel or café network with a login page will not work under the protection: use another one, such as your phone.")),
            .step(tr("Выбери на панели другую страну.", "Choose another country on the panel.")),
            .step(tr("Не работает ни одна? У файла VPN мог выйти срок. Скачай новый, можно на телефоне, и добавь его: «Настройки» > «VPN».",
                     "None of them work? The VPN file may have expired. Download a new one, your phone will do, and add it in Settings > VPN.")),
            .step(tr("«Сбой защиты» держится дольше минуты? Перезагрузи Mac.", "Protection failure lasts longer than a minute? Restart the Mac.")),
        ]
        case .sites: [
            .step(tr("Выключи прокси на панели: он мог перестать отвечать.", "Turn the proxy off on the panel: it may have stopped answering.")),
            .step(tr("Выбери другую страну: некоторые сайты не пускают с адресов VPN.", "Choose another country: some websites refuse VPN addresses.")),
            .step(tr("Прокси не выключается из приложения? Выполни в Терминале:", "Cannot turn the proxy off in the app? Run this in Terminal:")),
            .command("\(Self.script) proxy-off"),
        ]
        case .secondAccount: [
            .step(tr("Вернись в профиль с VPN и выбери в меню Apple «Завершить сеанс». Заблокировать экран или сменить пользователя недостаточно.",
                     "Go back to the VPN account and choose Log Out in the Apple menu. Locking the screen or switching users is not enough.")),
            .step(tr("Войди во второй профиль и подожди минуту.", "Log in to the second account and wait a minute.")),
            .step(tr("Не помогло? Перезагрузи Mac и сразу войди во второй профиль.", "No luck? Restart the Mac and log in to the second account first.")),
            .step(tr("Быстрое переключение пользователей должно быть выключено. Выполни один раз в Терминале и перезагрузи Mac:",
                     "Fast user switching has to be off. Run this once in Terminal and restart the Mac:")),
            .command(ProfilesView.switchingOff),
        ]
        case .otherAccount: [
            .step(tr("Под защитой интернет получают только выбранные профили, в остальных он закрыт.",
                     "Under the protection only the chosen accounts get internet, it is blocked in the others.")),
            .step(tr("Открой «Настройки» > «Профили» и выбери: пустить через VPN все профили или дать обычный интернет одному. Нужен профиль администратора.",
                     "Open Settings > Accounts and choose: the VPN for all accounts, or normal internet for one of them. You need an administrator account.")),
            .step(tr("То же в Терминале, все профили через VPN:", "The same in Terminal, the VPN for all accounts:")),
            .command("\(Self.script) profiles all"),
        ]
        case .bridge: [
            .step(tr("Мост связывает приложение со службой. Защита работает и без него, но приложение её не видит.",
                     "The bridge connects the app to the service. The protection works without it, but the app cannot see it.")),
            .step(tr("Написано «Нет доступа к мосту»? Профиль должен быть администратором.", "It says No access to the bridge? The account must be an administrator.")),
            .step(tr("Перезагрузи Mac.", "Restart the Mac.")),
            .step(tr("Проверить защиту без приложения:", "Check the protection without the app:")),
            .command("\(Self.script) status"),
            .step(tr("Мост так и не отвечает? Поставь его заново: это последние две команды в «Как обновить защиту и мост». Если VPNALL ты ещё не обновлял, вместо VPNALL-new в них папка, из которой ты ставил защиту.",
                     "The bridge still does not answer? Install it again with the last two commands in How to update the protection and the bridge. If you have never updated VPNALL, replace VPNALL-new in them with the folder you installed the protection from.")),
        ]
        case .localNetwork: [
            .step(tr("Так и задумано: локальная сеть, сетевые принтеры, AirDrop и IPv6 прошли бы мимо VPN, поэтому они закрыты.",
                     "This is by design: the local network, network printers, AirDrop and IPv6 would bypass the VPN, so they are blocked.")),
            .step(tr("Принтер можно подключить по USB.", "You can connect a printer by USB.")),
        ]
        case .update: [
            .step(tr("Скачай новый образ VPNALL, открой его, закрой VPNALL и замени приложение в «Программах».",
                     "Download the new VPNALL disk image, open it, quit VPNALL and replace the app in Applications.")),
            .step(tr("Выполни в Терминале по очереди. Страны и настройки останутся, интернет ненадолго пропадёт:",
                     "Run these in Terminal one by one. Countries and settings stay, the internet drops for a short while:")),
            .command("rm -rf ~/VPNALL-new && cp -R /Volumes/VPNALL/Защита ~/VPNALL-new && xattr -cr ~/VPNALL-new"),
            .command("sudo bash ~/VPNALL-new/vpn-guard/update.sh --yes"),
            .step(tr("Написано «Обновлено»? Теперь мост. Если там ошибка, мост не трогай и прочитай последние строки: в них сказано, что случилось.",
                     "Does it say «Обновлено» (updated)? Now the bridge. If there is an error, leave the bridge alone and read the last lines: they say what happened.")),
            .command("sudo bash ~/VPNALL-new/bridge/uninstall.sh --yes"),
            .command("sudo bash ~/VPNALL-new/bridge/install.sh --binary ~/VPNALL-new/vpnall-bridge --yes"),
            .page,
        ]
        case .turnOff: [
            .warning(tr("Это снимает защиту: все профили, и рабочий тоже, выйдут в интернет мимо VPN. Сама защита не вернётся, даже после перезагрузки.",
                        "This removes the protection: every account, the VPN one included, goes online bypassing the VPN. It does not come back by itself, even after a restart.")),
            .step(tr("Нажми на панели «Выключить защиту…». Если кнопки нет, выполни в Терминале:", "Click Turn protection off… on the panel. If the button is missing, run this in Terminal:")),
            .command("\(Self.script) off"),
            .step(tr("Wi-Fi остался выключенным?", "Is Wi-Fi still off?")),
            .command("sudo networksetup -setnetworkserviceenabled Wi-Fi on"),
            .step(tr("Вернуть защиту: «Включить защиту…» на панели или", "To bring the protection back: Turn protection on… on the panel, or")),
            .command("\(Self.script) on"),
        ]
        }
    }
}

extension GuardUIState {
    /// Раздел помощи к тому, что сейчас на экране. nil, если делать ничего не нужно или скоро пройдёт само.
    public var helpTopic: HelpTopic? {
        guard running == nil, !isChecking else { return nil }
        if refreshError == .guardNotInstalled { return .install }
        switch indicator {
        case .unknown:
            // Идёт другая команда, например обновление в Терминале: перезагрузка только навредила бы.
            if refreshError == .rejected(.busy) || refreshError == .rejected(.stillRunning) { return nil }
            return .bridge
        case .failed:
            if needsProfiles, status?.otherProblems.isEmpty == true { return nil }
            return status?.blockRemains == true ? .turnOff : .noInternet
        case .open: return nil
        case .closed:
            guard let status, status.mode != .tunnel, !isTrialOver else { return nil }
            if ["запуск", "поднимаю VPN", "жду Wi-Fi"].contains(status.detail) || status.detail.hasPrefix("закрываю фоновые службы ") || status.detail.hasPrefix("проверяю, что ") { return nil }
            if status.consoleUser == status.guardedUser || status.guardedUser == nil || status.profileMode == .all { return .noInternet }
            // Прежняя защита второй профиль не называет.
            return status.secondUser == nil || status.secondUser == status.consoleUser && !status.secondUserMissing ? .secondAccount : .otherAccount
        }
    }
}
