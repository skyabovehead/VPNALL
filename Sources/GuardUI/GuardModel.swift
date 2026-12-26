import Combine
import Foundation
import GuardCore

public enum DetailTab: CaseIterable, Sendable {
    case servers, proxy, profiles, speed, general, status, journal, diagnostics, help

    /// Этими тремя пользуются редко, поэтому в окне они под одной вкладкой «Служба».
    public static let service: [DetailTab] = [.status, .journal, .diagnostics]
    public var isService: Bool { Self.service.contains(self) }

    public var title: String {
        switch self {
        case .servers: "VPN"
        case .general: tr("Общие", "General")
        case .status: tr("Статус", "Status")
        case .proxy: tr("Прокси", "Proxy")
        case .profiles: tr("Профили", "Accounts")
        case .speed: tr("Скорость", "Speed")
        case .journal: tr("Журнал", "Log")
        case .diagnostics: tr("Диагностика", "Diagnostics")
        case .help: tr("Помощь", "Help")
        }
    }
}

public struct DetailText: Equatable, Sendable {
    public var text = ""
    public var loading = false
    public var error: GuardError?
}

/// Связывает службу и экран: опрос и действия.
@MainActor
public final class GuardModel: ObservableObject {
    static let visibleInterval: TimeInterval = 3
    static let hiddenInterval: TimeInterval = 15

    @Published public private(set) var ui: GuardUIState
    @Published public private(set) var details: [DetailTab: DetailText] = [:]
    @Published public var tab: DetailTab = .servers {
        didSet { if tab.isService { serviceTab = tab } }
    }
    /// Что было открыто во вкладке «Служба» в прошлый раз.
    public private(set) var serviceTab: DetailTab = .status
    /// Открытый вопрос на вкладке «Помощь».
    @Published public var helpTopic: HelpTopic?
    /// Тексты берут язык из `Language.current`, а это поле перерисовывает экран после смены.
    @Published public private(set) var language = Language.current

    /// Открыта ли панель или окно: от этого зависит частота опроса.
    public var isVisible = false {
        didSet { if isVisible && !oldValue { nextRefresh = 0 } }
    }

    private let service: any GuardService
    private let installation: () -> InstallationProbe
    private let clock: () -> TimeInterval
    private var nextRefresh: TimeInterval = 0
    private var refreshing = false
    private var isBusyAside = false
    /// Растёт при каждом действии. Ответ, запрошенный раньше, отбрасывается.
    private var generation = 0

    public init(service: any GuardService = BridgeClient(),
                installation: @escaping () -> InstallationProbe = { InstallationProbe() },
                clock: @escaping () -> TimeInterval = MonotonicClock.now) {
        self.service = service
        self.installation = installation
        self.clock = clock
        ui = GuardUIState(installation: installation().state, now: clock())
    }

    /// Вызывается раз в секунду.
    public func tick() async {
        ui.now = clock()
        guard ui.now >= nextRefresh else { return }
        await refresh()
    }

    public func refresh() async {
        guard ui.running == nil, !refreshing, !isBusyAside else { return }
        refreshing = true
        defer { refreshing = false }
        ui.installation = installation().state
        let started = generation
        let result = await request(.status)
        guard started == generation else { return }
        switch result {
        case .success(let response): ui.refreshed(response, at: clock())
        case .failure(let error): ui.refreshFailed(error)
        }
        scheduleRefresh()
    }

    public func perform(_ command: GuardCommand) async {
        // Мост выполняет одну команду. Окно пароля для нового сервера может ждать минутами.
        guard !isBusyAside else { return ui.refuse(.rejected(.busy)) }
        guard ui.begin(command) else { return }
        generation += 1
        // Ответ на саму команду не отбрасывается никогда: иначе экран навсегда остался бы в «Меняю страну…».
        var result = await request(command, ui.chosen, profiles: ui.chosenProfiles)
        // Для опроса молчание моста безобидно, а действие могло успеть выполниться: это другая подсказка.
        // Оборванный ответ тоже ничего не говорит о результате: мост мог упасть посреди команды.
        switch result {
        case .failure(.timedOut): result = .failure(.rejected(.timedOut))
        case .failure(.malformedResponse), .failure(.io): result = .failure(.rejected(.unconfirmed))
        default: break
        }
        generation += 1
        ui.finished(result, at: clock())
        // Опрос, начатый до действия, может ещё висеть: его ответ уже отброшен, а новый нужен сразу.
        nextRefresh = 0
        await refresh()
    }

    /// proxyOn и proxyOff. Без вопроса и без смены главного состояния: защиту они не меняют.
    public func proxy(_ command: GuardCommand) async -> GuardError? { await aside(command) }

    /// addServer и removeServer: меняют только список.
    /// `isStillRight` спрашивают после свежего статуса: список мог измениться с тех пор, как его видел человек.
    public func editServers(_ command: GuardCommand, server: ServerName? = nil, config: Data? = nil,
                            isStillRight: @escaping () -> Bool = { true }) async -> GuardError? {
        await aside(command, server, config, isStillRight)
    }

    private func aside(_ command: GuardCommand, _ server: ServerName? = nil, _ config: Data? = nil,
                       _ isStillRight: (() -> Bool)? = nil) async -> GuardError? {
        guard ui.running == nil, !isBusyAside else { return .rejected(.busy) }
        // Опрос в это время получил бы от моста «занято» и показал бы ошибку на пустом месте.
        isBusyAside = true
        generation += 1
        var result: Result<BridgeResponse, GuardError>
        if let isStillRight {
            result = await request(.status)
            if case .success(let response) = result {
                ui.refreshed(response, at: clock())
                result = isStillRight() ? await request(command, server, config) : .failure(.rejected(.stateChanged))
            }
        } else { result = await request(command, server, config) }
        generation += 1
        isBusyAside = false
        nextRefresh = 0
        await refresh()
        if case .failure(let error) = result { return error }
        return nil
    }

    public func ask(_ command: GuardCommand, server: ServerName? = nil) { ui.ask(command, server: server) }
    public func ask(profiles mode: ProfileMode) { ui.ask(.profiles, profiles: mode) }
    public func cancel() { ui.cancel() }
    public func dismissError() { ui.dismissError() }

    public func loadDetails() async {
        let tab = tab, started = generation
        switch tab {
        case .status, .profiles, .servers: return await refresh()
        case .proxy, .speed, .general, .help: return
        case .journal, .diagnostics: break
        }
        details[tab, default: DetailText()].loading = true
        let result = await request(tab == .journal ? .journal : .diagnostics)
        guard started == generation else {
            details[tab]?.loading = false
            return
        }
        switch result {
        case .success(let response): details[tab] = DetailText(text: response.output)
        case .failure(let error): details[tab] = DetailText(error: error)
        }
    }

    public func select(_ language: Language) {
        Language.use(language)
        self.language = language
    }

    /// Текст выбранной вкладки вместе с тем, что приложение видит без root. Язык службы, русский; для показа есть `ScriptText`.
    public var detailText: String {
        switch tab {
        case .status: ui.status?.rawText ?? ""
        case .servers, .proxy, .profiles, .speed, .general, .help: ""
        case .journal: details[.journal]?.text ?? ""
        case .diagnostics:
            "Видно без root:\n\(installation().report())\n\nОтчёт vpn-guard:\n"
                + (details[.diagnostics]?.text.nonEmpty ?? "нет данных")
        }
    }

    public var detailError: GuardError? { [.status, .profiles, .servers].contains(tab) ? ui.refreshError : details[tab]?.error }
    public var detailLoading: Bool { details[tab]?.loading == true }

    private func scheduleRefresh() {
        nextRefresh = clock() + (isVisible ? Self.visibleInterval : Self.hiddenInterval)
    }

    private func request(_ command: GuardCommand, _ server: ServerName? = nil, _ config: Data? = nil,
                         profiles: ProfileMode? = nil) async -> Result<BridgeResponse, GuardError> {
        switch ui.installation {
        case .notInstalled: return .failure(.guardNotInstalled)
        case .bridgeMissing: return .failure(.bridgeNotInstalled)
        case .ready: break
        }
        do { return .success(try await service.send(command, server: command.needsServer ? server : nil, config: config, profileMode: command == .profiles ? profiles : nil).checked(for: command)) }
        catch let error as GuardError { return .failure(error) }
        catch { return .failure(.io(error.localizedDescription)) }
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}
