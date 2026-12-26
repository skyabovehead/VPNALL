import AppKit
import Combine
import GuardCore
import GuardUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model: GuardModel
    private let proxy: ProxyModel
    private let servers: ServersModel
    private let speed: SpeedModel
    private let login = LoginItem()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var timer: Timer?
    private var subscription: AnyCancellable?
    private static var windowTitle: String { tr("VPNALL: настройки", "VPNALL: Settings") }

    override init() {
        // До моделей: они сразу готовят тексты.
        Language.use(.preferred())
        model = GuardModel()
        proxy = ProxyModel(model: model)
        servers = ServersModel(model: model)
        speed = SpeedModel(model: model, proxy: proxy)
        super.init()
    }

    /// Меню на экране не видно, но без него в окне и в полях не работают ⌘C, ⌘V, ⌘A и ⌘W.
    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        for (title, items) in [
            ("VPNALL", [(tr("Настройки…", "Settings…"), #selector(openSettings), ","), (tr("Закрыть приложение", "Quit VPNALL"), #selector(NSApplication.terminate(_:)), "q")]),
            (tr("Правка",
                "Edit"), [(tr("Вырезать", "Cut"), #selector(NSText.cut(_:)), "x"), (tr("Скопировать", "Copy"), #selector(NSText.copy(_:)), "c"), (tr("Вставить", "Paste"), #selector(NSText.paste(_:)), "v"), (tr("Выбрать все", "Select All"), #selector(NSText.selectAll(_:)), "a")]),
            (tr("Окно", "Window"), [(tr("Закрыть окно", "Close Window"), #selector(NSWindow.performClose(_:)), "w")]),
        ] {
            let menu = NSMenu(title: title), item = NSMenuItem()
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            item.submenu = menu
            main.addItem(item)
        }
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Открыла сама macOS при входе: человек ничего не нажимал, и панель поверх его окон не нужна.
        let event = NSAppleEventManager.shared().currentAppleEvent
        let isLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        NSApp.mainMenu = makeMenu()
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.imagePosition = .imageLeading
        statusItem = item

        popover.behavior = .transient
        popover.delegate = self
        let panel = NSHostingController(rootView: ControlPanel(
            model: model,
            proxy: proxy,
            speed: speed,
            openSettings: { [weak self] in self?.openSettings() },
            openServers: { [weak self] in self?.open(.servers) },
            openProxies: { [weak self] in self?.open(.proxy) },
            openSpeed: { [weak self] in self?.open(.speed) },
            openProfiles: { [weak self] in self?.open(.profiles) },
            openHelp: { [weak self] in self?.openHelp() },
            quit: { NSApp.terminate(nil) }))
        // Высота панели меняется вместе с содержимым.
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel

        subscription = model.$ui.sink { [weak self] in self?.show($0) }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let model = self.model
                Task { await model.tick() }
                self.speed.tick()
            }
        }
        timer.tolerance = 0.1
        // .common: отсчёт идёт и при открытом меню.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        timer.fire()
        // Запустили значком: панель сразу показывает, что приложение открылось. Место в строке меню macOS даёт не мгновенно.
        if !isLogin { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showPanel() } }
    }

    /// Щелчок по значку уже запущенного приложения: окон в Dock у него нет, поэтому открываем панель.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    /// Уйти, оставив программы направленными к посреднику, нельзя: у них пропала бы сеть.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            // Мост может молчать, а выход и завершение сеанса задерживать надолго нельзя.
            // Не успели - настройку уберёт сама служба, как только увидит, что посредника нет.
            let limit = Task { try await Task.sleep(for: .seconds(10)); NSApp.reply(toApplicationShouldTerminate: true) }
            await proxy.quit()
            limit.cancel()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func choose(_ language: Language) {
        language.save()
        model.select(language)
        NSApp.mainMenu = makeMenu()
        window?.title = Self.windowTitle
        show(model.ui)
    }

    private func show(_ ui: GuardUIState) {
        guard let button = statusItem?.button else { return }
        let description = ui.title
        let image = NSImage(systemSymbolName: ui.look.symbolName, accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.toolTip = "VPNALL. " + description
        button.setAccessibilityLabel("VPNALL. " + description)
    }

    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil) } else { showPanel() }
    }

    private func showPanel() {
        guard !popover.isShown, let button = statusItem?.button else { return }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        updateVisibility()
    }

    /// На той вкладке, где были в прошлый раз.
    @objc private func openSettings() { open(model.tab) }

    /// Сразу на вопросе о том, что сейчас на панели.
    private func openHelp() {
        model.helpTopic = model.ui.helpTopic
        open(.help)
    }

    private func open(_ tab: DetailTab) {
        model.tab = tab
        popover.performClose(nil)
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DetailView(
                model: model, proxy: proxy, servers: servers, speed: speed, login: login, chooseLanguage: { [weak self] in self?.choose($0) })))
            window.title = Self.windowTitle
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.contentMinSize = NSSize(width: 600, height: 420)
            // Оставляем место для списка стран и справки, с учётом Dock и строки меню.
            let height = min(660, (window.screen?.visibleFrame.height ?? 710) - 50)
            window.setContentSize(NSSize(width: 720, height: max(height, window.contentMinSize.height)))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("details")
            self.window = window
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        updateVisibility()
    }

    private func updateVisibility() { model.isVisible = popover.isShown || window?.isVisible == true }

    func popoverDidClose(_ notification: Notification) {
        model.cancel()
        updateVisibility()
    }

    /// В этот момент окно ещё числится видимым, поэтому смотрим только на панель.
    func windowWillClose(_ notification: Notification) { model.isVisible = popover.isShown }
}
