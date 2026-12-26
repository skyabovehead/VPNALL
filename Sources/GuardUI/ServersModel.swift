import Combine
import Foundation
import GuardCore

/// Список серверов VPN: выбранные файлы ждут здесь, пока их не добавят. Ключи живут только в памяти приложения.
@MainActor
public final class ServersModel: ObservableObject {
    public struct Item: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public let fileName: String
        public internal(set) var file: WireGuardFile?
        public internal(set) var problem: WireGuardFile.Problem?
        /// Имени в файле нет: страну указывает владелец, а номер подбирает приложение.
        public internal(set) var needsCountry = false
        public internal(set) var country = ""
    }

    public enum Work: Equatable, Sendable { case checking, adding, removing(ServerName) }

    @Published public private(set) var items: [Item] = []
    @Published public private(set) var work: Work?
    @Published public private(set) var error: GuardError?
    @Published private var done: Phrase?
    /// Сервер, об удалении которого идёт вопрос.
    @Published public private(set) var removing: ServerName?

    private let model: GuardModel
    private let lookup: @Sendable (String) async -> String?
    /// Растёт, когда проверку файлов отменили: её результат больше не нужен.
    private var attempt = 0
    static let lookupLimit: Duration = .seconds(10)

    public init(model: GuardModel, lookup: @escaping @Sendable (String) async -> String? = ServersModel.address) {
        self.model = model
        self.lookup = lookup
    }

    public var message: String? { done?.text }
    public var canAdd: Bool { work == nil && model.ui.status != nil && !items.isEmpty && items.allSatisfy { $0.file != nil } && names.allSatisfy { $0 != nil } }
    private var known: [ServerName] { model.ui.knownServers }

    /// Имена, под которыми файлы попадут в список, в том же порядке.
    public var names: [ServerName?] {
        var taken = Set(known).union(items.compactMap { $0.file?.name })
        return items.map { item in
            guard item.needsCountry, item.file != nil else { return item.file?.name }
            guard let name = (1...).lazy.map({ ServerName("\(item.country)-\($0)") }).first(where: { $0.map { !taken.contains($0) } ?? true }) ?? nil
            else { return nil }
            taken.insert(name)
            return name
        }
    }

    public func replaces(_ name: ServerName) -> Bool { known.contains(name) }

    // MARK: - Добавление

    public func open(_ urls: [URL]) async {
        guard work == nil else { return }
        reset()
        work = .checking
        attempt += 1
        let started = attempt
        var items: [Item] = []
        for url in urls {
            var item = Item(fileName: url.lastPathComponent)
            do throws(WireGuardFile.Problem) {
                var file = try WireGuardFile(try await Self.read(url).get())
                if file.needsLookup {
                    guard let address = await address(file.host) else { throw .unknownHost(file.host) }
                    file.host = address
                }
                item.needsCountry = file.name == nil
                if item.needsCountry { item.country = Self.country(in: item.fileName) }
                item.file = file
            } catch { item.problem = error }
            guard started == attempt else { return }
            // Тот же сервер ещё раз: остаётся последний файл.
            if let name = item.file?.name { items.removeAll { $0.file?.name == name } }
            items.append(item)
        }
        self.items = items
        work = nil
    }

    public func setCountry(_ code: String, for id: Item.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].country = code
    }

    public func discard(_ id: Item.ID) { items.removeAll { $0.id == id } }

    /// Проверку файлов можно бросить, начатое добавление нет.
    public func cancel() {
        guard work == nil || work == .checking else { return }
        attempt += 1
        work = nil
        items = []
        reset()
    }

    public func add() async {
        guard canAdd else { return }
        reset()
        let shown = self.names, replaced = shown.map { $0.map(replaces) }
        let names = shown.compactMap { $0 }, current = model.ui.status?.server
        let text = zip(items, names).compactMap { item, name -> String? in
            var file = item.file
            if item.needsCountry { file?.label = "\(item.country)#\(name.text.dropFirst(3))" }
            return file?.config
        }
        let config = Data(text.joined().utf8)
        guard text.count == items.count, config.count <= BridgeProtocol.maxConfigBytes else {
            done = Phrase { tr("Слишком много файлов сразу. Добавь их частями.", "Too many files at once. Add them in parts.") }
            return
        }
        work = .adding
        var isSame = true
        let failure = await model.editServers(.addServer, config: config) {
            isSame = self.names == shown && self.names.map { $0.map(self.replaces) } == replaced
            return isSame
        }
        work = nil
        guard isSame else {
            done = Phrase { tr("Список серверов изменился. Ничего не добавлено: посмотри на имена ещё раз и нажми «Добавить».",
                               "The server list has changed. Nothing was added: check the names again and click Add.") }
            return
        }
        error = failure
        guard error == nil else { return }
        items = []
        let hasNewFile = model.ui.status?.hasNewFile == true
        done = Phrase {
            let list = names.map(\.place).joined(separator: "; ")
            // Прислали тот же самый файл - применять нечего.
            let isCurrent = current.map(names.contains) == true && hasNewFile
            return tr("Добавлено: \(list). В исходных файлах лежит секретный ключ, удали их.", "Added: \(list). The original files contain a secret key, delete them.")
                + (isCurrent ? tr(" Нынешний сервер ещё работает со старым файлом: нажми «Применить».",
                                  " The current server still uses its old file: click Apply.") : "")
        }
    }

    // MARK: - Удаление

    public func askRemoval(_ name: ServerName) {
        guard work == nil, name != model.ui.status?.server else { return }
        reset()
        removing = name
    }

    public func cancelRemoval() { removing = nil }

    public func remove() async {
        guard work == nil, let name = removing else { return }
        reset()
        work = .removing(name)
        error = await model.editServers(.removeServer, server: name)
        work = nil
    }

    public func dismissError() { error = nil }

    private func reset() {
        error = nil
        done = nil
        removing = nil
    }

    // MARK: - Файлы и адреса

    /// Не на главном потоке: сетевой диск может отвечать долго. Папки, каналы и устройства не открываются вовсе.
    private nonisolated static func read(_ url: URL) async -> Result<String, WireGuardFile.Problem> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: contents(url)) }
        }
    }
    private nonisolated static func contents(_ url: URL) -> Result<String, WireGuardFile.Problem> {
        // O_NONBLOCK: открытие канала, в который никто не пишет, иначе ждало бы вечно.
        let file = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return .failure(.unreadable) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let data = try? handle.read(upToCount: WireGuardFile.maxBytes + 1), !data.isEmpty
        else { return .failure(.unreadable) }
        guard data.count <= WireGuardFile.maxBytes, let text = String(data: data, encoding: .utf8) else { return .failure(.notWireGuard) }
        return .success(text)
    }

    /// Ответ DNS с пределом: системный запрос сам может ждать полминуты.
    private func address(_ host: String) async -> String? {
        let lookup = lookup
        return await withCheckedContinuation { continuation in
            let once = Once(continuation)
            Task { await once.finish(lookup(host)) }
            Task { try? await Task.sleep(for: Self.lookupLimit); await once.finish(nil) }
        }
    }
    private actor Once {
        private var continuation: CheckedContinuation<String?, Never>?
        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }
        func finish(_ value: String?) { continuation?.resume(returning: value); continuation = nil }
    }

    /// `wg-DE-berlin.conf` -> `DE`. Только подсказка: страну можно поменять. Строчные не считаются: `my-vpn.conf` не Малайзия.
    static func country(in fileName: String) -> String {
        for part in fileName.split(whereSeparator: { !$0.isLetter }) where part.count == 2 && part.allSatisfy(\.isUppercase) {
            let code = part == "UK" ? "GB" : String(part)
            if countries.contains(where: { $0.code == code }) { return code }
        }
        return ""
    }

    /// Страны на языке приложения.
    static var countries: [(code: String, title: String)] {
        Locale.Region.isoRegions.filter { $0.identifier.count == 2 && $0.subRegions.isEmpty }
            .compactMap { region in ServerName("\(region.identifier)-1").map { (region.identifier, "\($0.flag)  \($0.country)", $0.country) } }
            .sorted { $0.2.localizedCompare($1.2) == .orderedAscending }
            .map { ($0.0, $0.1) }
    }

    /// Первый IPv4 сервера.
    public nonisolated static func address(of host: String) async -> String? {
        await withCheckedContinuation { continuation in
            // Запрос блокирует поток, поэтому уходит с пула Swift Concurrency.
            DispatchQueue.global(qos: .userInitiated).async {
                var hints = addrinfo(), result: UnsafeMutablePointer<addrinfo>?
                hints.ai_family = AF_INET
                hints.ai_socktype = SOCK_DGRAM
                guard getaddrinfo(host, nil, &hints, &result) == 0, let result else { return continuation.resume(returning: nil) }
                defer { freeaddrinfo(result) }
                var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let failed = getnameinfo(result.pointee.ai_addr, result.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) != 0
                continuation.resume(returning: failed ? nil : text.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })
            }
        }
    }
}

extension GuardUIState {
    /// Все серверы из последнего статуса, даже когда сменить их сейчас нельзя.
    public var knownServers: [ServerName] {
        ([status?.server].compactMap { $0 } + (status?.otherServers ?? [])).sorted { ($0.place, $0.text) < ($1.place, $1.text) }
    }
}
