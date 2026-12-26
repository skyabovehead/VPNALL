import Combine
import Foundation
import GuardCore
import ServiceManagement

/// «Открывать при входе»: запись о себе в объектах входа macOS. Прав администратора не требует, защиту не меняет.
@MainActor
public final class LoginItem: ObservableObject {
    /// Что ответила macOS в последний раз. Состояние хранит она, приложение своего не заводит.
    @Published public private(set) var status: SMAppService.Status
    @Published private(set) var failed = false

    /// Из образа .dmg и «Загрузок» запись указала бы на место, которого завтра может не быть.
    let isInPlace: Bool
    private let read: () -> SMAppService.Status
    private let write: (Bool) throws -> Void

    public init(path: String = Bundle.main.bundlePath, read: @escaping () -> SMAppService.Status = { SMAppService.mainApp.status },
                write: @escaping (Bool) throws -> Void = { try $0 ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }) {
        isInPlace = path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
        self.read = read
        self.write = write
        status = read()
    }

    /// Запись есть, даже если macOS ещё ждёт разрешения: иначе её нельзя было бы убрать.
    public var isOn: Bool { status == .enabled || status == .requiresApproval }
    var canChange: Bool { isInPlace || isOn }

    public func refresh() {
        let new = read()
        // Человек сделал то, что советовал текст: ошибка уже неправда.
        if new != status { failed = false }
        status = new
    }

    public func set(_ on: Bool) {
        guard on != isOn, !on || isInPlace else { return }
        // Об успехе судим по ответу macOS, а не по отсутствию ошибки.
        try? write(on)
        refresh()
        failed = isOn != on
    }

    var note: String {
        if failed { return tr("macOS не приняла изменение. Попробуй в «Системные настройки» > «Основные» > «Объекты входа».",
                              "macOS did not accept the change. Try System Settings > General > Login Items.") }
        if status == .requiresApproval { return tr("Разреши VPNALL в «Системные настройки» > «Основные» > «Объекты входа».",
                                                   "Allow VPNALL in System Settings > General > Login Items.") }
        if !canChange { return tr("Сначала перетащи VPNALL в «Программы».", "Drag VPNALL to Applications first.") }
        return tr("Щит виден сразу, а прокси включается сам, если сохранён его пароль. Защита работает и без приложения.",
                  "The shield shows right away and the proxy turns on by itself if its password is saved. The protection works without the app too.")
    }
}
