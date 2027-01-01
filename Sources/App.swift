import AppKit
import SwiftUI
import Combine
import ServiceManagement

final class ThermoWindow: NSWindow {
    var collapse: (() -> Void)?
    override func miniaturize(_ sender: Any?) { collapse?() }
    override func performMiniaturize(_ sender: Any?) { collapse?() }
}

// Один нешаблонный рисунок сохраняет цвет цифр, даже когда AppKit
// переопределяет стиль заголовков в строке меню.
private struct MenuBadge: Equatable {
    let text: String
    let symbol: String
    let band: TemperatureScale.Band
    let dark: Bool
    let fanLevel: Int?

    func image() -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: band.ink(dark: dark)]
        let label = text as NSString
        let box = label.size(withAttributes: attributes)
        let style = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(.init(paletteColors: [dark ? .white : .black]))
        let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(style)
        // Процент ненадолго занимает место значка. Температура остаётся
        // справа, ширина отведённого под процент места постоянна.
        let offset: CGFloat = fanLevel == nil ? 20 : 42
        let size = NSSize(width: ceil(box.width) + offset + 2, height: 20)
        let image = NSImage(size: size, flipped: false) { rect in
            if let level = fanLevel {
                let speed = (level == 0 ? "мин." : "\(level)%") as NSString
                let ink: NSColor = dark ? .white : .black
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: ink
                ]
                let metrics = speed.size(withAttributes: attrs)
                speed.draw(at: NSPoint(x: floor((37 - metrics.width)/2), y: floor(rect.midY - metrics.height/2)),
                           withAttributes: attrs)
                ink.withAlphaComponent(0.35).setFill()
                NSRect(x: 38, y: 4, width: 1, height: 12).fill()
            } else if let icon {
                let ratio = min(16 / icon.size.width, 16 / icon.size.height)
                let width = icon.size.width * ratio, height = icon.size.height * ratio
                icon.draw(in: NSRect(x: 9 - width / 2, y: rect.midY - height / 2,
                                     width: width, height: height))
            }
            let point = NSPoint(x: offset, y: floor(rect.midY - box.height / 2))
            if band == .white && !dark {
                var outline = attributes
                outline[.strokeColor] = NSColor.black.withAlphaComponent(0.74)
                outline[.strokeWidth] = 12
                label.draw(at: point, withAttributes: outline)
            }
            label.draw(at: point, withAttributes: attributes)
            return true
        }
        image.isTemplate = false
        return image
    }
}

@main
final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    #if WINDOW_CHECK
    private let model = Model(client: MockStartupClient(), preferences: Preferences(MemoryPreferences()))
    #else
    private let model = Model()
    #endif
    private var item: NSStatusItem!
    private var window: ThermoWindow!
    private var chartWindow: NSWindow?
    private let processor = ProcessorMonitor()
    private let eset = ESETMonitor()
    private var wheel = FanScroll()
    private var wheelMonitor: Any?
    private var speedFeedback: DispatchWorkItem?
    #if WINDOW_CHECK
    private let archive = HistoryArchive(directory: Bundle.main.bundleURL.appendingPathComponent("thermo-window-test"))
    #else
    private let archive = HistoryArchive()
    #endif
    private var host: NSHostingView<Dashboard>!
    private var change: AnyCancellable?
    private var currentBadge: MenuBadge?
    private var updatingService = false
    private var observers: [NSObjectProtocol] = []

    static func main() {
        #if !WINDOW_CHECK
        if CommandLine.arguments.count == 2, CommandLine.arguments[1] == "--check-hardware" {
            let sample = Sensors().read()
            let modes = try? PowerManager().readModes()
            let controls = MacControls(sample, powerSupported: modes != nil)
            func temperature(_ t: Double?) -> String { t.map { "\(Int($0)) °C" } ?? "нет показаний" }
            print("Модель", hardwareString("hw.model"), "·", hardwareString("machdep.cpu.brand_string"))
            print("Процессор", temperature(sample.cpu), "· графика", temperature(sample.gpu))
            print("Вентиляторы", sample.fanCount.map(String.init) ?? "нет данных",
                  "· регулировка", controls.fans ? "поддерживается" : "недоступна")
            print("Энергосбережение", controls.power ? "поддерживается" : "недоступно",
                  "· профили питания", modes?.count ?? 0)
            return
        }
        // Проверка подписи и соединения не меняет обороты.
        if CommandLine.arguments.count == 2,
           ["--install-control", "--check-control", "--check-signature"].contains(CommandLine.arguments[1]) {
            do {
                print("Подпись интерфейса", try IPC.currentHash())
                print("Подпись помощника", helperCodeHash)
                if CommandLine.arguments[1] == "--check-signature" { return }
                if CommandLine.arguments[1] == "--install-control", !Installer.isCurrent {
                    try Installer.install()
                } else { try Installer.check() }
                print("Связь с системным помощником подтверждена.")
                return
            } catch {
                print(error.localizedDescription)
                exit(1)
            }
        }
        #endif
        let app = NSApplication.shared
        let delegate = App()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let identifier = Bundle.main.bundleIdentifier,
           let prior = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
            prior.activate(options: [])
            NSApp.terminate(nil)
            return
        }
        #if !WINDOW_CHECK
        configureLogin()
        #endif
        configureMenus()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "ThermoMain"
        item.isVisible = true
        if let button = item.button {
            button.target = self
            button.action = #selector(menuClick)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleNone
            button.setAccessibilityLabel("Термометр")
            wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, self.model.controls.fans, self.overTemperature(window: event.window, location: event.locationInWindow) else {
                    return event
                }
                self.turnFans(self.wheel.steps(for: event))
                return nil
            }
        }
        configureWindow()
        eset.reveal = { [weak self] in self?.showESET() }
        eset.refreshBadge = { [weak self] in self?.updateStatus() }
        eset.start()
        model.showHistory = { [weak self] in self?.showHistory() }
        processor.requestQuit = { [weak self] target in self?.askToQuit(target) }
        model.measureProcessor = { [weak self] temperature, date in
            self?.processor.measure(temperature: temperature, at: date)
            self?.eset.tick()
        }
        model.recordSample = { [weak self] in self?.archive.record($0) }
        model.flushSamples = { [weak self] in self?.archive.flush() }
        model.refreshStatus = { [weak self] in self?.updateStatus() }
        model.reveal = { [weak self] in self?.showWindow() }
        updateStatus()
        model.start()
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
            [weak self] _ in self?.eset.resetClock(); self?.model.sleep(true)
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.eset.resetClock(); self?.model.sleep(false)
        })
        #if WINDOW_CHECK
        inspectWindow()
        #else
        if CommandLine.arguments.contains("--check-startup") {
            DispatchQueue.main.asyncAfter(deadline: .now()+1.5) { [self] in
                print("Регистрация при входе", SMAppService.mainApp.status == .enabled,
                      "код состояния", SMAppService.mainApp.status.rawValue,
                      "окно", window.isVisible, "фоновый режим", NSApp.activationPolicy() == .accessory,
                      "значок", item.button?.window?.isVisible == true, "температура", item.button?.title ?? "-",
                      "режим", model.config.profile.name, "порог", model.config.threshold,
                      "выбор", model.config.action.name, "правило", model.config.enabled,
                      "управление", model.state.forced, "предупреждение", model.warning ?? "-",
                      "процессы ESET", eset.processes?.count ?? 0, "уведомления ESET", eset.permission.rawValue)
                fflush(stdout)
            }
        }
        #endif
    }

    // Настраиваем один раз. Последующее отключение пользователем в
    // «Системных настройках» не должно отменяться после запуска вручную.
    private func configureLogin() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "loginConfigured") else { return }
        let service = SMAppService.mainApp
        if service.status == .notRegistered || service.status == .notFound { setLogin(true) }
        if service.status == .enabled || service.status == .requiresApproval {
            defaults.set(true, forKey: "loginConfigured")
        }
    }

    private func setLogin(_ on: Bool) {
        let service = SMAppService.mainApp
        do {
            if on { try service.register() } else { try service.unregister() }
            UserDefaults.standard.set(true, forKey: "loginConfigured")
        } catch {
            if on && service.status == .enabled { return }
            if !on && service.status == .notRegistered { return }
            model.warning = "Не удалось изменить запуск при входе. Проверьте раздел «Объекты входа и расширения» в настройках Mac."
            NSLog("Термометр, запуск при входе: %@", String(describing: error))
        }
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        if service.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
        } else {
            setLogin(service.status != .enabled)
        }
        updateStatus()
    }

    private func configureWindow() {
        host = NSHostingView(rootView: Dashboard(model: model, processor: processor, eset: eset))
        host.sizingOptions = [.intrinsicContentSize]
        window = ThermoWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "Термометр"
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.isMovableByWindowBackground = true
        window.delegate = self
        window.contentView = host
        window.collapse = { [weak self] in self?.hideWindow() }
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.standardWindowButton(.miniaturizeButton)?.toolTip = "Убрать в строку меню"
        window.standardWindowButton(.closeButton)?.toolTip = "Убрать в строку меню"
        window.setContentSize(host.fittingSize)
        window.center()
        change = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self, self.window.isVisible else { return }
            self.fitContent()
        }
    }

    private func fitContent() {
        let size = host.fittingSize
        guard size.height > 100 && abs(host.frame.height - size.height) > 0.1 else { return }
        let top = window.frame.maxY
        window.setContentSize(size)
        window.setFrameTopLeftPoint(NSPoint(x: window.frame.minX, y: top))
    }

    private func configureMenus() {
        let menu = NSMenu()
        let main = NSMenu()
        let app = NSMenuItem()
        menu.addItem(app)
        app.submenu = main
        main.addItem(withTitle: "О программе «Термометр»", action: #selector(about), keyEquivalent: "").target = self
        main.addItem(.separator())
        main.addItem(withTitle: "Убрать в строку меню", action: #selector(hideWindow), keyEquivalent: "h").target = self
        main.addItem(withTitle: "Завершить «Термометр»", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        let windowItem = NSMenuItem()
        menu.addItem(windowItem)
        let submenu = NSMenu(title: "Окно")
        windowItem.submenu = submenu
        submenu.addItem(withTitle: "История температуры", action: #selector(showHistory), keyEquivalent: "i").target = self
        submenu.addItem(withTitle: "Нагрузка на процессор", action: #selector(showProcessor), keyEquivalent: "l").target = self
        if eset.available {
            submenu.addItem(withTitle: "Сканирование NOD32", action: #selector(showESET), keyEquivalent: "e").target = self
        }
        submenu.addItem(withTitle: "Свернуть", action: #selector(minimizeCurrent), keyEquivalent: "m").target = self
        submenu.addItem(withTitle: "Закрыть окно", action: #selector(closeCurrent), keyEquivalent: "w").target = self
        NSApp.mainMenu = menu
    }

    private func overTemperature(window: NSWindow?, location: NSPoint) -> Bool {
        guard !updatingService, let button = item?.button, let ownWindow = button.window,
              window === ownWindow, item.isVisible, !button.isHiddenOrHasHiddenAncestor else { return false }
        return button.bounds.contains(button.convert(location, from: nil))
    }

    private func turnFans(_ steps: Int) {
        guard model.scrollInMenu(by: steps) else { return }
        speedFeedback?.cancel()
        let clear = DispatchWorkItem { [weak self] in
            self?.speedFeedback = nil
            self?.updateStatus()
        }
        speedFeedback = clear
        updateStatus()
        DispatchQueue.main.asyncAfter(deadline: .now()+1.6, execute: clear)
    }

    private func updateStatus() {
        let text = model.degrees.map { "\($0)°" } ?? "--°"
        guard let button = item?.button else { return }
        let symbol = model.warning != nil ? "exclamationmark.triangle" : eset.unread ? "bell.badge.fill" :
            (model.state.limited ? "leaf.fill" : (model.state.forced ? "fanblades.fill" : "thermometer.medium"))
        let dark = button.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let level = speedFeedback != nil && model.warning == nil ? model.fanLevel : nil
        let badge = MenuBadge(text: text, symbol: symbol, band: model.band, dark: dark, fanLevel: level)
        if currentBadge != badge {
            currentBadge = badge
            button.title = text
            button.image = badge.image()
            button.imagePosition = .imageOnly
            button.setAccessibilityValue(text + "C" + (level.map { ", скорость \($0) %" } ?? ""))
        }
        let profile = model.config.profile == .manual ? "Вручную · " + (model.manualTargets ?? "") : model.config.profile.name
        let status = model.warning ?? (model.state.manualBoost ? "Обороты усилены из-за нагрева" : model.statusDescription)
        let attention = eset.unread ? "Высокая нагрузка ESET\n" + (eset.alerts.first?.description ?? "") + "\n" : ""
        let cooling = model.controls.fans ? "\(profile) · колёсико меняет обороты" : model.coolingStatus
        button.toolTip = attention + "Термометр  ·  \(text)C\n\(status)\n\(cooling)\n\(model.scale.hint)\n" +
            "Левый клик - окно, правый - меню\n⌥ + клик - нагрузка на процессор"
    }

    @objc private func menuClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            let menu = NSMenu()
            menu.addItem(withTitle: "Открыть окно", action: #selector(showWindow), keyEquivalent: "").target = self
            let load = menu.addItem(withTitle: "Нагрузка на процессор", action: #selector(showProcessor), keyEquivalent: "")
            load.target = self
            load.image = NSImage(systemSymbolName: "waveform.path.ecg", accessibilityDescription: nil)
            if eset.available {
                let scan = menu.addItem(withTitle: eset.unread ? "NOD32 · высокая нагрузка" : "Сканирование NOD32",
                                        action: #selector(showESET), keyEquivalent: "")
                scan.target = self
                scan.image = NSImage(systemSymbolName: eset.unread ? "bell.badge.fill" : "shield.lefthalf.filled", accessibilityDescription: nil)
            }
            menu.addItem(withTitle: "История температуры", action: #selector(showHistory), keyEquivalent: "").target = self
            if model.controls.fans { menu.addItem(.separator()) }
            for profile in Profile.allCases where model.controls.fans {
                let speed = model.config.manualPercent
                let title = profile == .manual ? "Вручную · " + (speed == 0 ? "минимум" : "\(speed) %") : profile.name
                let entry = menu.addItem(withTitle: title, action: #selector(profileClick), keyEquivalent: "")
                entry.target = self
                entry.representedObject = profile.rawValue
                entry.image = NSImage(systemSymbolName: profile.symbol, accessibilityDescription: nil)
                entry.state = profile == model.config.profile ? .on : .off
            }
            if model.controls.available {
                menu.addItem(.separator())
                let trigger = menu.addItem(withTitle: "При \(model.config.threshold) °C - \(model.config.action.name.lowercased())",
                                           action: #selector(toggleRule), keyEquivalent: "")
                trigger.target = self
                trigger.state = model.config.enabled ? .on : .off
            }
            menu.addItem(.separator())
            let status = SMAppService.mainApp.status
            let login = menu.addItem(withTitle: status == .requiresApproval ? "Разрешить запуск при входе…" : "Запускать при входе",
                                     action: #selector(toggleLogin), keyEquivalent: "")
            login.target = self
            login.state = status == .enabled ? .on : (status == .requiresApproval ? .mixed : .off)
            let serviceMenu = NSMenu(title: "Помощник")
            if model.controls.available && !Installer.isCurrent {
                serviceMenu.addItem(withTitle: "Установить помощник…", action: #selector(installHelper), keyEquivalent: "").target = self
            }
            if Installer.exists {
                serviceMenu.addItem(withTitle: "Удалить помощник…", action: #selector(removeHelper), keyEquivalent: "").target = self
            }
            if !serviceMenu.items.isEmpty {
                menu.addItem(withTitle: "Системный помощник", action: nil, keyEquivalent: "").submenu = serviceMenu
            }
            menu.addItem(withTitle: "Как это работает", action: #selector(about), keyEquivalent: "").target = self
            menu.addItem(withTitle: "Завершить «Термометр»", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.minY - 5), in: sender)
        } else if event?.modifierFlags.contains(.option) == true {
            showProcessor()
        } else if eset.unread {
            showESET()
        } else if window.isVisible && window.isKeyWindow {
            hideWindow()
        } else { showWindow() }
    }

    @objc private func installHelper() { manageHelper(install: true) }
    @objc private func removeHelper() { manageHelper(install: false) }

    private func manageHelper(install: Bool) {
        guard !updatingService else { return }
        guard !model.config.needsControl, !model.authorizing else {
            let alert = NSAlert()
            alert.messageText = "Сначала верните управление системе"
            alert.informativeText = "Выберите «Авто» и выключите «При нагреве». После этого можно изменить установку помощника."
            showWindow()
            alert.beginSheetModal(for: window)
            return
        }
        updatingService = true
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try install ? Installer.install() : Installer.uninstall() }
            DispatchQueue.main.async { [self] in
                self.updatingService = false
                switch result {
                case .success:
                    self.model.warning = nil
                    if install { self.model.restoreAfterInstallation() }
                case .failure(let error):
                    self.model.warning = error.localizedDescription
                    self.showWindow()
                }
                self.updateStatus()
            }
        }
    }

    @objc private func toggleRule() { model.enable(!model.config.enabled) }

    @objc private func profileClick(_ item: NSMenuItem) {
        if let name = item.representedObject as? String, let profile = Profile(rawValue: name) {
            model.setProfile(profile)
        }
    }

    @objc private func about() {
        showWindow()
        let alert = NSAlert()
        alert.messageText = "Термометр"
        alert.informativeText = """
        \(model.temperatureHint) Обновление каждые 2 секунды.

        \(model.controls.fans ? "В режиме «Авто» обороты выбирает macOS. Колёсико над температурой или ползунком меняет обороты вручную. Любой готовый режим отменяет ручную регулировку." : model.coolingStatus + ". Ручное управление обдувом недоступно.")

        Справа показана нагрузка приложений и служб. Листок замедляет активные процессы программы примерно до половины ядра на процесс. Повторное нажатие снимает ограничение. Правый клик позволяет выбрать лимит или снизить приоритет. Крестик открывает выбор обычного или принудительного завершения.

        Если установлен ESET, во вкладке NOD32 можно запустить проверку, поставить её на паузу и продолжить. Если один процесс ESET занимает более 50 % ядра дольше минуты, появится предупреждение.

        \(model.controls.available ? "В разделе «При нагреве» доступны действия для этого Mac. Для них требуется системный помощник. Прежние настройки возвращаются после 20 секунд на 5 °C ниже порога." : "Порог задаёт цвет температуры. Управление охлаждением и питанием недоступно.")

        После входа в систему «Термометр» появляется в строке меню. Он запоминает выбранный режим и настройки правила.

        Закрытие и сворачивание прячут окно. Нажмите на температуру справа вверху, чтобы вернуться. Правый клик открывает меню режимов и команду выхода.
        """
        alert.addButton(withTitle: "Понятно")
        alert.beginSheetModal(for: window)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        eset.checkPermission()
    }

    @objc private func showESET() {
        guard eset.available else { showProcessor(); return }
        showWindow()
        processor.atPeak = false
        eset.setPanel(true)
    }

    @objc private func showProcessor() {
        showWindow()
        processor.atPeak = false
        eset.setPanel(false)
    }

    private func askToQuit(_ target: ApplicationTarget) {
        guard window.isVisible, window.attachedSheet == nil, !processor.atPeak else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Завершить «\(target.name)»?"
        if let icon = processor.icon(target) { alert.icon = icon }
        alert.informativeText = "При обычном завершении приложение сможет предложить сохранить документы. При принудительном завершении несохранённые изменения могут быть потеряны."
        alert.addButton(withTitle: "Завершить")
        alert.addButton(withTitle: "Завершить принудительно").hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "Отмена")
        cancel.keyEquivalent = "\u{1b}"
        alert.beginSheetModal(for: window) { [weak self] result in
            guard result == .alertFirstButtonReturn || result == .alertSecondButtonReturn else { return }
            #if WINDOW_CHECK
            exit(65)
            #else
            self?.processor.quit(target, force: result == .alertSecondButtonReturn)
            #endif
        }
    }

    @objc private func showHistory() {
        if chartWindow == nil {
            let chart = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 790, height: 525),
                                 styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                 backing: .buffered, defer: false)
            chart.title = "История температуры"
            chart.isReleasedWhenClosed = false
            chart.isRestorable = false
            chart.titlebarAppearsTransparent = true
            chart.delegate = self
            chart.contentMinSize = NSSize(width: 650, height: 475)
            let panel = NSHostingView(rootView: HistoryPanel(archive: archive, model: model))
            panel.sizingOptions = [.minSize]
            chart.contentView = panel
            chart.setContentSize(NSSize(width: 790, height: 525))
            chart.center()
            chartWindow = chart
        }
        archive.show(true)
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        if chartWindow?.isMiniaturized == true { chartWindow?.deminiaturize(nil) }
        chartWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func closeCurrent() {
        if chartWindow?.isKeyWindow == true { chartWindow?.performClose(nil) }
        else { window.performClose(nil) }
    }
    @objc private func minimizeCurrent() {
        if chartWindow?.isKeyWindow == true { chartWindow?.performMiniaturize(nil) }
        else { window.performMiniaturize(nil) }
    }
    func windowDidMiniaturize(_ notification: Notification) {
        if notification.object as? NSWindow === chartWindow { archive.show(false) }
    }
    func windowDidDeminiaturize(_ notification: Notification) {
        if notification.object as? NSWindow === chartWindow { archive.show(true) }
    }

    @objc private func showWindow() {
        guard let window else { return }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        if !window.isVisible { processor.open(temperature: model.peak) }
        fitContent()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func hideWindow() {
        guard window.attachedSheet == nil else { return }
        window.orderOut(nil)
        processor.close()
        eset.setPanel(false)
        archive.show(false)
        chartWindow?.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender.attachedSheet == nil else { return false }
        if sender === chartWindow {
            archive.show(false)
            sender.orderOut(nil)
            if !window.isVisible { NSApp.setActivationPolicy(.accessory) }
        } else {
            processor.close()
            eset.setPanel(false)
            window.orderOut(nil)
            if chartWindow?.isVisible != true && chartWindow?.isMiniaturized != true {
                NSApp.setActivationPolicy(.accessory)
            }
        }
        return false
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationWillTerminate(_ notification: Notification) {
        processor.stop()
        speedFeedback?.cancel()
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.stop() ? .terminateNow : .terminateLater
    }
}
