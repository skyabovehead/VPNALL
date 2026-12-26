import Foundation
import GuardCore
import ServiceManagement
import Testing
@testable import GuardUI

/// Настоящие объекты входа тесты не трогают: macOS здесь подставная.
@MainActor @Suite struct LoginItemTests {
    final class System { var status = SMAppService.Status.notRegistered; var answer: SMAppService.Status?; var calls: [Bool] = [] }
    let system = System()

    private func item(_ path: String = "/Applications/VPNALL.app") -> LoginItem {
        LoginItem(path: path, read: { [system] in system.status }, write: { [system] on in
            system.calls.append(on)
            guard let answer = system.answer else { throw CocoaError(.featureUnsupported) }
            system.status = answer
        })
    }

    @Test func turnsOnAndOff() {
        let login = item()
        #expect(!login.isOn && login.canChange)
        system.answer = .enabled
        login.set(true)
        login.set(true)
        #expect(login.isOn && system.calls == [true])
        system.answer = .notRegistered
        login.set(false)
        #expect(!login.isOn && !login.failed && system.calls == [true, false])
    }

    /// Отказ macOS виден, и переключатель не показывает того, чего нет.
    @Test func refusalIsShown() {
        let login = item()
        login.set(true)
        #expect(!login.isOn && login.failed && login.note.contains("не приняла"))
        system.answer = .requiresApproval
        login.set(true)
        #expect(login.isOn && !login.failed && login.note.contains("Разреши"))
        system.status = .enabled
        login.refresh()
        #expect(login.status == .enabled && login.note.contains("Щит"))
        #expect(!Language.$local.withValue(.en) { login.note }.contains(/[а-яА-Я]/))
    }

    /// Человек сделал то, что советовал текст: ошибка исчезает сама.
    @Test func errorGoesAwayWhenFixedElsewhere() {
        let login = item()
        login.set(true)
        login.refresh()
        #expect(login.failed)
        system.status = .enabled
        login.refresh()
        #expect(!login.failed && login.isOn)
    }

    /// Из образа включить нельзя, а убрать старую запись можно.
    @Test func onlyFromApplications() {
        system.answer = .enabled
        let login = item("/Volumes/VPNALL/VPNALL.app")
        login.set(true)
        #expect(!login.canChange && system.calls.isEmpty && login.note.contains("Программы"))
        system.status = .enabled
        login.refresh()
        system.answer = .notRegistered
        login.set(false)
        #expect(!login.isOn && system.calls == [false])
    }
}
