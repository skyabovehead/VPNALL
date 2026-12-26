import Darwin
import GuardCore
import SwiftUI

/// Что человек выбрал на вкладке, но ещё не применил. Пока ничего не выбрано, вкладка показывает то, что есть.
@MainActor
final class ProfileDraft: ObservableObject {
    enum Kind: CaseIterable { case one, second, all }
    @Published var kind: Kind?
    @Published var name: String?

    init(_ kind: Kind? = nil, name: String? = nil) { (self.kind, self.name) = (kind, name) }

    func reset() { (kind, name) = (nil, nil) }

    /// Единственный другой профиль подставляется сам: его имя видно в строке и ещё раз в вопросе.
    func name(_ status: GuardStatus, _ others: [String]) -> String? {
        if let name { return name }
        if let second = status.secondUser, others.contains(second) { return second }
        return others.count == 1 ? others[0] : nil
    }

    func mode(_ status: GuardStatus, _ others: [String]) -> ProfileMode? {
        switch kind ?? status.profileMode?.kind {
        case .one: .one
        case .second: name(status, others).map(ProfileMode.second)
        case .all: .all
        case nil: nil
        }
    }
}

extension ProfileMode {
    var kind: ProfileDraft.Kind {
        switch self {
        case .one: .one
        case .second: .second
        case .all: .all
        }
    }
}

/// Вкладка «Профили»: кому на этом Mac доступен интернет и какой.
struct ProfilesView: View {
    @ObservedObject var model: GuardModel
    let users: [String]
    @StateObject private var draft: ProfileDraft

    init(model: GuardModel, users: [String], draft: @autoclosure @escaping () -> ProfileDraft = ProfileDraft()) {
        self.model = model
        self.users = users
        _draft = StateObject(wrappedValue: draft())
    }

    nonisolated static let script = "sudo bash '/Library/Application Support/vpn-guard/vpn-guard.sh'"
    nonisolated static let switchingOff = "sudo defaults write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool false"

    private var ui: GuardUIState { model.ui }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if ui.running == .profiles { StateCard(ui: ui) }
                    if let error = ui.actionError { ErrorView(error: error, dismiss: model.dismissError) }
                    if let status = ui.status { content(status) } else if ui.running != .profiles {
                        Text(tr("Данных пока нет.", "No data yet.")).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // В маленьком окне вопрос может оказаться за нижним краем.
            .onChange(of: ui.confirming == .profiles, initial: true) { if ui.confirming == .profiles { scroll.scrollTo("question", anchor: .bottom) } }
            // Применённое больше не черновик.
            .onChange(of: ui.status?.profileMode) { draft.reset() }
        }
    }

    @ViewBuilder private func content(_ status: GuardStatus) -> some View {
        let main = status.guardedUser ?? tr("профиль с VPN", "the VPN account")
        let others = users.filter { $0 != status.guardedUser }
        // Пока меняются сами профили, об этом говорит карточка сверху.
        if ui.running != .profiles {
            Text(tr("Сейчас", "Now")).settingsHeading()
            if ui.isAccessKnown { now(status, main) } else { StateCard(ui: ui) }
        }
        // При выключенной защите интернет есть у всех, и эти советы были бы неправдой.
        if status.profileRestartRequired, !status.fastSwitching, !status.switchedOff {
            ProxyNotice(text: tr("Перезагрузи Mac: быстрое переключение пользователей выключено, но открытые сеансы об этом ещё не знают.",
                                 "Restart the Mac: fast user switching is off, but the open sessions do not know it yet."))
        }
        if status.fastSwitching, !status.switchedOff {
            VStack(alignment: .leading, spacing: 8) {
                ProxyNotice(text: tr("Включено быстрое переключение пользователей, поэтому во втором профиле интернета не будет. Выполни один раз в Терминале и перезагрузи Mac:",
                                     "Fast user switching is on, so the second account will have no internet. Run this once in Terminal and restart the Mac:"))
                CommandView(command: Self.switchingOff)
            }
        }
        if status.profilesUnfinished {
            ProxyNotice(text: !ui.canChangeProfiles || status.blockRemains
                ? tr("Прошлая смена не закончилась. Сначала включи или выключи защиту на панели, потом примени вариант ещё раз.",
                     "The last change did not finish. First turn the protection on or off on the panel, then apply the option again.")
                : status.switchedOff
                ? tr("Прошлая смена не закончилась. Выбери вариант и примени его ещё раз до включения защиты.",
                     "The last change did not finish. Choose an option and apply it again before you turn the protection on.")
                : status.mode == .closed
                ? tr("Выбери вариант и примени его ещё раз: интернет вернётся.", "Choose an option and apply it again to get the internet back.")
                : tr("Выбери вариант и примени его ещё раз.", "Choose an option and apply it again."))
        }
        if status.secondUserMissing {
            ProxyNotice(text: tr("Не нахожу профиль \(status.secondUser ?? "") на этом Mac. Если ты его удалил, выбери другой вариант.",
                                 "Account \(status.secondUser ?? "") cannot be found on this Mac. If you deleted it, choose another option."))
        }
        if status.profileMode != nil {
            Text(tr("Кому доступен интернет", "Who has internet")).settingsHeading().padding(.top, 6)
            choice(status, main, others)
            if ui.confirming == .profiles {
                ConfirmationView(ui: ui, command: .profiles, cancel: model.cancel) { Task { await model.perform(.profiles) } }
                    .padding(Card.inset).settingsCard().id("question")
            } else { buttons(status, others) }
        } else {
            ProxyNotice(text: status.guardedUser == nil
                ? tr("Защита не прочитала настройки профилей. Что делать: вкладка «Помощь».", "The protection could not read the account settings. See the Help tab.")
                : tr("Чтобы выбирать, кому доступен интернет, обнови защиту и мост: вкладка «Помощь».",
                     "To choose who has internet, update the protection and the bridge: see the Help tab."))
        }
        if case .second(let second) = status.profileMode, !status.secondUserMissing, !status.switchedOff, ui.confirming != .profiles, draft.kind ?? .second == .second { steps(from: main, to: second) }
    }

    private func now(_ status: GuardStatus, _ main: String) -> some View {
        let here = status.consoleUser.map { tr("Сейчас открыт \($0).", "\($0) is open now.") } ?? ""
        let (symbol, ink, title, text): (String, Color, String, String) = if status.switchedOff {
            ("shield.slash", StatusInk.orange, tr("Защита выключена", "Protection is off"), tr("Обычный интернет во всех профилях, без VPN.", "All accounts have normal internet, without the VPN."))
        } else if status.profilesUnfinished {
            ("exclamationmark.triangle", StatusInk.orange, tr("Смена профилей не закончена", "The account change did not finish"),
             status.mode == .closed ? tr("Интернет закрыт.", "The internet is blocked.") : "")
        } else if status.guardedUser == nil {
            ("questionmark.circle", .secondary, tr("Настройки профилей неизвестны", "Account settings are unknown"), "")
        } else if status.secondUserMissing {
            ("lock.shield", StatusInk.green, tr("Интернет только в \(main), через VPN", "Only \(main) has internet, through the VPN"), "")
        } else {
            switch status.profileMode {
            case .second(let name):
                ("person.2", StatusInk.green, tr("\(main) через VPN, \(name) напрямую", "\(main) uses the VPN, \(name) connects directly"),
                 tr("Обычный интернет в \(name) появляется, когда сеанс \(main) завершён.", "Normal internet in \(name) is available once \(main) is logged out."))
            case .all:
                ("lock.shield", StatusInk.green, tr("Все профили через VPN", "All accounts use the VPN"), tr("Без VPN интернета нет ни в одном профиле.", "Without the VPN no account has internet."))
            default:
                ("lock.shield", StatusInk.green, tr("Интернет только в \(main), через VPN", "Only \(main) has internet, through the VPN"),
                 tr("В остальных профилях интернет закрыт.", "Other accounts have no internet."))
            }
        }
        return HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(ink).frame(width: Card.iconWidth).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text([here, text].filter { !$0.isEmpty }.joined(separator: " ")).font(.callout).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .settingsRow()
        .settingsCard()
        .accessibilityElement(children: .combine)
    }

    private func choice(_ status: GuardStatus, _ main: String, _ others: [String]) -> some View {
        let selected = draft.kind ?? status.profileMode?.kind
        return VStack(spacing: 0) {
            option(.one, selected, tr("Только \(main)", "Only \(main)"),
                   tr("Интернет есть только в \(main), через VPN. В других профилях его нет.", "Only \(main) has internet, through the VPN. Other accounts have none."))
            Divider().padding(.leading, Card.textInset)
            VStack(alignment: .leading, spacing: 0) {
                option(.second, selected, tr("\(main) через VPN, другой профиль напрямую", "\(main) uses the VPN, another account connects directly"),
                       tr("Например, рабочий и домашний. Сайты в другом профиле увидят твой настоящий адрес.",
                          "For example, work and home. Sites in the other account see your real address."))
                if selected == .second { secondPicker(status, others) }
            }
            Divider().padding(.leading, Card.textInset)
            option(.all, selected, tr("Все профили через VPN", "All accounts use the VPN"),
                   tr("Если VPN отключится, интернета не будет ни в одном. Прокси приложения не работает.", "If the VPN drops, no account has internet. The app proxy does not work."))
        }
        .settingsCard()
        .disabled(!ui.canChangeProfiles || ui.confirming != nil)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tr("Кому доступен интернет", "Who has internet"))
    }

    private func option(_ kind: ProfileDraft.Kind, _ selected: ProfileDraft.Kind?, _ title: String, _ text: String) -> some View {
        Button { draft.kind = kind } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: kind == selected ? "largecircle.fill.circle" : "circle").font(.system(size: 17))
                    .foregroundStyle(kind == selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.secondary))
                    .frame(width: Card.iconWidth).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.medium))
                    Text(text).font(.callout).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .settingsRow()
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(kind == selected ? .isSelected : [])
    }

    @ViewBuilder private func secondPicker(_ status: GuardStatus, _ others: [String]) -> some View {
        Group {
            if others.isEmpty {
                Text(tr("Других профилей на этом Mac нет. Создай его в «Системные настройки» > «Пользователи и группы» и открой это окно снова.",
                        "This Mac has no other accounts. Create one in System Settings > Users & Groups, then open this window again."))
                    .font(.callout).foregroundStyle(StatusInk.orange).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack {
                    Text(tr("Профиль с обычным интернетом", "Account with normal internet"))
                    Spacer()
                    Picker(tr("Профиль с обычным интернетом", "Account with normal internet"),
                           selection: Binding(get: { draft.name(status, others) }, set: { draft.name = $0; draft.kind = .second })) {
                        if draft.name(status, others) == nil { Text(tr("Выбери", "Choose")).tag(String?.none) }
                        ForEach(others, id: \.self) { Text($0).tag(String?.some($0)) }
                    }
                    .labelsHidden().fixedSize()
                }
            }
        }
        .padding(.leading, Card.textInset).padding(.trailing, Card.inset).padding(.bottom, 11)
    }

    @ViewBuilder private func buttons(_ status: GuardStatus, _ others: [String]) -> some View {
        let mode = draft.mode(status, others)
        let isChanged = draft.kind != nil && draft.kind != status.profileMode?.kind || mode != nil && mode != status.profileMode
        if ui.running == nil, isChanged || status.profilesUnfinished {
            HStack(spacing: 8) {
                Text(tr("Ещё не применено", "Not applied yet")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                if isChanged { Button(tr("Отмена", "Cancel"), action: draft.reset).keyboardShortcut(.cancelAction) }
                Button(tr("Применить…", "Apply…")) { if let mode { model.ask(profiles: mode) } }
                    .buttonStyle(.borderedProminent).disabled(mode == nil || !ui.canChangeProfiles)
            }
            .controlSize(.large)
        }
    }

    private func steps(from main: String, to second: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(tr("Как перейти в \(second)", "How to switch to \(second)")).settingsHeading().padding(.top, 6)
            step(1, tr("Меню Apple в левом верхнем углу > «Завершить сеанс \(main)». Не «Заблокировать экран», не смена пользователя и не переход по Touch ID: \(main) должен закрыться полностью.",
                       "Apple menu in the top left corner > Log Out \(main). Not Lock Screen, not switching users and not Touch ID: \(main) has to close completely."))
            step(2, tr("Войди в \(second). Обычный интернет появится, обычно меньше чем через минуту.", "Log in to \(second). Normal internet appears, usually in under a minute."))
            step(3, tr("Чтобы вернуться, заверши сеанс \(second) и войди в \(main). VPN включится сам.",
                       "To go back, log out of \(second) and log in to \(main). The VPN turns on by itself."))
            Text(tr("Интернета в \(second) всё нет? Перезагрузи Mac и сразу войди в \(second).",
                    "Still no internet in \(second)? Restart the Mac and log in to \(second) first."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func step(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).").monospacedDigit().foregroundStyle(.secondary)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Профили людей на этом Mac, короткие имена.
public enum LocalUsers {
    public static func names() -> [String] {
        var names: Set<String> = []
        setpwent()
        defer { endpwent() }
        while let entry = getpwent()?.pointee {
            let name = String(cString: entry.pw_name)
            // До 500 идут служебные. Имя войдёт в команду, поэтому непривычное не показываем.
            if (501..<UInt32(Int32.max)).contains(entry.pw_uid), !name.hasPrefix("_"), GuardStatus.isUser(name) { names.insert(name) }
        }
        return names.sorted()
    }
}
