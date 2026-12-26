import GuardCore
import ProxyRelay
import SwiftUI

/// Прокси поверх VPN: что сейчас и переключатель. Список и настройки в окне, во вкладке «Прокси».
struct ProxyCard: View {
    @ObservedObject var proxy: ProxyModel
    let open: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                SettingsIcon(name: "arrow.triangle.branch")
                if proxy.current == nil {
                    Text(tr("Прокси", "Proxy")).font(.body.weight(.medium))
                    Spacer(minLength: 0)
                    Button(tr("Добавить…", "Add…")) { proxy.edit(); open() }
                        .accessibilityLabel(tr("Добавить прокси", "Add proxy"))
                } else {
                    Button(action: open) {
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(proxy.isConnected ? tr("Прокси включён", "Proxy on") : tr("Прокси", "Proxy")).font(.body.weight(.medium))
                                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                            Text(proxy.subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help(tr("Открыть список прокси", "Open the proxy list"))
                    .accessibilityLabel(tr("Прокси. \(proxy.subtitle). Открыть список", "Proxy. \(proxy.subtitle). Open the list"))
                    if proxy.work != nil { ProgressView().controlSize(.small) }
                    Toggle(tr("Прокси", "Proxy"), isOn: Binding(get: { proxy.isWanted }, set: { toggle($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        .disabled(proxy.work != nil)
                        .accessibilityHint(proxy.subtitle)
                }
            }
            if let notice = proxy.notice { ProxyNotice(text: notice).padding(.leading, 4) }
        }
        .settingsRow()
    }

    private func toggle(_ isOn: Bool) {
        Task {
            guard isOn else { return await proxy.turnOff() }
            await proxy.turnOn()
            // Пароля нет: его просит форма в окне.
            if proxy.isEditing { open() }
        }
    }
}

struct ProxyNotice: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(StatusInk.orange).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
}

/// Вкладка «Прокси»: список, из которого можно подключиться, изменить и удалить.
struct ProxyList: View {
    @ObservedObject var proxy: ProxyModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if proxy.isExcluded {
                    ProxyNotice(text: tr("Прокси не работает, пока выбрано «Все профили через VPN». Вариант меняется на вкладке «Профили».",
                                         "The proxy is unavailable while All accounts use the VPN is selected. Change it on the Accounts tab."))
                } else if !proxy.isAvailable {
                    ProxyNotice(text: tr("Чтобы подключить прокси, установи защиту и мост.",
                                         "Install protection and the bridge to connect to a proxy."))
                }
                if proxy.isEditing {
                    ProxyForm(proxy: proxy)
                } else {
                    HStack {
                        Text(tr("Мои прокси", "My proxies")).settingsHeading()
                        Spacer()
                        Button { proxy.edit() } label: { Label(tr("Добавить прокси", "Add proxy"), systemImage: "plus") }
                            .buttonStyle(.borderedProminent)
                    }
                    if let notice = proxy.notice { ProxyNotice(text: notice) }
                    if proxy.proxies.isEmpty {
                        EmptyList(title: tr("Прокси пока нет", "No proxies yet"), symbol: "arrow.triangle.branch",
                                  hint: tr("Добавь HTTP- или SOCKS5-прокси. Понадобятся адрес и порт.",
                                           "Add an HTTP or SOCKS5 proxy using its address and port."))
                    } else {
                        VStack(spacing: 0) {
                            ForEach(proxy.proxies) { item in
                                if item.id != proxy.proxies.first?.id { Divider().padding(.leading, Card.textInset) }
                                row(item)
                            }
                        }
                        .settingsCard()
                    }
                }
            }
            .disabled(proxy.work != nil)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ item: SavedProxy) -> some View {
        let isChosen = item.id == proxy.current?.id && (proxy.isWanted || proxy.work != nil)
        return HStack(spacing: 12) {
            if isChosen && proxy.isConnected {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 18))
                    .foregroundStyle(StatusInk.green).frame(width: Card.iconWidth).accessibilityHidden(true)
            } else {
                SettingsIcon(name: isChosen ? "clock" : "arrow.triangle.branch")
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(item.address).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle).help(item.address)
                Text(isChosen && !proxy.isConnected ? proxy.subtitle : item.summary)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if isChosen, proxy.work != nil { ProgressView().controlSize(.small) }
            if isChosen {
                Button(tr("Отключить", "Disconnect")) { Task { await proxy.turnOff() } }
                    .accessibilityLabel(tr("Отключить \(item.address)", "Disconnect \(item.address)"))
            } else {
                Button(tr("Подключить", "Connect")) { Task { await proxy.connect(item.id) } }.disabled(!proxy.isAvailable)
                    .accessibilityLabel(tr("Подключить \(item.address)", "Connect to \(item.address)"))
            }
            icon("pencil", tr("Изменить", "Edit"), item.address) { proxy.edit(item.id) }
            icon("trash", tr("Удалить", "Delete"), item.address) { Task { await proxy.remove(item.id) } }
        }
        .settingsRow()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(item.address)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private func icon(_ name: String, _ title: String, _ address: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: name).frame(width: 24, height: 24).contentShape(.rect) }
            .buttonStyle(.plain).foregroundStyle(.secondary).help(title).accessibilityLabel("\(title) \(address)")
    }
}

extension SavedProxy {
    /// Без адреса и пароля.
    var summary: String {
        let login = user.isEmpty ? tr("без логина", "no username") : user
        return "\(kind.title), \(login)" + (settings == nil ? tr(", спросит пароль", ", will ask for the password") : "")
    }
}

/// Форма занимает место списка. Закрытое окно её не сбрасывает: адрес обычно копируют из браузера по частям.
struct ProxyForm: View {
    @ObservedObject var proxy: ProxyModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(proxy.editedID == nil ? tr("Новый прокси", "New proxy") : tr("Изменить прокси", "Edit proxy")).settingsHeading()
                Spacer()
                Picker(tr("Вид", "Type"), selection: $proxy.draft.kind) {
                    ForEach(ProxySettings.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            Divider()
            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 9) {
                row(tr("Адрес", "Address")) { TextField("192.0.2.1", text: $proxy.draft.host).onSubmit { proxy.draft.spreadAddress() } }
                row(tr("Порт", "Port")) { TextField("8080", text: $proxy.draft.port) }
                row(tr("Логин", "Username")) { TextField(tr("если нужен", "if needed"), text: $proxy.draft.user) }
                row(tr("Пароль", "Password")) { SecureField(tr("если нужен", "if needed"), text: $proxy.draft.password) }
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            // Продавец даёт прокси одной строкой: раскладываем её сразу после вставки.
            .onChange(of: proxy.draft.host) { old, new in if new.count > old.count + 1 { proxy.draft.spreadAddress() } }
            Text(tr("В «Адрес» можно вставить всю строку целиком: адрес:порт:логин:пароль.",
                    "Paste the full address:port:username:password line into the Address field."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Toggle(tr("Запомнить пароль на этом Mac", "Remember the password on this Mac"), isOn: $proxy.draft.remembersPassword)
                Text(proxy.draft.remembersPassword
                    ? tr("Пароль будет лежать в файле открытым текстом. Другие профили его не прочитают, а программы в твоём профиле смогут.",
                         "The password will be stored in a file as plain text. Other accounts cannot read it, but programs in your account can.")
                    : tr("Пароль не сохранится: после перезапуска VPNALL его нужно будет ввести снова.",
                         "The password will not be saved: you will need to enter it again after restarting VPNALL."))
                    .font(.callout)
                    .foregroundStyle(proxy.draft.remembersPassword ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 21)
            }
            if let problem = proxy.problem { ProxyNotice(text: problem) }
            HStack(spacing: 8) {
                Button(tr("Отмена", "Cancel")) { proxy.cancelEditing() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button(tr("Сохранить", "Save")) { Task { await proxy.save(connect: false) } }
                Button(tr("Подключить", "Connect")) { Task { await proxy.save(connect: true) } }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!proxy.isAvailable)
            }
            .controlSize(.large)
            .padding(.top, 4)
        }
        .disabled(proxy.work != nil)
        .padding(16)
        .settingsCard()
    }

    private func row(_ title: String, @ViewBuilder field: () -> some View) -> some View {
        GridRow {
            Text(title)
            field().accessibilityLabel(title)
        }
    }
}
