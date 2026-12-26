import GuardCore
import SwiftUI

/// Вкладки окна: значок и подпись, как в настройках программ macOS.
struct SettingsTabs: View {
    @Binding var tab: DetailTab
    let service: DetailTab

    var body: some View {
        HStack(spacing: 4) {
            item(.servers, DetailTab.servers.title, "globe", "1")
            item(.proxy, DetailTab.proxy.title, "arrow.triangle.branch", "2")
            item(.profiles, DetailTab.profiles.title, "person.2", "3")
            item(.speed, DetailTab.speed.title, "speedometer", "4")
            item(.general, DetailTab.general.title, "gearshape", "5")
            item(service, tr("Служба", "Service"), "waveform.path.ecg", "6")
            item(.help, DetailTab.help.title, "questionmark.circle", "7")
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(tr("Вкладки", "Tabs"))
    }

    private func item(_ target: DetailTab, _ title: String, _ symbol: String, _ key: KeyEquivalent) -> some View {
        let isSelected = target == tab || target.isService && tab.isService
        return Button { if !isSelected { tab = target } } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 18)).frame(height: 22).accessibilityHidden(true)
                Text(title).font(.callout.weight(isSelected ? .semibold : .regular)).lineLimit(1)
            }
            .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.primary.opacity(0.76)))
            .frame(width: 80, height: 52)
            .background(isSelected ? AnyShapeStyle(Color.accentColor.opacity(0.11)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Вкладка «Общие».
struct GeneralView: View {
    let language: Language
    let version: String?
    let login: LoginItem?
    let choose: (Language) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(tr("Настройки приложения", "App settings")).settingsHeading()
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        SettingsIcon(name: "character.bubble")
                        Text(tr("Язык", "Language")).fontWeight(.medium)
                        Spacer()
                        Picker(tr("Язык", "Language"), selection: Binding(get: { language }, set: { choose($0) })) {
                            ForEach(Language.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    .settingsRow()
                    if let login {
                        Divider().padding(.leading, Card.textInset)
                        LoginCard(login: login)
                    }
                }
                .settingsCard()
                Text(tr("О приложении", "About")).settingsHeading().padding(.top, 8)
                HStack(spacing: 12) {
                    SettingsIcon(name: "shield")
                    Text(version.map { "VPNALL \($0)" } ?? "VPNALL").fontWeight(.medium)
                    Spacer()
                    Link(destination: HelpTopic.page) {
                        Label(tr("Инструкция и новые версии", "Guide and releases"), systemImage: "arrow.up.right.square")
                    }
                }
                .settingsRow()
                .settingsCard()
            }
        }
    }
}

struct LoginCard: View {
    @ObservedObject var login: LoginItem

    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(name: "power")
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Открывать при входе в Mac", "Open at login")).font(.body.weight(.medium))
                Text(login.note).font(.callout).foregroundStyle(login.failed || login.status == .requiresApproval ? StatusInk.orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            Toggle(tr("Открывать при входе в Mac", "Open at login"), isOn: Binding(get: { login.isOn }, set: { login.set($0) }))
                .toggleStyle(.switch).labelsHidden().disabled(!login.canChange)
        }
        .settingsRow()
        // Разрешение дают и забирают в «Системных настройках», пока окно открыто.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in login.refresh() }
        .onAppear { login.refresh() }
    }
}
