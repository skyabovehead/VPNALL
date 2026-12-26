import AppKit
import GuardCore
import SwiftUI
import UniformTypeIdentifiers

/// Вкладка «VPN»: что сейчас, список серверов и добавление своих файлов.
struct ServersView: View {
    @ObservedObject var model: GuardModel
    @ObservedObject var servers: ServersModel

    private var ui: GuardUIState { model.ui }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                sections
            }
            // В маленьком окне вопрос под строкой может оказаться за нижним краем.
            .onChange(of: ui.confirming == .use ? ui.chosen : nil, initial: true) {
                if ui.confirming == .use, let server = ui.chosen { scroll.scrollTo(server) }
            }
            .onChange(of: servers.removing) {
                if let server = servers.removing { scroll.scrollTo(server) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty, servers.work == nil else { return false }
            Task { await servers.open(files) }
            return true
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 10) {
            StateCard(ui: ui)
            if let error = ui.actionError { ErrorView(error: error, dismiss: model.dismissError) }
            if let error = servers.error { ErrorView(error: error, dismiss: servers.dismissError) }
            if let message = servers.message { MessageView(text: message) }
            if servers.items.isEmpty { list } else { ServerImport(servers: servers) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var list: some View {
        let known = ui.knownServers
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(tr("Серверы VPN", "VPN servers")).settingsHeading()
                if !known.isEmpty {
                    Text(DetailTab.servers.explanation)
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if servers.work == .checking {
                ProgressView().controlSize(.small)
                Button(tr("Отмена", "Cancel"), action: servers.cancel).keyboardShortcut(.cancelAction)
            }
            Button(action: chooseFiles) { Label(tr("Добавить VPN…", "Add VPN…"), systemImage: "plus") }
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .disabled(servers.work != nil || ui.running != nil || ui.installation != .ready)
        }
        if !known.isEmpty {
            VStack(spacing: 0) {
                ForEach(known, id: \.self) { server in
                    if server != known.first { Divider().padding(.leading, Card.textInset) }
                    row(server).id(server)
                }
            }
            .settingsCard()
        } else if ui.status != nil {
            EmptyList(title: tr("Серверов пока нет", "No servers yet"), symbol: "globe",
                      hint: tr("Добавь один или несколько файлов WireGuard (.conf) от Proton или другого VPN. Их можно перетащить сюда.",
                               "Add one or more WireGuard files (.conf) from Proton or another VPN. You can drag them here."))
        }
    }

    @ViewBuilder private func row(_ server: ServerName) -> some View {
        let isCurrent = server == ui.status?.server
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Text(server.flag).font(.system(size: 25)).frame(width: Card.iconWidth).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(server.place).font(.body.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    Text(note(server, isCurrent)).fixedSize(horizontal: false, vertical: true).font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if servers.work == .removing(server) { ProgressView().controlSize(.small) }
                if isCurrent, ui.canApplyNewFile {
                    Button(tr("Применить", "Apply")) { model.ask(.use, server: server) }.buttonStyle(.borderedProminent).disabled(servers.work != nil)
                } else if isCurrent {
                    Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Color.accentColor)
                        .frame(width: 24).accessibilityHidden(true)
                } else {
                    Button(tr("Выбрать", "Select")) { model.ask(.use, server: server) }
                        .accessibilityLabel(tr("Выбрать \(server.place), \(server.code)", "Select \(server.place), \(server.code)"))
                        .disabled(!ui.switchableServers.contains(server) || servers.work != nil)
                    Button { servers.askRemoval(server) } label: { Image(systemName: "trash").frame(width: 24, height: 24).contentShape(.rect) }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(servers.work != nil || ui.running != nil)
                        .help(tr("Удалить", "Delete")).accessibilityLabel(tr("Удалить \(server.place), \(server.code)", "Delete \(server.place), \(server.code)"))
                }
            }
            if servers.removing == server {
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusInk.red).accessibilityHidden(true)
                    Text(tr("Удалить этот сервер? Чтобы вернуть его, понадобится файл WireGuard.",
                            "Delete this server? You will need its WireGuard file to add it again."))
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button(tr("Отмена", "Cancel"), action: servers.cancelRemoval).keyboardShortcut(.cancelAction)
                    Button(tr("Удалить", "Delete")) { Task { await servers.remove() } }.buttonStyle(.borderedProminent).tint(.red)
                }
            }
            if ui.confirming == .use, ui.chosen == server {
                Divider()
                ConfirmationView(ui: ui, command: .use, cancel: model.cancel) { Task { await model.perform(.use) } }
            }
        }
        .settingsRow()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(server.place)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func note(_ server: ServerName, _ isCurrent: Bool) -> String {
        guard isCurrent else { return server.code }
        return ui.status?.hasNewFile == true ? tr("\(server.code), новый файл ещё не действует", "\(server.code), the new file is not in use yet")
            : tr("\(server.code), выбран", "\(server.code), selected")
    }

    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "conf") ?? .data]
        panel.message = tr("Выбери файлы WireGuard", "Choose WireGuard files")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await servers.open(urls) }
    }
}

/// Выбранные файлы перед добавлением: что в них нашлось и чего не хватает.
struct ServerImport: View {
    @ObservedObject var servers: ServersModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(tr("Новые серверы", "New servers")).settingsHeading()
            ForEach(Array(zip(servers.items, servers.names)), id: \.0.id) { item, name in
                Divider()
                row(item, name).disabled(servers.work != nil)
            }
            Divider()
            Text(tr("Ключи попадут в папку, закрытую для всех, кроме системы. macOS попросит пароль администратора.",
                    "The keys go to a folder closed to everyone but the system. macOS will ask for an administrator password."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(tr("Отмена", "Cancel")) { servers.cancel() }.keyboardShortcut(.cancelAction)
                    // Проверку ещё файлов, брошенных поверх этих, тоже можно прервать.
                    .disabled(servers.work != nil && servers.work != .checking)
                Spacer()
                Button(servers.work == .adding ? tr("Добавляю…", "Adding…") : tr("Добавить", "Add")) {
                    Task { await servers.add() }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!servers.canAdd)
            }
            .controlSize(.large)
        }
        .padding(Card.inset)
        .settingsCard()
    }

    private func row(_ item: ServersModel.Item, _ name: ServerName?) -> some View {
        HStack(spacing: 12) {
            Text(name?.flag ?? (item.problem == nil ? "🌐" : "⚠️")).font(.system(size: 22)).frame(width: 30).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(name?.place ?? item.fileName).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    .help(item.fileName)
                Text(detail(item, name)).font(.callout).foregroundStyle(item.problem == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(StatusInk.orange))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if item.needsCountry {
                Picker(tr("Страна", "Country"), selection: Binding(get: { item.country }, set: { servers.setCountry($0, for: item.id) })) {
                    Text(tr("Выбери страну", "Choose a country")).tag("")
                    ForEach(ServersModel.countries, id: \.code) { Text($0.title).tag($0.code) }
                }
                .labelsHidden().frame(width: 190)
                .accessibilityLabel(tr("Страна для \(item.fileName)", "Country for \(item.fileName)"))
            }
            Button { servers.discard(item.id) } label: { Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 24, height: 24).contentShape(.rect) }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .help(tr("Не добавлять", "Do not add")).accessibilityLabel(tr("Не добавлять \(item.fileName)", "Do not add \(item.fileName)"))
        }
    }

    private func detail(_ item: ServersModel.Item, _ name: ServerName?) -> String {
        if let problem = item.problem { return problem.text }
        guard let name else { return tr("Укажи, в какой стране сервер.", "Say which country the server is in.") }
        return name.code + (servers.replaces(name) ? tr(", заменит прежний файл", ", replaces the old file") : "")
    }
}

struct MessageView: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(Color.accentColor).accessibilityHidden(true)
            Text(text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Card.inset)
        .settingsCard()
    }
}
