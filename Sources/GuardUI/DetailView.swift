import AppKit
import GuardCore
import SwiftUI

/// Окно настроек. Вкладки «VPN», «Прокси», «Профили» и «Общие» меняют, «Служба» показывает статус, журнал и диагностику.
public struct DetailView: View {
    @ObservedObject private var model: GuardModel
    private let proxy: ProxyModel
    private let servers: ServersModel
    private let speed: SpeedModel
    private let users: () -> [String]
    private let version: String?
    private let login: LoginItem?
    private let chooseLanguage: (Language) -> Void

    public init(model: GuardModel, proxy: ProxyModel, servers: ServersModel, speed: SpeedModel, users: @escaping () -> [String] = LocalUsers.names,
                version: String? = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                login: LoginItem? = nil, chooseLanguage: @escaping (Language) -> Void = { _ in }) {
        self.model = model
        self.proxy = proxy
        self.servers = servers
        self.speed = speed
        self.users = users
        self.version = version
        self.login = login
        self.chooseLanguage = chooseLanguage
    }

    public var body: some View {
        VStack(spacing: 0) {
            SettingsTabs(tab: $model.tab, service: model.serviceTab)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if model.tab.isService {
                    HStack(alignment: .firstTextBaseline) {
                        Picker(tr("Раздел", "Section"), selection: $model.tab) {
                            ForEach(DetailTab.service, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                        Spacer()
                        reportButtons
                    }
                }
                if model.tab != .servers && model.tab != .general {
                    Text(model.tab.explanation).font(.body).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = model.detailError { ErrorView(error: error) }
                switch model.tab {
                case .servers: ServersView(model: model, servers: servers)
                case .proxy: ProxyList(proxy: proxy)
                case .profiles: ProfilesView(model: model, users: users())
                case .speed: SpeedView(speed: speed, model: model, proxy: proxy)
                case .general: GeneralView(language: model.language, version: version, login: login, choose: chooseLanguage)
                case .help: HelpView(model: model)
                case .status, .journal, .diagnostics: report
                }
            }
            .frame(maxWidth: model.tab.isService ? .infinity : 800)
            .padding(.horizontal, 20).padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(.primary.opacity(0.03))
        }
        .frame(minWidth: 600, minHeight: 420)
        .id(model.language)
        .onChange(of: model.tab, initial: true) { Task { await model.loadDetails() } }
    }

    @ViewBuilder private var reportButtons: some View {
        if model.detailLoading { ProgressView().controlSize(.small) }
        Button { Task { await model.loadDetails() } } label: {
            ViewThatFits(in: .horizontal) {
                Label(tr("Обновить", "Refresh"), systemImage: "arrow.clockwise").fixedSize()
                Image(systemName: "arrow.clockwise")
            }
        }
        .accessibilityLabel(tr("Обновить", "Refresh"))
        .help(tr("Обновить (⌘R)", "Refresh (⌘R)"))
        .disabled(model.detailLoading)
        .keyboardShortcut("r")
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(ScriptText.show(model.detailText), forType: .string)
        } label: { Label(tr("Скопировать всё", "Copy all"), systemImage: "doc.on.doc") }
            .fixedSize().disabled(model.detailText.isEmpty)
    }

    private var content: AttributedString {
        let text = model.detailText
        return model.tab == .journal ? ReportText.timeline(text) : ReportText.styled(text)
    }

    @ViewBuilder private var report: some View {
        if model.detailText.isEmpty {
            Text(model.detailLoading ? tr("Загружаю…", "Loading…") : tr("Пока пусто", "Nothing here yet"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .settingsCard()
        } else {
            reportBody
        }
    }

    private var reportBody: some View {
        ScrollViewReader { scroll in
            ScrollView {
                Text(content)
                    .font(.system(size: 12, design: .monospaced))
                    .lineSpacing(3)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Card.inset)
                Color.clear.frame(height: 0).id("end")
            }
            // Новое в журнале внизу, поэтому он сразу открывается на конце.
            .onChange(of: model.detailText, initial: true) { if model.tab == .journal { scroll.scrollTo("end", anchor: .bottom) } }
        }
        .settingsCard()
    }
}

extension DetailTab {
    var explanation: String {
        switch self {
        case .servers:
            tr("Выбери страну или перетащи файлы WireGuard (.conf) от Proton или другого VPN.",
               "Choose a country or drop WireGuard files (.conf) from Proton or another VPN here.")
        case .general: tr("Язык, открытие при входе и сведения о приложении.", "Language, opening at login and information about the app.")
        case .help: tr("Выбери вопрос. Ответы доступны и без интернета.", "Choose a question. Answers are available offline.")
        case .status: tr("Что служба сообщает прямо сейчас.", "What the service reports right now.")
        case .proxy:
            tr("Прокси работает поверх VPN. Сайты видят адрес прокси, защита остаётся прежней.",
               "The proxy runs over your VPN. Sites see the proxy address. Your protection stays the same.")
        case .profiles:
            tr("Кому интернет через VPN, а кому обычный. Например, рабочий и домашний профили.",
               "Who gets internet through the VPN and who gets normal internet. For example, work and home accounts.")
        case .speed:
            tr("Сколько интернета идёт прямо сейчас и насколько быстры VPN и прокси по отдельности.",
               "How much internet is in use right now, and how fast the VPN and the proxy are on their own.")
        case .journal:
            tr("Что делали служба и сторож. Свежие записи внизу.",
               "What the service and the watchdog did. Newest entries are at the bottom.")
        case .diagnostics:
            tr("Проверка установки: права, ключи, правила. Ничего не меняет.",
               "Installation check: permissions, keys, rules. Changes nothing.")
        }
    }
}
