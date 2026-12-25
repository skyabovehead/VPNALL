import AppKit
import GuardCore
import SwiftUI

/// Панель под значком в строке меню. Сверху вниз: что сейчас, через какую страну, что требует внимания, что можно сделать.
public struct ControlPanel: View {
    @ObservedObject private var model: GuardModel
    @ObservedObject private var proxy: ProxyModel
    private let openDetails: () -> Void
    private let quit: () -> Void

    public init(model: GuardModel, proxy: ProxyModel, openDetails: @escaping () -> Void, quit: @escaping () -> Void) {
        self.model = model
        self.proxy = proxy
        self.openDetails = openDetails
        self.quit = quit
    }

    private var ui: GuardUIState { model.ui }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let banner = ui.banner { BannerView(text: banner) }
            StateCard(ui: ui)
            if let error = ui.actionError { ErrorView(error: error, dismiss: model.dismissError) }
            if let command = ui.confirming {
                ConfirmationView(ui: ui, command: command, cancel: model.cancel) { Task { await model.perform(command) } }
            } else if proxy.isEditing, proxy.isAvailable {
                ProxyForm(proxy: proxy)
            } else {
                ServerCard(ui: ui) { model.ask(.use, server: $0) }
                if proxy.isAvailable, ui.status != nil || proxy.saved != nil { ProxyCard(proxy: proxy) }
                NotesView(ui: ui)
                actions
            }
            footer
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .frame(width: 320)
    }

    /// Только то, что сейчас можно сделать: неактивная кнопка лишь отвлекала бы.
    @ViewBuilder private var actions: some View {
        if ui.canTurnOn || ui.canTurnOff {
            VStack(spacing: 8) {
                if ui.canTurnOn {
                    Button { model.ask(.on) } label: { Text("Включить защиту…").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                }
                if ui.canTurnOff {
                    Button { model.ask(.off) } label: { Text("Выключить защиту…").frame(maxWidth: .infinity) }
                }
            }
            .controlSize(.large)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Подробности", action: openDetails).buttonStyle(.link)
            Spacer()
            if let freshness = ui.freshness {
                Text(freshness).font(.caption).foregroundStyle(ui.isStale ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary)).monospacedDigit()
            }
            Menu {
                // Действия у пункта нет вовсе: команды паузы нет ни в приложении, ни в мосте.
                Section(GuardUIState.pauseUnavailable) { Button("Пауза на 10 минут") {}.disabled(true) }
                Section {
                    Button(ui.source == .demo ? "Перейти в рабочий режим" : "Перейти в демо") {
                        let target: GuardSource = ui.source == .demo ? .live : .demo
                        Task { await model.select(target) }
                    }
                    if ui.source == .demo {
                        Menu("Показать в демо") {
                            ForEach(DemoGuardService.Scenario.allCases, id: \.self) { scenario in
                                Button(scenario.title) { Task { await model.select(scenario) } }
                            }
                        }
                    }
                }
                Section { Button("Закрыть приложение", action: quit) }
            } label: { Image(systemName: "ellipsis.circle").font(.system(size: 15)) }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .foregroundStyle(.secondary)
                .disabled(ui.running != nil)
                .accessibilityLabel("Ещё")
                .help("Закрытие приложения не меняет защиту")
        }
        .padding(.top, 2)
    }
}

/// Главное: что сейчас с интернетом.
struct StateCard: View {
    let ui: GuardUIState

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle().fill(ui.look.color.gradient)
                if ui.look == .working { ProgressView().controlSize(.small).tint(.white).environment(\.colorScheme, .dark) }
                else { Image(systemName: ui.look.symbolName).font(.system(size: 19, weight: .semibold)).foregroundStyle(.white) }
            }
            .frame(width: 42, height: 42)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(ui.title).font(.title3.weight(.semibold))
                Text(ui.subtitle).font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(ui.look.color.opacity(0.12), in: .rect(cornerRadius: Card.radius))
        .accessibilityElement(children: .combine)
    }
}

enum Card { static let radius: CGFloat = 12 }

/// Вместо @State: в новых SDK это макрос, а без Xcode, на одних Command Line Tools, он не собирается.
@MainActor final class Hover: ObservableObject { @Published var isOn = false }

/// Страна VPN. Если есть из чего выбирать, вся карточка - меню.
struct ServerCard: View {
    let ui: GuardUIState
    let choose: (ServerName) -> Void
    @StateObject private var hover = Hover()

    var body: some View {
        if let server = ui.shownServer {
            if ui.switchableServers.isEmpty {
                card(server, canChange: false).opacity(ui.isChecking ? 0.5 : 1)
            } else {
                Menu {
                    // Picker, а не кнопки: нынешняя страна видна в том же списке с галочкой.
                    Picker("Страна VPN", selection: Binding(get: { server }, set: { if $0 != server { choose($0) } })) {
                        ForEach(ServerName.labels(ui.allServers), id: \.server) { Text($0.label).tag($0.server) }
                    }
                    .pickerStyle(.inline)
                } label: { card(server, canChange: true) }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .onHover { hover.isOn = $0 }
                    .accessibilityLabel("Страна VPN: \(server.place). Сменить")
            }
        }
    }

    private func card(_ server: ServerName, canChange: Bool) -> some View {
        HStack(spacing: 12) {
            Text(server.flag).font(.system(size: 30)).frame(width: 42).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(server.place).font(.body.weight(.medium)).lineLimit(1).minimumScaleFactor(0.85)
                Text("Сервер \(server.code)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if canChange { Image(systemName: "chevron.up.chevron.down").font(.callout.weight(.medium)).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.primary.opacity(hover.isOn && canChange ? 0.1 : 0.055), in: .rect(cornerRadius: Card.radius))
        .contentShape(.rect(cornerRadius: Card.radius))
        .accessibilityElement(children: .combine)
    }
}

/// То, что требует внимания. Когда всё в порядке, здесь пусто.
struct NotesView: View {
    let ui: GuardUIState

    var body: some View {
        let notes = ui.notes
        if !notes.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                ForEach(notes, id: \.self) { note in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: note.symbol).foregroundStyle(note.color).frame(width: 16).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            // Неразрывный дефис: «Wi-Fi» не должно рваться на две строки.
                            Text(note.text.replacingOccurrences(of: "Wi-Fi", with: "Wi\u{2011}Fi")).textSelection(.enabled)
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
}

struct CommandView: View {
    let command: String
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(command).font(.system(size: 11, design: .monospaced)).foregroundStyle(.primary).textSelection(.enabled)
            Spacer(minLength: 0)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            } label: { Image(systemName: "doc.on.doc").font(.caption) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Скопировать команду").accessibilityLabel("Скопировать команду")
        }
        .padding(8)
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
            ("Выключить защиту?", "Интернет сразу откроется всем профилям, мимо VPN. Сама защита не вернётся, даже после перезагрузки.", "Выключить")
        case .use:
            ("Сменить страну?", ui.status?.switchedOff == true
                ? "Защита выключена, новая страна заработает после включения."
                : "Интернет пропадёт, обычно меньше чем на минуту. Защита не снимается.", "Сменить")
        default:
            ("Включить защиту?", "Интернет пропадёт, текущие соединения оборвутся. Служба вернёт его, когда проверит защиту.", "Включить")
        }
    }

    var body: some View {
        let question = question, color: Color = command == .off ? .red : .accentColor
        VStack(alignment: .leading, spacing: 10) {
            Text(question.title).font(.headline)
            if command == .use, let from = ui.status?.server, let to = ui.chosen { route(from, to) }
            Text(question.text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(action: cancel) { Text("Отмена").frame(maxWidth: .infinity) }.keyboardShortcut(.cancelAction)
                let confirm = Button(action: perform) { Text(question.button).frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).tint(color)
                // Return выключить защиту не должен: только осознанный щелчок.
                if command == .off { confirm } else { confirm.keyboardShortcut(.defaultAction) }
            }
            .controlSize(.large)
            .padding(.top, 2)
        }
        .padding(12)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: Card.radius))
    }

    private func route(_ from: ServerName, _ to: ServerName) -> some View {
        HStack(spacing: 8) {
            Text("\(from.flag) \(from.place)").foregroundStyle(.secondary)
            Image(systemName: "arrow.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            Text("\(to.flag) \(to.place)").fontWeight(.medium)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .accessibilityElement(children: .combine)
    }
}

/// Демо видно всегда, но не заслоняет главное.
struct BannerView: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "theatermasks.fill").foregroundStyle(.purple).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.caption)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(.purple.opacity(0.12), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }
}

struct ErrorView: View {
    let error: GuardError
    var dismiss: (() -> Void)?
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(error.message).font(.callout.weight(.semibold))
                if let hint = error.hint { Text(hint).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark").font(.caption.weight(.bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel("Скрыть ошибку")
            }
        }
        .padding(12)
        .background(.red.opacity(0.1), in: .rect(cornerRadius: Card.radius))
    }
}
