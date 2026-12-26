import Foundation
import GuardCore
import ProxyRelay
import os

public enum SpeedRoute: Equatable, Sendable { case vpn, proxy }

/// Мегабиты в секунду и миллисекунды.
public struct SpeedNumbers: Equatable, Sendable {
    public var down, up, delay: Double
    public init(down: Double, up: Double, delay: Double) { (self.down, self.up, self.delay) = (down, up, delay) }
}

public enum SpeedStep: Equatable, Sendable {
    case delay
    /// Скорость на этот миг, пока замер идёт.
    case down(Double), up(Double)
}

struct SpeedFailure: Error {}

/// Замер скорости: качает и отправляет данные на сервер Apple, тот же, которым пользуется networkQuality из macOS.
/// VPN и прокси проверяются одинаково, поэтому числа можно сравнивать.
struct SpeedProbe: Sendable {
    /// Предел данных на один замер. У прокси трафик обычно платный.
    struct Limit: Sendable {
        let down, up: Int
        static func of(_ route: SpeedRoute) -> Limit { route == .vpn ? Limit(down: 250_000_000, up: 50_000_000) : Limit(down: 50_000_000, up: 10_000_000) }
    }
    static let streams = 4

    var base = URL(string: "https://mensura.cdn-apple.com/api/v1/gm")!
    var relayPort = ProxyRelay.port
    var seconds: TimeInterval = 5
    /// Сколько ждать первых данных.
    var patience: TimeInterval = 10
    var limit: @Sendable (SpeedRoute) -> Limit = Limit.of

    func measure(_ route: SpeedRoute, _ report: @escaping @Sendable (SpeedStep) -> Void) async throws -> SpeedNumbers {
        report(.delay)
        let delay = try await self.delay(route), limit = limit(route)
        let down = try await flow(route, isUpload: false, limit.down) { report(.down($0)) }
        let up = try await flow(route, isUpload: true, limit.up) { report(.up($0)) }
        return SpeedNumbers(down: down, up: up, delay: delay)
    }

    func configuration(_ route: SpeedRoute) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        // Путь выбираем сами, а не берём из настроек macOS. Пустой словарь - без прокси.
        // Более новый proxyConfigurations здесь не годится: вместе со словарём он молча не действует, и замер ушёл бы мимо прокси.
        let proxy: [String: Any] = ["HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(relayPort),
                                    "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(relayPort)]
        configuration.connectionProxyDictionary = route == .proxy ? proxy : [:]
        configuration.timeoutIntervalForRequest = patience
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        // Без имени программы и языка: серверу они ни к чему, а язык macOS добавила бы сама.
        configuration.httpAdditionalHeaders = ["User-Agent": "speedtest", "Accept-Encoding": "identity", "Accept-Language": "*"]
        return configuration
    }

    /// Время ответа по уже открытому соединению. Берём среднее по порядку: один случайный затор его не портит.
    private func delay(_ route: SpeedRoute) async throws -> Double {
        let session = URLSession(configuration: configuration(route))
        defer { session.invalidateAndCancel() }
        var times: [Double] = []
        for attempt in 0..<6 {
            let start = MonotonicClock.uptime()
            let (_, response) = try await session.data(from: base.appending(path: "small"), delegate: NoRedirects())
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SpeedFailure() }
            // Первый запрос ещё и соединяется.
            if attempt > 0 { times.append((MonotonicClock.uptime() - start) * 1000) }
        }
        return times.sorted()[times.count / 2]
    }

    private func flow(_ route: SpeedRoute, isUpload: Bool, _ limit: Int, _ report: (Double) -> Void) async throws -> Double {
        var request = URLRequest(url: base.appending(path: isUpload ? "slurp" : "large"))
        if isUpload {
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let counter = StreamCounter(request, limit: limit, isUpload: isUpload)
        // Отдельные сессии: иначе всё ушло бы одним соединением, а страницы открываются несколькими.
        let sessions = (0..<Self.streams).map { _ in URLSession(configuration: configuration(route), delegate: counter, delegateQueue: nil) }
        defer { counter.stop(); for session in sessions { session.invalidateAndCancel() } }
        var window = SpeedWindow()
        let start = MonotonicClock.uptime()
        // Всё могло уложиться в первый же опрос: без начальной отметки скорость вышла бы нулевой.
        window.add(0, at: start)
        for session in sessions { counter.begin(session) }
        while true {
            try await Task.sleep(for: .milliseconds(50))
            let (bytes, isBroken, isSpent, isOver) = counter.read(), now = MonotonicClock.uptime()
            window.add(bytes, at: now)
            guard !isBroken else { throw SpeedFailure() }
            guard let begun = window.begun else {
                if now - start > patience { throw SpeedFailure() }
                continue
            }
            report(window.speed)
            // Предел выбран, а отметок мало: дождёмся последних ответов.
            guard now - begun >= seconds || bytes >= limit || isOver || isSpent && window.isEnough else { continue }
            guard window.speed > 0 else { throw SpeedFailure() }
            return window.speed
        }
    }
}

/// Перенаправление - уже не тот сервер, и его скорость нам не нужна.
private class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
}

/// Сколько отправить одним запросом, чтобы ответ пришёл примерно через четверть секунды.
struct UploadPiece {
    static let first = 64 << 10, range = (32 << 10)...(1 << 20), target: TimeInterval = 0.25
    /// Запросов сразу на одном соединении: пока сервер отвечает на один, канал занят другим.
    static let together = 3
    private(set) var size = UploadPiece.first
    /// Меняется понемногу: ответов много, и один случайно быстрый не должен раздувать все следующие куски.
    mutating func took(_ time: TimeInterval, _ sent: Int) {
        let wanted = Double(sent) * Self.target / max(time, 0.001)
        size = min(max(Int(min(max(wanted, Double(size) * 0.8), Double(size) * 1.25)), Self.range.lowerBound), Self.range.upperBound)
    }
}

/// Считает байты нескольких загрузок сразу. Закончившуюся начинает заново.
///
/// Отправленным считается только то, на что сервер уже ответил. Иначе через прокси мерилась бы память этого Mac:
/// посредник забирает мегабайты мгновенно, а дальше они идут со скоростью прокси.
private final class StreamCounter: NoRedirects, URLSessionDataDelegate, @unchecked Sendable {
    private struct State {
        var bytes = 0, failed = 0, issued = 0
        /// Сервер отправил в другое место: это уже не наш замер.
        var isRedirected = false
        var piece = UploadPiece()
        /// Отправленное, но ещё не подтверждённое.
        var waiting: [ObjectIdentifier: (size: Int, at: TimeInterval)] = [:]
        /// Предел данных выбран. Дальше канал лишь пустеет, и мерить уже нечего.
        var isSpent = false
        var isStopped = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let request: URLRequest, limit: Int, isUpload: Bool
    /// Столько обрывов на весь замер. До этого оборванный запрос заменяет новый, и число потоков не падает.
    private var patience: Int { SpeedProbe.streams * (isUpload ? UploadPiece.together : 1) }

    init(_ request: URLRequest, limit: Int, isUpload: Bool) { (self.request, self.limit, self.isUpload) = (request, limit, isUpload) }

    /// `isOver` - предел выбран, и ответов ждать больше не от кого.
    func read() -> (bytes: Int, isBroken: Bool, isSpent: Bool, isOver: Bool) {
        state.withLock { ($0.bytes, $0.isRedirected || $0.failed >= patience, $0.isSpent, $0.isSpent && $0.waiting.isEmpty) }
    }

    /// После этого новых запросов не будет. Начать запрос в закрытой сессии нельзя: macOS завершила бы приложение.
    func stop() { state.withLock { $0.isStopped = true } }

    func begin(_ session: URLSession) {
        if isUpload { for _ in 0..<UploadPiece.together { send(session) } } else { start { session.dataTask(with: self.request) } }
    }

    private func start(_ task: () -> URLSessionTask) {
        state.withLockUnchecked { state in if !state.isStopped { task().resume() } }
    }

    private func send(_ session: URLSession) {
        state.withLockUnchecked { state in
            guard !state.isStopped else { return }
            let size = min(state.piece.size, limit - state.issued)
            guard size > 0 else { state.isSpent = true; return }
            state.issued += size
            let task = session.uploadTask(with: request, from: Data(count: size))
            state.waiting[ObjectIdentifier(task)] = (size, MonotonicClock.uptime())
            task.resume()
        }
    }

    private func answered(_ task: URLSessionTask) {
        state.withLock { state in
            guard let sent = state.waiting.removeValue(forKey: ObjectIdentifier(task)) else { return }
            state.bytes += sent.size
            // По неполному куску в конце о канале судить нельзя.
            if sent.size >= state.piece.size / 2 { state.piece.took(MonotonicClock.uptime() - sent.at, sent.size) }
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (300...399).contains(code) { state.withLock { $0.isRedirected = true } }
        return code == 200 ? .allow : .cancel
    }
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isUpload else { return }
        // Останавливаемся здесь, а не при следующем опросе: трафик прокси обычно платный.
        let isSpent = state.withLock { state in
            if !state.isSpent { state.bytes += data.count }
            if state.bytes >= limit { state.isSpent = true }
            return state.isSpent
        }
        if isSpent { dataTask.cancel() }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if error == nil { answered(task) } else {
            let canRepeat = state.withLock { state in
                state.waiting[ObjectIdentifier(task)] = nil
                if !state.isSpent { state.failed += 1 }
                return !state.isSpent && !state.isRedirected && state.failed < patience
            }
            guard canRepeat else { return }
        }
        if isUpload { send(session) } else { begin(session) }
    }
}

/// Скорость по отметкам «сколько байт к этому времени».
struct SpeedWindow {
    /// Соединение разгоняется, поэтому первую секунду не считаем.
    static let warmUp: TimeInterval = 1
    private var marks: [(time: TimeInterval, bytes: Int)] = []
    /// Когда пошли данные.
    private(set) var begun: TimeInterval?

    mutating func add(_ bytes: Int, at time: TimeInterval) {
        if bytes == 0 { marks = [(time, 0)]; return }
        if begun == nil { begun = marks.last?.time ?? time }
        marks.append((time, bytes))
    }

    /// Хватает ли отметок, чтобы судить о скорости по наклону.
    var isEnough: Bool { Set(marks.map(\.bytes)).count > 5 }

    /// Мегабиты в секунду.
    var speed: Double {
        guard let begun, let last = marks.last, let first = marks.first else { return 0 }
        let warm = marks.first { $0.time >= begun + Self.warmUp }
        // Предел данных мог закончиться раньше: тогда разгоном считаем первую треть данных.
        let from = if let warm, last.time - warm.time >= 0.5 { warm } else { marks.first { $0.bytes >= last.bytes / 3 && $0.bytes > 0 && $0.time < last.time } ?? first }
        guard last.time > from.time else { return 0 }
        // Ответы приходят рывками, и две крайние точки давали бы то больше, то меньше. Наклон по всем отметкам к этому устойчив.
        let points = marks.filter { $0.time >= from.time }.map { (x: $0.time - from.time, y: Double($0.bytes - from.bytes)) }
        let count = Double(points.count), x = points.reduce(0) { $0 + $1.x } / count, y = points.reduce(0) { $0 + $1.y } / count
        let spread = points.reduce(0) { $0 + ($1.x - x) * ($1.x - x) }, slope = points.reduce(0) { $0 + ($1.x - x) * ($1.y - y) } / spread
        return max(0, slope * 8 / 1_000_000)
    }
}
