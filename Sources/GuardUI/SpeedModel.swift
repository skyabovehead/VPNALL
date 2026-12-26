import Combine
import Foundation
import GuardCore
import ProxyRelay

/// Мегабиты в секунду.
public struct SpeedRate: Equatable, Sendable {
    public var down, up: Double
    public init(down: Double, up: Double) { (self.down, self.up) = (down, up) }

    static func text(_ value: Double) -> String {
        let text = value >= 9.95 ? String(Int(value.rounded())) : value < 0.05 ? "0" : String(format: "%.1f", value)
        return tr(text.replacingOccurrences(of: ".", with: ","), text)
    }
    static var unit: String { tr("Мбит/с", "Mbps") }
}

/// Скорость по двум последним секундам: от одной отметки к другой она слишком скачет.
struct SpeedMeter {
    static let marks = 3
    private var list: [(time: TimeInterval, traffic: Traffic)] = []
    private var source = ""

    /// nil, пока отметка одна или счёт начался заново.
    mutating func add(_ traffic: Traffic?, from source: String, at time: TimeInterval) -> SpeedRate? {
        guard let traffic else { list = []; return nil }
        if source != self.source || list.last.map({ traffic.down < $0.traffic.down || traffic.up < $0.traffic.up || time - $0.time > 5 }) == true { list = [] }
        self.source = source
        list = (list + [(time, traffic)]).suffix(Self.marks)
        guard let first = list.first, time > first.time else { return nil }
        let rate = { (now: UInt64, was: UInt64) in Double(now - was) * 8 / 1_000_000 / (time - first.time) }
        return SpeedRate(down: rate(traffic.down, first.traffic.down), up: rate(traffic.up, first.traffic.up))
    }
}

public struct SpeedResult: Identifiable, Equatable, Sendable {
    public let route: SpeedRoute
    /// Для прокси его адрес. Сервер VPN есть у обоих: прокси идёт поверх него.
    public let server: ServerName?
    public let address: String?
    public let numbers: SpeedNumbers
    public let date: Date
    public var id: String { "\(server?.code ?? "") \(address ?? "")" }
}

/// Скорость интернета: сейчас, по счётчикам Mac, и замер по кнопке.
@MainActor
public final class SpeedModel: ObservableObject {
    public struct Progress: Equatable, Sendable { public var route: SpeedRoute, step: SpeedStep }
    static let resultLimit = 8

    /// Весь интернет через VPN. nil: не через VPN или ещё не посчитано.
    @Published public private(set) var vpn: SpeedRate?
    /// Часть этого трафика, которая идёт через прокси.
    @Published public private(set) var proxied: SpeedRate?
    @Published public private(set) var progress: Progress?
    /// Последний замер каждого сервера и прокси, свежий VPN сверху. До выхода из приложения.
    @Published public private(set) var results: [SpeedResult] = []
    @Published private var trouble: Phrase?
    public var problem: String? { trouble?.text }

    private let model: GuardModel
    private let proxy: ProxyModel
    private let read: (String) -> InterfaceTraffic?
    private let clock: () -> TimeInterval
    public typealias Measure = @Sendable (SpeedRoute, @escaping @Sendable (SpeedStep) -> Void) async throws -> SpeedNumbers
    private let measure: Measure
    private var tunnelMeter = SpeedMeter(), cardMeter = SpeedMeter(), proxyMeter = SpeedMeter()
    private var task: Task<SpeedNumbers, any Error>?
    private var server: ServerName?
    /// Прокси, который был включён в начале замера.
    private var measured: SavedProxy?

    public convenience init(model: GuardModel, proxy: ProxyModel) {
        self.init(model: model, proxy: proxy, read: InterfaceTraffic.read, clock: MonotonicClock.uptime) { try await SpeedProbe().measure($0, $1) }
    }

    init(model: GuardModel, proxy: ProxyModel, read: @escaping (String) -> InterfaceTraffic?, clock: @escaping () -> TimeInterval, measure: @escaping Measure) {
        self.model = model
        self.proxy = proxy
        self.read = read
        self.clock = clock
        self.measure = measure
    }

    /// Интернет сейчас идёт через VPN, и это подтверждено.
    public var isThroughVPN: Bool { model.ui.indicator == .closed && model.ui.status?.mode == .tunnel }
    public var hasProxy: Bool { proxy.isConnected }
    public var canStart: Bool { progress == nil && isThroughVPN && model.ui.running == nil && proxy.work == nil }

    /// Вызывается раз в секунду.
    public func tick() {
        if progress != nil, !canGoOn { stop(Phrase { tr("Подключение изменилось, замер остановлен.", "The connection changed, so the test was stopped.") }) }
        let isSeen = model.isVisible && isThroughVPN, now = clock(), tunnel = model.ui.status?.vpnInterface ?? ""
        let counters = isSeen ? read(tunnel) : nil
        let inside = tunnelMeter.add(counters?.tunnel, from: tunnel, at: now), outside = cardMeter.add(counters?.cards, from: tunnel, at: now)
        // Прямой выход перекрыт, поэтому через туннель не может пройти больше, чем через карту. Меньшее из двух и есть правда.
        let all = inside.flatMap { inside in outside.map { SpeedRate(down: min(inside.down, $0.down), up: min(inside.up, $0.up)) } }
        let part = proxyMeter.add(isSeen && proxy.isConnected ? proxy.traffic : nil, from: "", at: now)
        if vpn != all { vpn = all }
        if proxied != part { proxied = part }
    }

    /// Посреди замера: молчание службы не повод бросать, а другой сервер или снятая защита повод.
    private var canGoOn: Bool {
        guard model.ui.running == nil, let status = model.ui.status, status.mode == .tunnel, status.server == server else { return false }
        return progress?.route != .proxy || proxy.isConnected && proxy.current == measured
    }

    /// Подключение могло смениться, а опрос ещё не прошёл: чужое число хуже, чем никакого. Поэтому ждём нового ответа службы.
    private func isStillThere() async -> Bool {
        let before = model.ui.statusAt
        for attempt in 0..<10 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(300)) }
            await model.refresh()
            if model.ui.refreshError != nil || model.ui.statusAt != before { break }
        }
        return model.ui.statusAt != before && isThroughVPN && canGoOn
    }

    /// Сначала VPN, потом прокси, если он включён. Не разом: они мешали бы друг другу.
    public func start() async {
        guard canStart else { return }
        trouble = nil
        (server, measured) = (model.ui.status?.server, proxy.current)
        defer { (progress, task) = (nil, nil) }
        for route in hasProxy ? [SpeedRoute.vpn, .proxy] : [.vpn] {
            progress = Progress(route: route, step: .delay)
            guard canGoOn else { return }
            let address = route == .proxy ? measured?.address : nil
            let task = Task { [measure, weak self] in
                try await measure(route) { step in Task { @MainActor in self?.show(step, of: route) } }
            }
            self.task = task
            do {
                let numbers = try await task.value
                let isSure = await isStillThere()
                guard !task.isCancelled else { return }
                guard isSure else {
                    let isSilent = model.ui.refreshError != nil
                    return stop(isSilent ? Phrase { tr("Служба не подтвердила, что VPN ещё работает, поэтому замер не засчитан.", "The service did not confirm that the VPN is still on, so the test does not count.") }
                        : Phrase { tr("Подключение изменилось, замер остановлен.", "The connection changed, so the test was stopped.") })
                }
                let result = SpeedResult(route: route, server: server, address: address, numbers: numbers, date: Date())
                var list = results.filter { $0.id != result.id }
                // Прокси сразу под своим VPN: так их и сравнивают.
                list.insert(result, at: route == .proxy ? min(1, list.count) : 0)
                results = Array(list.prefix(Self.resultLimit))
            } catch {
                guard !task.isCancelled else { return }
                trouble = route == .vpn
                    ? Phrase { tr("Замер через VPN не удался: сервер Apple не ответил. Повтори позже или смени страну.", "The VPN test failed: Apple's server did not answer. Try again later or change the country.") }
                    : Phrase { tr("Замер через прокси не удался: он не ответил или не пускает на сервер Apple.", "The proxy test failed: the proxy did not answer or does not allow Apple's server.") }
                return
            }
        }
    }

    public func stop() { stop(nil) }

    private func stop(_ reason: Phrase?) {
        guard let task, !task.isCancelled else { return }
        trouble = reason
        task.cancel()
    }

    /// Опоздавшая отметка прошлого шага не должна вернуть его на экран.
    private func show(_ step: SpeedStep, of route: SpeedRoute) {
        guard progress?.route == route, task?.isCancelled == false else { return }
        progress = Progress(route: route, step: step)
    }
}
