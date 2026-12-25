import ProxyRelay
import SwiftUI

/// Прокси поверх VPN: добавить, включить, изменить.
struct ProxyCard: View {
    @ObservedObject var proxy: ProxyModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.branch").font(.system(size: 17, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 42).accessibilityHidden(true)
                if proxy.saved == nil {
                    Text("Прокси").font(.body.weight(.medium))
                    Spacer(minLength: 0)
                    Button("Добавить…") { proxy.edit() }
                } else {
                    Button { proxy.edit() } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Прокси").font(.body.weight(.medium))
                            Text(proxy.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Изменить прокси")
                    .accessibilityLabel("Прокси. \(proxy.subtitle). Изменить")
                    if proxy.work != nil { ProgressView().controlSize(.small) }
                    Toggle("Прокси", isOn: Binding(get: { proxy.isWanted }, set: { isOn in Task { if isOn { await proxy.turnOn() } else { await proxy.turnOff() } } }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.small)
                        .disabled(proxy.work != nil)
                }
            }
            if let notice = proxy.notice { ProxyNotice(text: notice).padding(.leading, 4) }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: Card.radius))
    }
}

struct ProxyNotice: View {
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }
}

/// Форма занимает место карточек. Закрытая панель её не сбрасывает: адрес обычно копируют из браузера по частям.
struct ProxyForm: View {
    @ObservedObject var proxy: ProxyModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Прокси").font(.headline)
            Picker("Вид", selection: $proxy.draft.kind) {
                ForEach(ProxySettings.Kind.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                row("Адрес") { TextField("192.0.2.1", text: $proxy.draft.host).onSubmit { proxy.draft.spreadAddress() } }
                row("Порт") { TextField("8080", text: $proxy.draft.port) }
                row("Логин") { TextField("если нужен", text: $proxy.draft.user) }
                row("Пароль") { SecureField("если нужен", text: $proxy.draft.password) }
            }
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            // Продавец даёт прокси одной строкой: раскладываем её сразу после вставки.
            .onChange(of: proxy.draft.host) { old, new in if new.count > old.count + 1 { proxy.draft.spreadAddress() } }
            Text("Можно вставить в «Адрес» всю строку сразу: адрес:порт:логин:пароль. Пароль хранится в Связке ключей этого Mac.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem = proxy.problem { ProxyNotice(text: problem) }
            HStack(spacing: 8) {
                Button { proxy.cancelEditing() } label: { Text("Отмена").frame(maxWidth: .infinity) }.keyboardShortcut(.cancelAction)
                Button { Task { await proxy.save() } } label: { Text("Включить").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
            if proxy.saved != nil {
                Button("Удалить прокси", role: .destructive) { Task { await proxy.remove() } }
                    .buttonStyle(.plain).font(.callout).foregroundStyle(.red).frame(maxWidth: .infinity)
            }
        }
        .disabled(proxy.work != nil)
        .padding(12)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: Card.radius))
    }

    private func row(_ title: String, @ViewBuilder field: () -> some View) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary)
            field().accessibilityLabel(title)
        }
        .font(.callout)
    }
}
