import AppKit
import GuardCore
import SwiftUI

/// Панель под значком в строке меню. Сверху вниз: что сейчас, через какую страну, что требует внимания, что можно сделать.
public struct ControlPanel: View {
    @ObservedObject private var model: GuardModel
    @ObservedObject private var proxy: ProxyModel
    private let speed: SpeedModel
    private let openSettings: () -> Void
    private let openServers: () -> Void
    private let openProxies: () -> Void
    private let openSpeed: () -> Void
    private let openProfiles: () -> Void
    private let openHelp: () -> Void
    private let quit: () -> Void

    public init(model: GuardModel, proxy: ProxyModel, speed: SpeedModel, openSettings: @escaping () -> Void, openServers: @escaping () -> Void = {},
                openProxies: @escaping () -> Void = {}, openSpeed: @escaping () -> Void = {}, openProfiles: @escaping () -> Void = {}, openHelp: @escaping () -> Void = {}, quit: @escaping () -> Void) {
        self.model = model
        self.proxy = proxy
        self.speed = speed
        self.openSettings = openSettings
        self.openServers = openServers
        self.openProxies = openProxies
        self.openSpeed = openSpeed
        self.openProfiles = openProfiles
        self.openHelp = openHelp
        self.quit = quit
    }

    private var ui: GuardUIState { model.ui }

    public var body: some View {
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 12) {
                // Вопрос выше прежней кнопки включения или выключения, вне места повторного щелчка.
                if let command = ui.confirming {
                    ConfirmationView(ui: ui, command: command, cancel: model.cancel) { Task { await model.perform(command) } }
                        .padding(Card.inset)
                        .settingsCard()
                }
                StateCard(ui: ui, inPanel: true)
                if let error = ui.actionError { ErrorView(error: error, dismiss: model.dismissError) }
                if ui.confirming == nil {
                    connection
                    let notes = ui.notes
                    if !notes.isEmpty { NotesView(notes: notes) }
                    actions(hasNotes: !notes.isEmpty)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            // Резерв под строку скорости, две кнопки и строку пробного срока, чтобы при опросе не сдвигался низ панели.
            // Для длинных предупреждений панель может вырасти.
            .frame(minHeight: 347, alignment: ui.shownServer == nil && ui.confirming == nil ? .center : .top)
            Divider()
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
        .frame(width: 356)
        // Карточки с прежними данными SwiftUI не перерисовал бы, и они остались бы на старом языке.
        .id(model.language)
    }

    @ViewBuilder private var connection: some View {
        let showProxy = proxy.isAvailable && (ui.status != nil || proxy.current != nil)
        if ui.shownServer != nil || showProxy {
            VStack(spacing: 0) {
                ServerCard(ui: ui, choose: { model.ask(.use, server: $0) }, add: openServers)
                if showProxy {
                    if ui.shownServer != nil { Divider().padding(.leading, Card.textInset) }
                    ProxyCard(proxy: proxy, open: openProxies)
                }
                if ui.status?.mode == .tunnel, ui.indicator == .closed {
                    Divider().padding(.leading, Card.textInset)
                    SpeedCard(speed: speed, hasProxy: proxy.isConnected, open: openSpeed)
                }
            }
            .settingsCard()
        }
    }

    /// Только то, что сейчас можно сделать: неактивная кнопка лишь отвлекала бы.
    @ViewBuilder private func actions(hasNotes: Bool) -> some View {
        if ui.canTurnOn || ui.canTurnOff || ui.helpTopic != nil || ui.needsProfiles {
            VStack(spacing: 8) {
                if ui.needsProfiles {
                    Button(action: openProfiles) { Text(tr("Выбрать вариант профилей…", "Choose an account option…")).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                }
                if ui.canTurnOn, !ui.needsProfiles {
                    Button { model.ask(.on) } label: { Text(ui.canKeep ? tr("Оставить защиту…", "Keep the protection…") : tr("Включить защиту…", "Turn protection on…")).frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                }
                if ui.helpTopic != nil {
                    Button(action: openHelp) { Text(tr("Что делать?", "What can I do?")).frame(maxWidth: .infinity) }
                }
                if ui.canTurnOff {
                    Button { model.ask(.off) } label: { Text(tr("Выключить защиту…", "Turn protection off…")).frame(maxWidth: .infinity) }
                }
            }
            .controlSize(.large)
            .frame(minHeight: !hasNotes && ui.shownServer != nil ? 74 : nil)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(action: openSettings) {
                Label(tr("Настройки", "Settings"), systemImage: "gearshape")
            }
            .buttonStyle(.plain)
            .help(tr("Открыть настройки (⌘,)", "Open Settings (⌘,)"))
            Spacer()
            if let freshness = ui.freshness {
                HStack(spacing: 4) {
                    if ui.isStale { Image(systemName: "exclamationmark.triangle").accessibilityHidden(true) }
                    Text(freshness).monospacedDigit()
                }
                .font(.callout).foregroundStyle(ui.isStale ? AnyShapeStyle(StatusInk.orange) : AnyShapeStyle(.secondary))
                .accessibilityElement(children: .combine)
            }
            Menu {
                // Действия у пункта нет вовсе: команды паузы нет ни в приложении, ни в мосте.
                Section(GuardUIState.pauseUnavailable) { Button(tr("Пауза на 10 минут", "Pause for 10 minutes")) {}.disabled(true) }
                Section { Button(tr("Помощь", "Help"), action: openHelp) }
                Section { Button(tr("Закрыть приложение", "Quit VPNALL"), action: quit) }
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 16)).frame(width: 24, height: 24).contentShape(.rect) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .disabled(ui.running != nil)
                .accessibilityLabel(tr("Ещё", "More"))
                .help(tr("Закрытие приложения не меняет защиту", "Quitting the app does not change the protection"))
        }
        .frame(minHeight: 24)
    }
}

/// Главное: что сейчас с интернетом.
struct StateCard: View {
    let ui: GuardUIState

    var inPanel = false

    private var ink: Color {
        switch ui.look {
        case .vpn: StatusInk.green
        case .open: StatusInk.orange
        case .failed: StatusInk.red
        case .blocked: .blue
        case .unknown: .secondary
        case .working: .accentColor
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if ui.look == .working {
                    ProgressView().controlSize(.regular)
                } else {
                    Image(systemName: ui.look.symbolName)
                        .font(.system(size: 30, weight: .medium))
                        .foregroundStyle(ink)
                }
            }
            .frame(width: Card.iconWidth, height: 36)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(ui.title).font(.title2.weight(.semibold))
                Text(ui.subtitle).font(.callout).foregroundStyle(.primary.opacity(0.8)).monospacedDigit()
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .frame(minHeight: inPanel ? 56 : 40)
        .padding(.horizontal, Card.inset).padding(.vertical, 12)
        .background(ui.look.color.opacity(0.11), in: .rect(cornerRadius: Card.radius))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Вместо @State: в новых SDK это макрос, а без Xcode, на одних Command Line Tools, он не собирается.
@MainActor final class Hover: ObservableObject { @Published var isOn = false }

/// Страна VPN. Если есть из чего выбирать, вся карточка - меню.
struct ServerCard: View {
    let ui: GuardUIState
    let choose: (ServerName) -> Void
    let add: () -> Void
    @StateObject private var hover = Hover()

    var body: some View {
        if let server = ui.shownServer {
            if ui.switchableServers.isEmpty {
                card(server, canChange: false).opacity(ui.isChecking ? 0.7 : 1)
            } else {
                Menu {
                    // Picker, а не кнопки: нынешняя страна видна в том же списке с галочкой.
                    Picker(tr("Страна VPN", "VPN country"), selection: Binding(get: { server }, set: { if $0 != server { choose($0) } })) {
                        ForEach(ServerName.labels(ui.allServers), id: \.server) { Text($0.label).tag($0.server) }
                    }
                    .pickerStyle(.inline)
                    Divider()
                    Button(tr("Добавить VPN…", "Add VPN…"), action: add)
                } label: { card(server, canChange: true) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .onHover { hover.isOn = $0 }
                    .accessibilityLabel(tr("Страна VPN: \(server.place), \(server.code). Сменить", "VPN country: \(server.place), \(server.code). Change"))
            }
        }
    }

    private func card(_ server: ServerName, canChange: Bool) -> some View {
        HStack(spacing: 12) {
            Text(server.flag).font(.system(size: 27)).frame(width: Card.iconWidth).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.place).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                Text(tr("Сервер \(server.code)", "Server \(server.code)")).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if canChange { Image(systemName: "chevron.up.chevron.down").font(.callout.weight(.medium)).foregroundStyle(.secondary) }
        }
        .settingsRow()
        .background(.primary.opacity(hover.isOn && canChange ? 0.07 : 0), in: .rect(cornerRadius: Card.radius))
        .contentShape(.rect(cornerRadius: Card.radius))
        .accessibilityElement(children: .combine)
    }
}

/// То, что требует внимания. Когда всё в порядке, здесь пусто.
struct NotesView: View {
    let notes: [GuardNote]

    var body: some View {
        // Несколько длинных предупреждений не должны вытеснять кнопки за край экрана.
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows.frame(maxWidth: .infinity, alignment: .leading) }
                .frame(height: 180)
                .scrollIndicators(.visible)
        }
        .frame(maxHeight: 180)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: note.symbol).foregroundStyle(note.color).frame(width: 16).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 6) {
                        // Неразрывный дефис: «Wi-Fi» не должно рваться на две строки.
                        Text(note.text.replacingOccurrences(of: "Wi-Fi", with: "Wi\u{2011}Fi")
                            .replacingOccurrences(of: " > ", with: "\u{00A0}›\u{00A0}"))
                            .textSelection(.enabled)
                        if let command = note.command { CommandView(command: command) }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(note.kind == .hint ? .secondary : .primary)
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 4)
    }
}

struct CommandView: View {
    let command: String
    var body: some View {
        HStack(spacing: 6) {
            Text(command).font(.system(size: 11, design: .monospaced)).fixedSize(horizontal: false, vertical: true).foregroundStyle(.primary).textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            } label: { Image(systemName: "doc.on.doc").frame(width: 22, height: 22).contentShape(.rect) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(tr("Скопировать команду", "Copy command"))
                .accessibilityLabel(tr("Скопировать команду", "Copy command")).accessibilityHint(command)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 7))
    }
}

/// Вопрос перед действием. Занимает место кнопок, чтобы случайный второй щелчок ничего не подтвердил.
struct ConfirmationView: View {
    let ui: GuardUIState
    let command: GuardCommand
    let cancel: () -> Void
    let perform: () -> Void

    private var question: (title: String, text: String, button: String) {
        switch command {
        case .off:
            (tr("Выключить защиту?", "Turn protection off?"),
             tr("Интернет сразу откроется всем профилям, мимо VPN. Сама защита не вернётся, даже после перезагрузки.",
                "All accounts get direct internet at once, bypassing the VPN. Protection will not come back by itself, even after a restart."),
             tr("Выключить", "Turn off"))
        case .use where ui.chosen == ui.status?.server:
            (tr("Применить новый файл?", "Apply the new file?"), ui.status?.switchedOff == true
             ? tr("Защита выключена, новый файл заработает после включения.", "Protection is off, the new file will be used once you turn it on.")
             : tr("VPN подключится заново. Интернет пропадёт, обычно меньше чем на минуту. Защита не снимается.",
                "The VPN reconnects. The internet drops, usually for less than a minute. Protection stays on."),
             tr("Применить", "Apply"))
        case .use:
            (tr("Сменить страну?", "Change country?"), ui.status?.switchedOff == true
                ? tr("Защита выключена, новая страна заработает после включения.",
                     "Protection is off, the new country will be used once you turn it on.")
                : tr("Интернет пропадёт, обычно меньше чем на минуту. Защита не снимается.",
                     "The internet drops, usually for less than a minute. Protection stays on."),
             tr("Сменить", "Change"))
        case .profiles: profiles
        case .on where ui.canKeep:
            (tr("Оставить защиту насовсем?", "Keep the protection for good?"), ui.isTrialOver
                ? tr("Интернет вернётся через VPN, обычно за несколько секунд. Снять защиту можно будет в любой момент.",
                     "The internet returns through the VPN, usually in a few seconds. You can turn the protection off at any time.")
                : tr("Пробный срок больше не закроет интернет. Снять защиту можно будет в любой момент.",
                     "The trial limit will no longer block the internet. You can turn the protection off at any time."),
             tr("Оставить", "Keep"))
        default:
            (tr("Включить защиту?", "Turn protection on?"),
             tr("Интернет пропадёт, текущие соединения оборвутся. Служба вернёт его, когда проверит защиту.",
                "The internet drops and current connections break. The service brings it back once the protection is checked."),
             tr("Включить", "Turn on"))
        }
    }

    private var profiles: (title: String, text: String, button: String) {
        let main = ui.status?.guardedUser ?? "", old = ui.status?.secondUser.flatMap { $0.isEmpty ? nil : $0 }
        let (title, text) = switch ui.chosenProfiles {
        case .second(let name):
            (tr("Дать \(name) обычный интернет?", "Give \(name) normal internet?"),
             tr("В \(name) сайты увидят твой настоящий адрес, без VPN. В \(main) VPN останется. Быстрое переключение пользователей выключится.",
                "In \(name), sites will see your real address, without the VPN. \(main) keeps the VPN. Fast user switching will be turned off.")
                + (old == nil || old == name ? "" : tr(" \(old!) останется без интернета.", " \(old!) will have no internet.")))
        case .all:
            (tr("Пустить все профили через VPN?", "Use the VPN for all accounts?"),
             tr("Если VPN отключится, интернета не будет ни в одном профиле. Прокси приложения в этом варианте не работает.",
                "If the VPN drops, no account has internet. The app proxy does not work in this mode."))
        default:
            (tr("Оставить интернет только в \(main)?", "Keep internet only in \(main)?"),
             tr("В остальных профилях интернета не будет.", "Other accounts will have no internet."))
        }
        let end = ui.status?.switchedOff == true
            ? tr(" Защита сейчас выключена, вариант заработает после включения.", " Protection is off now, this takes effect once you turn it on.")
            : tr(" Интернет пропадёт, обычно меньше чем на минуту.", " The internet drops, usually for less than a minute.")
        return (title, text + end, tr("Применить", "Apply"))
    }

    /// Return не должен ни выключить защиту, ни открыть кому-то прямой интернет: только осознанный щелчок.
    private var weakens: Bool { if command == .off { true } else if command == .profiles, case .second = ui.chosenProfiles { true } else { false } }

    var body: some View {
        let question = question, color: Color = command == .off ? .red : .accentColor
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                if weakens {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(command == .off ? StatusInk.red : StatusInk.orange).accessibilityHidden(true)
                }
                Text(question.title).settingsHeading()
            }
            if command == .use, let from = ui.status?.server, let to = ui.chosen, from != to { route(from, to) }
            Text(question.text).font(.body).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(action: cancel) { Text(tr("Отмена", "Cancel")).frame(maxWidth: .infinity) }.keyboardShortcut(.cancelAction)
                let confirm = Button(action: perform) { Text(question.button).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(color)
                if weakens { confirm.keyboardShortcut(nil) } else { confirm.keyboardShortcut(.defaultAction) }
            }
            .frame(maxWidth: 310)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .controlSize(.large)
            .padding(.top, 2)
        }
    }

    private func route(_ from: ServerName, _ to: ServerName) -> some View {
        // Два сервера могут быть в одной стране. В этом случае важны их коды.
        let samePlace = from.place == to.place
        let origin = samePlace ? from.code : from.place, destination = samePlace ? to.code : to.place
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text("\(from.flag) \(origin)").foregroundStyle(.secondary)
                Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Text("\(to.flag) \(destination)").fontWeight(.medium)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                Text("\(from.flag) \(origin)").foregroundStyle(.secondary)
                Text("→ \(to.flag) \(destination)").fontWeight(.medium)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("Было: \(origin). Станет: \(destination).", "From \(origin) to \(destination)."))
    }
}

struct ErrorView: View {
    let error: GuardError
    var dismiss: (() -> Void)?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(StatusInk.red).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(error.message).font(.callout.weight(.semibold))
                if let hint = error.hint { Text(hint).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 22, height: 22).contentShape(.rect) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(tr("Скрыть ошибку", "Dismiss error"))
            }
        }
        .padding(12)
        .background(.red.opacity(0.1), in: .rect(cornerRadius: Card.radius))
    }
}
