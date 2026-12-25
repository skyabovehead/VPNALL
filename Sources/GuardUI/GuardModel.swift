import Combine
import Foundation
import GuardCore

public enum DetailTab: String, CaseIterable, Sendable {
    case status = "Статус", journal = "Журнал", diagnostics = "Диагностика"
}

public struct DetailText: Equatable, Sendable {
    public var text = ""
    public var loading = false
    public var error: GuardError?
}

/// Связывает службу и экран: опрос, действия, переключение демо.
@MainActor
public final class GuardModel: ObservableObject {
    static let visibleInterval: TimeInterval = 3
    static let hiddenInterval: TimeInterval = 15

    @Published public private(set) var ui: GuardUIState
    @Published public private(set) var details: [DetailTab: DetailText] = [:]
    @Published public private(set) var scenario: DemoGuardService.Scenario = .tunnel
    @Published public var tab: DetailTab = .status

    /// Открыта ли панель или окно: от этого зависит частота опроса.
    public var isVisible = false {
        didSet { if isVisible && !oldValue { nextRefresh = 0 } }
    }

    private let live: any GuardService
    private let demo: DemoGuardService
    private let installation: () -> InstallationProbe
    private let clock: () -> TimeInterval
    private var nextRefresh: TimeInterval = 0
    private var refreshing = false
    private var isChangingProxy = false
    /// Растёт при каждом действии и смене источника. Ответ, запрошенный раньше, отбрасывается.
    private var generation = 0

    public init(live: any GuardService = BridgeClient(), demo: DemoGuardService = DemoGuardService(), forceDemo: Bool = false,
                installation: @escaping () -> InstallationProbe = { InstallationProbe() },
                clock: @escaping () -> TimeInterval = MonotonicClock.now) {
        self.live = live
        self.demo = demo
        self.installation = installation
        self.clock = clock
        let state = installation().state
        // Демо по умолчанию только там, где защищать нечего. Если vpn-guard стоит, а моста нет,
        // показываем честное «неизвестно», а не нарисованный замок.
        ui = GuardUIState(source: forceDemo || state == .notInstalled ? .demo : .live, installation: state, now: clock())
    }

    private var service: any GuardService { ui.source == .demo ? demo : live }

    /// Вызывается раз в секунду.
    public func tick() async {
        ui.now = clock()
        guard ui.now >= nextRefresh else { return }
        await refresh()
    }

    public func refresh() async {
        guard ui.running == nil, !refreshing, !isChangingProxy else { return }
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
        guard ui.begin(command) else { return }
        generation += 1
        let started = generation
        var result = await request(command, ui.chosen)
        guard started == generation else { return }
        // Для опроса молчание моста безобидно, а действие могло успеть выполниться: это другая подсказка.
        // Оборванный ответ тоже ничего не говорит о результате: мост мог упасть посреди команды.
        switch result {
        case .failure(.timedOut): result = .failure(.rejected(.timedOut))
        case .failure(.malformedResponse), .failure(.io): result = .failure(.rejected(.unconfirmed))
        default: break
        }
        generation += 1
        ui.finished(result, at: clock())
        if ui.source == .demo, command != .use { scenario = command == .on ? .tunnel : .off }
        // Опрос, начатый до действия, может ещё висеть: его ответ уже отброшен, а новый нужен сразу.
        nextRefresh = 0
        await refresh()
    }

    /// proxyOn и proxyOff. Без вопроса и без смены главного состояния: защиту они не меняют.
    public func proxy(_ command: GuardCommand) async -> GuardError? {
        guard ui.source == .live, ui.running == nil, !isChangingProxy else { return .rejected(.busy) }
        // Опрос в это время получил бы от моста «занято» и показал бы ошибку на пустом месте.
        isChangingProxy = true
        generation += 1
        let result = await request(command)
        generation += 1
        isChangingProxy = false
        nextRefresh = 0
        await refresh()
        if case .failure(let error) = result { return error }
        return nil
    }

    public func ask(_ command: GuardCommand, server: ServerName? = nil) { ui.ask(command, server: server) }
    public func cancel() { ui.cancel() }
    public func dismissError() { ui.dismissError() }

    public func select(_ source: GuardSource) async {
        guard source != ui.source, ui.running == nil else { return }
        reset(to: source)
        await refresh()
    }

    public func select(_ scenario: DemoGuardService.Scenario) async {
        guard ui.source == .demo, ui.running == nil else { return }
        await demo.select(scenario)
        self.scenario = scenario
        reset(to: .demo)
        await refresh()
    }

    public func loadDetails() async {
        let tab = tab, started = generation
        if tab == .status { await refresh(); return }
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

    /// Текст выбранной вкладки вместе с тем, что приложение видит без root.
    public var detailText: String {
        switch tab {
        case .status: ui.status?.rawText ?? ""
        case .journal: details[.journal]?.text ?? ""
        case .diagnostics:
            "Видно без root:\n\(installation().report())\n\nОтчёт vpn-guard:\n"
                + (details[.diagnostics]?.text.nonEmpty ?? "нет данных")
        }
    }

    public var detailError: GuardError? { tab == .status ? ui.refreshError : details[tab]?.error }
    public var detailLoading: Bool { details[tab]?.loading == true }

    private func reset(to source: GuardSource) {
        generation += 1
        ui = GuardUIState(source: source, installation: installation().state, now: clock())
        details = [:]
        nextRefresh = 0
    }

    private func scheduleRefresh() {
        nextRefresh = clock() + (isVisible ? Self.visibleInterval : Self.hiddenInterval)
    }

    private func request(_ command: GuardCommand, _ server: ServerName? = nil) async -> Result<BridgeResponse, GuardError> {
        if ui.source == .live {
            switch ui.installation {
            case .notInstalled: return .failure(.guardNotInstalled)
            case .bridgeMissing: return .failure(.bridgeNotInstalled)
            case .ready: break
            }
        }
        do { return .success(try await service.send(command, server: command.needsServer ? server : nil).checked(for: command)) }
        catch let error as GuardError { return .failure(error) }
        catch { return .failure(.io(error.localizedDescription)) }
    }
}

extension String {
    fileprivate var nonEmpty: String? { isEmpty ? nil : self }
}
