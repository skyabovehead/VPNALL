import AppKit
import Combine
import GuardUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model: GuardModel
    private let proxy: ProxyModel
    private let popover = NSPopover()
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var timer: Timer?
    private var subscription: AnyCancellable?

    init(forceDemo: Bool) {
        model = GuardModel(forceDemo: forceDemo)
        proxy = ProxyModel(model: model)
        super.init()
    }

    /// Меню на экране не видно, но без него в окне и в полях не работают ⌘C, ⌘V, ⌘A и ⌘W.
    private func makeMenu() -> NSMenu {
        let main = NSMenu()
        for (title, items) in [
            ("VPNALL", [("Закрыть приложение", #selector(NSApplication.terminate(_:)), "q")]),
            ("Правка", [("Вырезать", #selector(NSText.cut(_:)), "x"), ("Скопировать", #selector(NSText.copy(_:)), "c"), ("Вставить", #selector(NSText.paste(_:)), "v"), ("Выбрать все", #selector(NSText.selectAll(_:)), "a")]),
            ("Окно", [("Закрыть окно", #selector(NSWindow.performClose(_:)), "w")]),
        ] {
            let menu = NSMenu(title: title), item = NSMenuItem()
            for (name, action, key) in items { menu.addItem(withTitle: name, action: action, keyEquivalent: key) }
            item.submenu = menu
            main.addItem(item)
        }
        return main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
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
            openDetails: { [weak self] in self?.openDetails() },
            quit: { NSApp.terminate(nil) }))
        // Высота панели меняется вместе с содержимым.
        panel.sizingOptions = .preferredContentSize
        popover.contentViewController = panel

        subscription = model.$ui.sink { [weak self] in self?.show($0) }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let model = self?.model else { return }
                Task { await model.tick() }
            }
        }
        timer.tolerance = 0.1
        // .common: отсчёт идёт и при открытом меню.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        timer.fire()
        // Запустили значком: панель сразу показывает, что приложение открылось. Место в строке меню macOS даёт не мгновенно.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.showPanel() }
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
            let limit = Task { try await Task.sleep(for: .seconds(10)); NSApp.reply(toApplicationShouldTerminate: true) }
            await proxy.quit()
            limit.cancel()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func show(_ ui: GuardUIState) {
        guard let button = statusItem?.button else { return }
        let description = (ui.source == .demo ? "Демо. " : "") + ui.title
        let image = NSImage(systemSymbolName: ui.look.symbolName, accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.title = ui.menuBarText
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

    private func openDetails() {
        popover.performClose(nil)
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: DetailView(model: model)))
            window.title = "VPNALL: подробности"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 720, height: 520))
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
