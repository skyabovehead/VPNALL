import Combine
import Foundation
import GuardCore
import ProxyRelay
import os

/// Посредник, каким его видит экран. В тестах подставной.
public protocol ProxyRelaying: AnyObject, Sendable {
    func begin() async throws
    func stop()
}

extension ProxyRelay: ProxyRelaying {
    public func begin() async throws { try await start() }
}

/// Прокси владельца поверх VPN.
///
/// Порядок важен: посредник запускается раньше, чем система начнёт посылать к нему программы, и останавливается позже.
/// Иначе программы остались бы без сети.
@MainActor
public final class ProxyModel: ObservableObject {
    public enum Work: Equatable, Sendable { case checking, turningOn, turningOff }

    @Published public private(set) var saved: ProxySettings?
    /// Чего хочет владелец. Переживает перезапуск приложения.
    @Published public private(set) var isWanted: Bool { didSet { preferences.set(isWanted, forKey: Self.wantedKey) } }
    @Published public private(set) var work: Work?
    @Published public private(set) var problem: String?
    /// Прокси перестал отвечать уже во время работы.
    @Published public private(set) var failure: ProxyFailure?
    @Published public private(set) var isEditing = false
    @Published public var draft = ProxyDraft()

    static let wantedKey = "proxyWanted", savedKey = "proxySaved"
    static let retryDelay: TimeInterval = 15

    private let model: GuardModel
    private let store: any ProxyStoring
    private let preferences: UserDefaults
    private let check: @Sendable (ProxySettings) async -> ProxyFailure?
    private let makeRelay: (ProxySettings, @escaping @Sendable (ProxyFailure?) -> Void) -> any ProxyRelaying
    private var relay: (any ProxyRelaying)?
    private var activity: (any NSObjectProtocol)?
    private var subscription: AnyCancellable?
    /// Включение попросил человек: сначала проверить прокси, а при неудаче вернуть переключатель.
    private var isAsked = false
    private var isQuitting = false
    private var retryAt: TimeInterval = 0

    public init(model: GuardModel, store: any ProxyStoring = ProxyKeychain(), preferences: UserDefaults = .standard,
                check: @escaping @Sendable (ProxySettings) async -> ProxyFailure? = { await ProxyRelay.check($0) },
                makeRelay: @escaping (ProxySettings, @escaping @Sendable (ProxyFailure?) -> Void) -> any ProxyRelaying = { ProxyRelay($0, report: $1) }) {
        self.model = model
        self.store = store
        self.preferences = preferences
        self.check = check
        self.makeRelay = makeRelay
        isWanted = preferences.bool(forKey: Self.wantedKey)
        // Без сохранённого прокси Связку ключей не трогаем: она могла бы спросить разрешение ни с того ни с сего.
        if preferences.bool(forKey: Self.savedKey) {
            do { saved = try store.load() } catch { problem = Self.keychainProblem }
        }
        // sink срабатывает до того, как значение изменится, поэтому смотрим на него в следующем такте.
        subscription = model.$ui.sink { [weak self] _ in Task { @MainActor in await self?.sync() } }
    }

    // MARK: - Что показать

    /// В демо прокси нет: он настоящий и меняет настройки сети.
    public var isAvailable: Bool { model.ui.source == .live && model.ui.installation == .ready }

    public var subtitle: String {
        guard let saved else { return "" }
        switch work {
        case .checking: return "Проверяю прокси…"
        case .turningOn: return "Включаю…"
        case .turningOff: return "Выключаю…"
        case nil: break
        }
        guard isWanted else { return "Выключен, \(saved.address)" }
        if relay != nil, model.ui.status?.proxy == .on { return "\(saved.kind.title), \(saved.address)" }
        return model.ui.status?.mode == .tunnel ? "Включаю…" : "Включится вместе с VPN"
    }

    /// Что не так, вместе с советом. nil, если всё в порядке.
    public var notice: String? {
        if let problem { return problem }
        guard isWanted, model.ui.status?.mode == .tunnel, let failure else { return nil }
        return Self.explain(failure) + " Сайты не откроются, пока прокси не заработает или ты его не выключишь."
    }

    // MARK: - Действия

    public func edit() {
        draft = saved.map(ProxyDraft.init) ?? ProxyDraft()
        problem = nil
        isEditing = true
    }

    public func cancelEditing() {
        isEditing = false
        problem = nil
        draft = ProxyDraft()
    }

    public func save() async {
        guard work == nil else { return }
        draft.spreadAddress()
        let settings: ProxySettings
        do throws(ProxySettings.Problem) { settings = try draft.settings() } catch {
            problem = switch error {
            case .host: "Проверь адрес: нужен IP или имя, без пробелов."
            case .port: "Проверь порт: нужно число от 1 до 65535."
            case .login: draft.kind == .socks5 && !draft.user.isEmpty && draft.password.isEmpty
                ? "Для SOCKS5 с логином нужен и пароль." : "Проверь логин и пароль."
            }
            return
        }
        do { try store.save(settings) } catch { problem = "Связка ключей не сохранила прокси. Повтори и разреши доступ."; return }
        preferences.set(true, forKey: Self.savedKey)
        saved = settings
        cancelEditing()
        // Старый посредник входит со старым паролем.
        stopRelay()
        await turnOn()
    }

    public func turnOn() async {
        guard saved != nil, work == nil else { return }
        problem = nil
        isAsked = true
        isWanted = true
        retryAt = 0
        await sync()
    }

    public func turnOff() async {
        guard work == nil else { return }
        problem = nil
        isAsked = false
        isWanted = false
        retryAt = 0
        await sync()
    }

    /// Удаляет и пароль. Сначала прокси должен быть выключен на самом деле.
    public func remove() async {
        await turnOff()
        guard work == nil, relay == nil, model.ui.status?.proxy != .on else {
            problem = problem ?? "Сначала нужно выключить прокси."
            return
        }
        do { try store.delete() } catch { problem = "Связка ключей не удалила прокси."; return }
        preferences.set(false, forKey: Self.savedKey)
        saved = nil
        cancelEditing()
    }

    /// Перед выходом из приложения: без посредника программы остались бы без сети. Желание владельца не забываем.
    public func quit() async {
        isQuitting = true
        while work != nil { try? await Task.sleep(for: .milliseconds(50)) }
        if relay != nil || model.ui.status?.proxy == .on { _ = await model.proxy(.proxyOff) }
        stopRelay()
    }

    // MARK: - Согласование

    /// Приводит посредника и настройку macOS к тому, чего хочет владелец. Вызывается после каждого опроса службы.
    func sync() async {
        guard work == nil, !isQuitting, isAvailable, model.ui.running == nil else { return }
        guard model.ui.refreshError == nil, !model.ui.isStale, let status = model.ui.status, model.ui.now >= retryAt else { return }
        if isWanted, let saved {
            guard status.mode == .tunnel, status.indicator == .closed else { return }
            switch status.proxy {
            case .on where relay != nil: (isAsked, problem) = (false, nil)
            case nil: fail("Установленная защита не умеет включать прокси. Обнови vpn-guard и мост.")
            case .other: fail("В настройках сети macOS уже стоит другой прокси. Выключи его и повтори.")
            case .on, .off: await apply(saved)
            }
        } else if status.proxy == .on || relay != nil {
            // Без сети macOS не показывает прокси, хотя в настройках он есть. Поэтому свой убираем всегда командой.
            await withdraw()
        }
    }

    private func apply(_ settings: ProxySettings) async {
        defer { work = nil }
        if isAsked {
            work = .checking
            if let failure = await check(settings) {
                fail(failure == .siteRefused ? "Прокси отвечает, но сайты не открывает." : Self.explain(failure))
                return
            }
        }
        work = .turningOn
        if relay == nil {
            let relay = makeRelay(settings, watch())
            guard await Self.begin(relay) else {
                fail("Порт \(ProxyRelay.port) на этом Mac занят другой программой.")
                return
            }
            self.relay = relay
            // Без этого macOS притормаживала бы приложение без окон, а с ним и весь интернет.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Прокси")
        }
        if model.ui.status?.proxy != .on, let error = await model.proxy(.proxyOn) {
            fail([error.message, error.hint].compactMap(\.self).joined(separator: ". "))
            return
        }
        problem = nil
        isAsked = false
    }

    private func withdraw() async {
        work = .turningOff
        defer { work = nil }
        if let error = await model.proxy(.proxyOff) {
            // Посредник остаётся: пока настройка ведёт к нему, без него не было бы сети.
            problem = [error.message, error.hint].compactMap(\.self).joined(separator: ". ")
            retryAt = model.ui.now + Self.retryDelay
            return
        }
        problem = nil
        stopRelay()
    }

    private func fail(_ text: String) {
        problem = text
        retryAt = model.ui.now + Self.retryDelay
        guard isAsked else { return }
        isAsked = false
        isWanted = false
        if model.ui.status?.proxy != .on { stopRelay() }
    }

    private func stopRelay() {
        relay?.stop()
        relay = nil
        failure = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    /// Порт только что остановленного посредника освобождается не мгновенно.
    private static func begin(_ relay: any ProxyRelaying) async -> Bool {
        for attempt in 0..<10 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(200)) }
            if (try? await relay.begin()) != nil { return true }
        }
        return false
    }

    /// Соединений сотни в секунду, а экрану важна только перемена.
    private func watch() -> @Sendable (ProxyFailure?) -> Void {
        let health = OSAllocatedUnfairLock(initialState: ProxyHealth(at: MonotonicClock.now()))
        return { [weak self] failure in
            guard health.withLock({ $0.note(failure, at: MonotonicClock.now()) }) else { return }
            Task { @MainActor in self?.failure = failure }
        }
    }

    static let keychainProblem = "Связка ключей не отдала пароль прокси. Открой настройки прокси и сохрани его заново."

    static func explain(_ failure: ProxyFailure) -> String {
        switch failure {
        case .unreachable, .silent: "Прокси не отвечает."
        case .badLogin: "Прокси не принял логин или пароль."
        case .notAProxy: "Ответ не похож на прокси. Проверь адрес, порт и вид: HTTP или SOCKS5."
        case .siteRefused: "Прокси не открывает сайты."
        }
    }
}

/// Когда говорить, что прокси сломан. Страница может разом обратиться к десятку мёртвых адресов, и это не повод.
struct ProxyHealth: Sendable {
    static let failures = 3
    static let silence: TimeInterval = 45
    private var count = 0
    private var goodAt: TimeInterval
    private var isShown = false

    init(at time: TimeInterval) { goodAt = time }

    /// true, если на экране должно что-то измениться.
    mutating func note(_ failure: ProxyFailure?, at time: TimeInterval) -> Bool {
        if failure == nil || failure == .siteRefused { (count, goodAt) = (0, time) } else { count += 1 }
        // Молчание доказывает поломку, только если давно не было ни одного удачного соединения.
        let isBroken = count >= Self.failures && (isShown || failure != .silent || time - goodAt >= Self.silence)
        defer { isShown = isBroken }
        return isShown != isBroken
    }
}
