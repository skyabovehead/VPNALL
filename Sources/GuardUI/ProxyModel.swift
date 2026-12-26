import Combine
import Foundation
import GuardCore
import ProxyRelay
import os

/// Посредник, каким его видит экран. В тестах подставной.
public protocol ProxyRelaying: AnyObject, Sendable {
    func begin() async throws
    func stop()
    var traffic: Traffic { get }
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

    @Published public private(set) var proxies: [SavedProxy] = []
    /// Прокси, к которому подключаются. Остальные ждут в списке. Переживает перезапуск приложения.
    @Published public private(set) var selectedID: UUID? { didSet { preferences.set(selectedID?.uuidString, forKey: Self.selectedKey) } }
    /// Чего хочет владелец. Переживает перезапуск приложения.
    @Published public private(set) var isWanted: Bool { didSet { preferences.set(isWanted, forKey: Self.wantedKey) } }
    @Published public private(set) var work: Work?
    /// Новый прокси, пока его проверяют, а работает ещё прежний. Записывать его рано: выход посреди проверки сделал бы его выбранным.
    @Published private var candidateID: UUID?
    /// Почему не вышло. `isOwn`: приложение пробовало само, и удачная попытка это отменяет. Ответ человеку остаётся до его следующего действия.
    @Published private var trouble: Phrase? { didSet { (troubleAt, isOwn) = (model.ui.now, false) } }
    private var troubleAt: TimeInterval = 0, isOwn = false
    /// Настройка macOS не убралась. Отдельно: уберётся - и на экран вернётся прежняя причина.
    @Published private var withdrawal: Phrase?
    /// Прокси перестал отвечать уже во время работы.
    @Published public private(set) var failure: ProxyFailure?
    @Published public private(set) var isEditing = false
    /// nil, если в форме новый прокси.
    @Published public private(set) var editedID: UUID?
    @Published public var draft = ProxyDraft()

    static let wantedKey = "proxyWanted", selectedKey = "proxySelected"
    /// Есть, пока прокси прежней версии лежит в Связке ключей.
    static let oldKey = "proxySaved"
    static let retryDelay: TimeInterval = 15
    /// Сколько держать на экране, почему не вышло перейти на другой прокси, когда прежний работает.
    static let troubleTime: TimeInterval = 60
    static let quitPause: Duration = .milliseconds(300)

    private let model: GuardModel
    private let store: any ProxyStoring
    private let old: any OldProxyStoring
    private let preferences: UserDefaults
    private let check: @Sendable (ProxySettings) async -> ProxyFailure?
    private let makeRelay: (ProxySettings, @escaping @Sendable (ProxyFailure?) -> Void) -> any ProxyRelaying
    private var relay: (any ProxyRelaying)?
    /// С чем запущен посредник. Запись в списке могли с тех пор изменить.
    private var running: ProxySettings?
    private var activity: (any NSObjectProtocol)?
    private var subscription: AnyCancellable?
    /// Включение попросил человек: сначала проверить прокси, а при неудаче вернуть переключатель.
    private var isAsked = false
    /// Новый прокси уже ответил, пока ещё работал прежний.
    private var isChecked = false
    private var isQuitting = false
    private var shown = ""
    private var retryAt: TimeInterval = 0

    public init(model: GuardModel, store: any ProxyStoring = ProxyFile(), old: any OldProxyStoring = ProxyKeychain(),
                preferences: UserDefaults = .standard,
                check: @escaping @Sendable (ProxySettings) async -> ProxyFailure? = { await ProxyRelay.check($0) },
                makeRelay: @escaping (ProxySettings, @escaping @Sendable (ProxyFailure?) -> Void) -> any ProxyRelaying = { ProxyRelay($0, report: $1) }) {
        self.model = model
        self.store = store
        self.old = old
        self.preferences = preferences
        self.check = check
        self.makeRelay = makeRelay
        isWanted = preferences.bool(forKey: Self.wantedKey)
        do { proxies = try store.load() } catch {
            trouble = Phrase { tr("Список прокси не прочитан. Добавь прокси заново.", "The proxy list could not be read. Add your proxies again.") }
        }
        selectedID = preferences.string(forKey: Self.selectedKey).flatMap(UUID.init)
        if preferences.bool(forKey: Self.oldKey) { moveFromKeychain() }
        if current == nil { selectedID = proxies.first?.id }
        if isWanted, current?.settings == nil {
            isWanted = false
            // Наблюдатель свойства внутри init не срабатывает.
            preferences.set(false, forKey: Self.wantedKey)
            if current != nil { trouble = Phrase { Self.passwordNeeded } }
        }
        // sink срабатывает до того, как значение изменится, поэтому смотрим на него в следующем такте.
        subscription = model.$ui.sink { [weak self] _ in Task { @MainActor in self?.announce(); await self?.sync() } }
    }

    /// Слова на экране зависят и от ответов службы, а экран следит только за этой моделью.
    private func announce() {
        let now = "\(isConnected) \(subtitle)"
        if now != shown { shown = now; objectWillChange.send() }
    }

    // MARK: - Что показать

    public var current: SavedProxy? { proxies.first { $0.id == candidateID ?? selectedID } }

    /// Без защиты и моста прокси включить некому.
    public var isAvailable: Bool { model.ui.installation == .ready && !isExcluded }
    /// Когда через VPN идут все профили, прокси одного из них им мешал бы.
    public var isExcluded: Bool { model.ui.status?.profileMode == .all }

    public var problem: String? { (withdrawal ?? trouble)?.text }

    public var isConnected: Bool { work == nil && isWanted && isInUse && isFresh && running == current?.settings && model.ui.status?.mode == .tunnel }
    /// Программы сейчас ходят через нашего посредника.
    private var isInUse: Bool { relay != nil && model.ui.status?.proxy == .on }
    /// Старому ответу службы верить нельзя: настройку могли уже убрать.
    private var isFresh: Bool { model.ui.refreshError == nil && !model.ui.isStale }

    /// VPN работает, и это подтверждено: только тогда можно включать прокси или менять один на другой.
    private var isReady: Bool {
        model.ui.installation == .ready && model.ui.running == nil && isFresh && !isExcluded && model.ui.status?.mode == .tunnel && model.ui.status?.indicator == .closed
    }

    /// nil, если посредник не работает.
    public var traffic: Traffic? { relay?.traffic }

    public var subtitle: String {
        guard let current else { return "" }
        switch work {
        case .checking: return tr("Проверяю прокси…", "Checking the proxy…")
        case .turningOn: return tr("Включаю…", "Turning on…")
        case .turningOff: return tr("Выключаю…", "Turning off…")
        case nil: break
        }
        if isExcluded { return tr("Не работает, пока через VPN идут все профили", "Unavailable while all accounts use the VPN") }
        // Посредник ещё нужен программам: настройку macOS убрать не вышло.
        guard isWanted else { return isInUse ? tr("Ещё не выключен, повторю сам", "Not off yet, will retry automatically") : tr("Выключен, \(current.address)", "Off, \(current.address)") }
        if isConnected { return "\(current.kind.title), \(current.address)" }
        guard isFresh else { return tr("Состояние неизвестно, жду ответа службы", "State unknown, waiting for the service") }
        return model.ui.status?.mode == .tunnel ? tr("Включаю…", "Turning on…") : tr("Включится вместе с VPN", "Turns on with the VPN")
    }

    /// Что не так, вместе с советом. nil, если всё в порядке.
    public var notice: String? {
        if let problem { return problem }
        guard isWanted, model.ui.status?.mode == .tunnel, let failure else { return nil }
        return Self.explain(failure) + tr(" Сайты не откроются, пока прокси не заработает или ты его не выключишь.",
                        " Sites will not open until the proxy works again or you turn it off.")
    }

    // MARK: - Действия

    /// Без номера: новый прокси.
    public func edit(_ id: UUID? = nil) {
        let proxy = proxies.first { $0.id == id }
        draft = proxy.map(ProxyDraft.init) ?? ProxyDraft()
        editedID = proxy?.id
        trouble = nil
        isEditing = true
    }

    public func cancelEditing() {
        isEditing = false
        editedID = nil
        trouble = nil
        draft = ProxyDraft()
    }

    public func save(connect: Bool) async {
        guard work == nil else { return }
        draft.spreadAddress()
        let settings: ProxySettings
        do throws(ProxySettings.Problem) { settings = try draft.settings() } catch {
            let isPasswordMissing = draft.kind == .socks5 && !draft.user.isEmpty && draft.password.isEmpty
            trouble = Phrase {
                switch error {
                case .host: tr("Проверь адрес: нужен IP или имя, без пробелов.", "Check the address: it must be an IP or a name, without spaces.")
                case .port: tr("Проверь порт: нужно число от 1 до 65535.", "Check the port: it must be a number from 1 to 65535.")
                case .login where isPasswordMissing: tr("Для SOCKS5 с логином нужен и пароль.", "SOCKS5 with a username also needs a password.")
                case .secure: tr("Прокси с адресом https:// не поддерживается: пароль ушёл бы без шифрования. Возьми у продавца HTTP или SOCKS5.",
                                 "Proxies with an https:// address are not supported: the password would be sent unencrypted. Ask the seller for HTTP or SOCKS5.")
                case .login: tr("Проверь логин и пароль.", "Check the username and password.")
                }
            }
            return
        }
        let proxy = SavedProxy(id: editedID ?? UUID(), settings, remembersPassword: draft.remembersPassword)
        // Работающее подключение не трогаем, пока новые данные не проверены. Не изменились они - и заново входить незачем.
        let isWorking = proxy.id == selectedID && isWanted && isInUse, isSame = isWorking && running == settings
        if isWorking, !isSame {
            let problem = await probe(settings)
            guard !isQuitting else { return }
            if let problem {
                trouble = Phrase { problem.text + tr(" Работает прежнее подключение. Чтобы сохранить без проверки, сначала отключи прокси.",
                                                     " The previous connection still works. To save without checking, disconnect the proxy first.") }
                return
            }
        }
        var list = proxies
        if let index = list.firstIndex(where: { $0.id == proxy.id }) { list[index] = proxy } else { list.append(proxy) }
        guard keep(list) else { return }
        if selectedID == nil { selectedID = proxy.id }
        cancelEditing()
        if preferences.bool(forKey: Self.oldKey) { forgetKeychain() }
        // Работающий посредник входит со старым паролем.
        if !isSame, connect || (proxy.id == selectedID && isWanted) { await start(proxy.id, isChecked: isWorking) }
    }

    /// Проверка нового прокси, пока прежний ещё работает. nil, если он отвечает.
    private func probe(_ settings: ProxySettings) async -> Phrase? {
        work = .checking
        defer { work = nil }
        if let failure = await check(settings) { return Phrase { Self.explainCheck(failure) } }
        // Остановить прежний без VPN значило бы оставить программы без посредника: новый без VPN не запустится.
        return isReady ? nil : Phrase { tr("Пока шла проверка, VPN отключился или изменился.", "The VPN disconnected or changed during the check.") }
    }

    /// Подключиться к прокси из списка. Прежний при этом отключается.
    public func connect(_ id: UUID) async {
        guard work == nil, id != selectedID || !isWanted else { return }
        await start(id)
    }

    private func start(_ id: UUID, isChecked: Bool = false) async {
        guard let proxy = proxies.first(where: { $0.id == id }) else { return }
        guard let settings = proxy.settings else { return askPassword(id) }
        trouble = nil
        // Важно, с чем посредник запущен, а не что записано в списке: после неудачного отключения запись могли изменить.
        let isReplacing = isInUse && running != settings
        if isReplacing, !isChecked {
            candidateID = id
            let problem = await probe(settings)
            candidateID = nil
            if let problem {
                // Остановить прежний раньше значило бы оставить программы без сети, а порт - любому желающему.
                let isKept = isWanted
                trouble = Phrase { problem.text + (isKept ? tr(" Остался прежний прокси.", " The previous proxy is still in use.") : "") }
                return
            }
        }
        guard !isQuitting else { return }
        selectedID = id
        if isReplacing { stopRelay() }
        (self.isChecked, isAsked, isWanted, retryAt) = (isReplacing, true, true, 0)
        await sync()
        // Включить не вышло, а настройка ведёт к посреднику, которого уже нет: убираем её сразу.
        if !isWanted, model.ui.status?.proxy == .on { await sync() }
        self.isChecked = false
    }

    private func askPassword(_ id: UUID) {
        edit(id)
        trouble = Phrase { Self.passwordNeeded }
    }

    /// false, если список не записан: тогда и на экране он прежний.
    private func keep(_ list: [SavedProxy]) -> Bool {
        do { try store.save(list) } catch {
            trouble = Phrase { tr("Список прокси не сохранён. Проверь, есть ли место на диске, и повтори.",
                                  "The proxy list was not saved. Check that the disk has free space and try again.") }
            return false
        }
        proxies = list
        return true
    }

    /// Прежняя версия хранила один прокси в Связке ключей. Пароль остаётся в памяти до выхода из приложения.
    private func moveFromKeychain() {
        do {
            if let settings = try old.load() {
                let proxy = SavedProxy(settings, remembersPassword: false)
                guard keep(proxies + [proxy]) else { return }
                selectedID = proxy.id
                preferences.set(proxy.id.uuidString, forKey: Self.selectedKey)
            }
        } catch {
            trouble = Phrase { tr("Прежний прокси остался в Связке ключей: macOS его не отдала. Добавь его заново, старая запись удалится.",
                                  "The previous proxy is still in the Keychain: macOS did not return it. Add it again and the old entry will be deleted.") }
            return
        }
        forgetKeychain()
    }

    private func forgetKeychain() {
        do { try old.delete() } catch {
            trouble = Phrase { tr("Старая запись «VPNALL прокси» осталась в Связке ключей. Её можно удалить в приложении «Связка ключей».",
                                  "The old “VPNALL прокси” entry is still in the Keychain. You can delete it in the Keychain Access app.") }
        }
        preferences.set(false, forKey: Self.oldKey)
    }

    public func turnOn() async {
        guard let current, work == nil, !isExcluded else { return }
        await start(current.id)
    }

    public func turnOff() async {
        guard work == nil else { return }
        (trouble, withdrawal) = (nil, nil)
        isAsked = false
        isWanted = false
        retryAt = 0
        await sync()
    }

    /// Удаляет вместе с паролем. Работающий прокси сначала должен быть выключен на самом деле.
    public func remove(_ id: UUID) async {
        guard work == nil else { return }
        if id == selectedID {
            await turnOff()
            guard work == nil, relay == nil, model.ui.status?.proxy != .on else {
                trouble = Phrase { tr("Сначала нужно выключить прокси.", "Turn the proxy off first.") }
                return
            }
        }
        guard keep(proxies.filter { $0.id != id }) else { return }
        if id == selectedID { selectedID = proxies.first?.id }
        if id == editedID { cancelEditing() }
    }

    /// Перед выходом из приложения: без посредника программы остались бы без сети. Желание владельца не забываем.
    public func quit() async {
        isQuitting = true
        // Проверку не ждём: после неё уже ничего не включится.
        while let work, work != .checking { try? await Task.sleep(for: .milliseconds(50)) }
        // Мост может быть занят сменой страны или окном пароля. Сколько ждать, решает тот, кто закрывает приложение.
        while relay != nil || model.ui.status?.proxy == .on, !Task.isCancelled {
            guard case .rejected(let reason) = await model.proxy(.proxyOff), reason == .busy || reason == .stillRunning else { break }
            try? await Task.sleep(for: Self.quitPause)
        }
        stopRelay()
    }

    // MARK: - Согласование

    /// Приводит посредника и настройку macOS к тому, чего хочет владелец. Вызывается после каждого опроса службы.
    func sync() async {
        guard work == nil, !isQuitting, model.ui.installation == .ready, model.ui.running == nil else { return }
        guard model.ui.refreshError == nil, !model.ui.isStale, let status = model.ui.status, model.ui.now >= retryAt else { return }
        // Без защиты посредник входил бы на прокси мимо VPN. Желание включить его остаётся.
        if relay != nil, status.proxy != .on, isExcluded || status.switchedOff || status.mode == .open { stopRelay() }
        if isWanted, !isExcluded, let settings = current?.settings {
            guard isReady else { return }
            switch status.proxy {
            case .on where relay != nil && running == settings:
                (isAsked, withdrawal) = (false, nil)
                if trouble != nil, isOwn || model.ui.now - troubleAt > Self.troubleTime { trouble = nil }
            case nil: fail(tr("Защита не сообщила, включён ли прокси. Повтори через минуту. Не помогло - обнови защиту и мост.",
                        "The protection did not say whether a proxy is on. Try again in a minute. If that does not help, update the protection and the bridge."))
            case .other: fail(tr("В настройках сети macOS уже стоит другой прокси. Выключи его и повтори.",
                        "A different proxy is already set in macOS network settings. Turn it off and try again."))
            case .on, .off: await apply(settings)
            }
        } else if status.proxy == .on || relay != nil {
            // Без сети macOS не показывает прокси, хотя в настройках он есть. Поэтому свой убираем всегда командой.
            await withdraw()
        }
    }

    private func apply(_ settings: ProxySettings) async {
        defer { work = nil }
        if isAsked, !isChecked {
            work = .checking
            // Приложение закроют посреди проверки - при следующем запуске непроверенный прокси сам не включится.
            preferences.set(false, forKey: Self.wantedKey)
            let failure = await check(settings)
            guard !isQuitting else { return }
            preferences.set(isWanted, forKey: Self.wantedKey)
            if let failure {
                fail(Self.explainCheck(failure))
                return
            }
            // Пока шла проверка, всё могло измениться. Желание остаётся, попытку повторит следующий опрос.
            guard isReady, model.ui.status?.proxy == .on || model.ui.status?.proxy == .off else { return }
        }
        if relay != nil, running != settings { stopRelay() }
        work = .turningOn
        if relay == nil {
            let relay = makeRelay(settings, watch())
            guard await Self.begin(relay) else {
                fail(tr("Порт \(ProxyRelay.port) на этом Mac занят другой программой.",
                        "Port \(ProxyRelay.port) on this Mac is used by another program."))
                return
            }
            (self.relay, running) = (relay, settings)
            // Без этого macOS притормаживала бы приложение без окон, а с ним и весь интернет.
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Прокси")
        }
        if model.ui.status?.proxy != .on, let error = await model.proxy(.proxyOn) {
            fail(Self.explain(error))
            return
        }
        (trouble, withdrawal) = (nil, nil)
        isAsked = false
    }

    private func withdraw() async {
        work = .turningOff
        defer { work = nil }
        if let error = await model.proxy(.proxyOff) {
            // Посредник остаётся: пока настройка ведёт к нему, без него не было бы сети.
            withdrawal = Phrase { Self.explain(error) }
            retryAt = model.ui.now + Self.retryDelay
            return
        }
        withdrawal = nil
        stopRelay()
    }

    private func fail(_ text: @autoclosure () -> String) {
        trouble = Phrase(text)
        isOwn = !isAsked
        retryAt = isAsked && model.ui.status?.proxy == .on ? 0 : model.ui.now + Self.retryDelay
        guard isAsked else { return }
        isAsked = false
        isWanted = false
        if model.ui.status?.proxy != .on { stopRelay() }
    }

    private func stopRelay() {
        relay?.stop()
        (relay, running) = (nil, nil)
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

    private static var passwordNeeded: String {
        tr("Введи пароль прокси, чтобы подключиться: он не сохранялся. Пока сайты видят адрес VPN.",
           "Enter the proxy password to connect: it was not saved. For now sites see the VPN's address.")
    }

    private static func explain(_ error: GuardError) -> String { [error.message, error.hint].compactMap(\.self).joined(separator: ". ") }

    private static func explainCheck(_ failure: ProxyFailure) -> String {
        failure == .siteRefused ? tr("Прокси отвечает, но сайты не открывает.", "The proxy answers but does not open sites.") : explain(failure)
    }

    static func explain(_ failure: ProxyFailure) -> String {
        switch failure {
        case .unreachable, .silent: tr("Прокси не отвечает.", "The proxy is not answering.")
        case .badLogin: tr("Прокси не принял логин или пароль.", "The proxy did not accept the username or password.")
        case .notAProxy:
            tr("Ответ не похож на прокси. Проверь адрес, порт и вид: HTTP или SOCKS5.",
               "The answer does not look like a proxy. Check the address, port and type: HTTP or SOCKS5.")
        case .siteRefused: tr("Прокси не открывает сайты.", "The proxy does not open sites.")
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
