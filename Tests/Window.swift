#if WINDOW_CHECK
import Cocoa

final class MockStartupClient: ControlClient {
    var connected = false
    var shouldFail = false
    var startCount = 0
    var last: Config?
    func start() throws {
        startCount += 1
        if shouldFail { throw Failure("Запрос отменён") }
        connected = true
    }
    func send(_ request: Request) throws -> ControlState {
        last = request.config
        connected = !request.stop
        return ControlState(forced: connected && !request.pause && request.config.profile != .auto)
    }
    func cancelAuthorization() {}
}

extension App {
    private func testMenuWheel(_ button: NSStatusBarButton) {
        guard let status = button.window, wheelMonitor != nil else { exit(51) }
        let frame = button.convert(button.bounds, to: nil)
        let center = NSPoint(x: frame.midX, y: frame.midY)
        guard overTemperature(window: status, location: center),
              !overTemperature(window: window, location: center),
              !overTemperature(window: status, location: NSPoint(x: frame.maxX + 1, y: frame.midY))
        else { exit(52) }
        let fans = [FanReading(index: 0, rpm: 3350, minimum: 1350, maximum: 5349, target: 3350, mode: 0),
                    FanReading(index: 1, rpm: 3564, minimum: 1350, maximum: 5777, target: 3564, mode: 0)]
        let sample = SensorReading(cpu: 57, gpu: 54, fans: fans, fanCount: 2)
        model.accept(sample, otherApp: true)
        turnFans(2)
        guard model.config.profile == .auto, !window.isVisible else { exit(53) }
        model.accept(sample, otherApp: false)
        turnFans(wheel.steps(delta: 1, precise: false, inverted: false, phase: [], momentum: [], time: 1))
        guard model.config.profile == .manual, currentBadge?.fanLevel == 52,
              button.title == "57°", !window.isVisible, NSApp.activationPolicy() == .accessory else { exit(54) }
        turnFans(wheel.steps(delta: -1, precise: false, inverted: false, phase: [], momentum: [], time: 2))
        guard currentBadge?.fanLevel == 50, model.config.manualPercent == 50, !window.isVisible else { exit(55) }
        print("Прокрутка над температурой, границы значка, индикация и фоновый режим - успешно")
        let denied = MockStartupClient()
        denied.shouldFail = true
        let isolated = Model(client: denied, preferences: Preferences(MemoryPreferences()))
        isolated.reveal = { exit(56) }
        isolated.accept(sample, otherApp: false)
        guard isolated.scrollInMenu(by: 2) else { exit(57) }
        DispatchQueue.main.asyncAfter(deadline: .now()+0.6) {
            guard isolated.warning != nil && isolated.config.profile == .auto else { exit(58) }
        }
    }

    private func testESETAlerts() {
        let local = ESETMonitor()
        var received: [ESETEvent] = []
        local.testDelivery = { received.append($0) }
        let hot = ESETProcessReading(pid: 70, name: "scand", percent: 84.3)
        let other = ESETProcessReading(pid: 71, name: "scand", percent: 69)
        for t in stride(from: 0, through: 60, by: 2) { local.accept([hot, other], at: Double(t)) }
        precondition(received.isEmpty && !local.unread)
        local.accept([hot, other], at: 62)
        local.accept([hot, other], at: 64)
        precondition(local.unread && received.count == 2 && received[0].row == hot && received[1].row == other)
        precondition(received[0].description.contains("84,3") && local.alerts.count == 2)
        local.resetClock()
        local.accept([hot], at: 66)
        precondition(received.count == 2)
        print("Проверена отправка по одному оповещению на каждый процесс ESET и сброс таймера после сна")
    }

    private func inspectESET() {
        guard window.isVisible, eset.showsPanel,
              let rows = eset.processes, !rows.isEmpty,
              rows.contains(where: { $0.name == "com.eset.network" }),
              eset.listError == nil else { exit(70) }
        host.layoutSubtreeIfNeeded()
        if let file = ProcessInfo.processInfo.environment["THERMO_ESET_PREVIEW"],
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: file))
        }
        print("Вкладка NOD32, процессов", rows.count, "проверок", eset.jobs.count)
        showProcessor()
        guard !eset.showsPanel, window.isVisible else { exit(71) }
    }

    private func testPeaks() {
        var buffer = RecentLoads()
        let now = Date()
        let mock = ProcessorSnapshot(totalPercent: 18, processes: [
            ProcessorLoad(pid: 10, name: "test", percent: 123)])
        buffer.append(LoadFrame(time: now, temperature: 81, snapshot: mock))
        buffer.append(LoadFrame(time: now.addingTimeInterval(60), temperature: 64, snapshot: mock))
        precondition(buffer.hottest?.temperature == 81)
        buffer.expire(at: now.addingTimeInterval(301))
        precondition(buffer.hottest?.temperature == 64)
        buffer.expire(at: now.addingTimeInterval(361))
        precondition(buffer.hottest == nil)
    }

    private func inspectProcessor() {
        guard window.isVisible, window.frame.width > 880, window.frame.height > 450,
              let data = processor.live, data.snapshot.processes.count >= 5,
              data.snapshot.processes.allSatisfy({ !$0.name.contains("/") }),
              let target = data.snapshot.processes.compactMap(\.target).first,
              processor.peak != nil else { exit(59) }
        print("Нагрузка в главном окне", window.frame.size, "приложений и служб", data.snapshot.processes.count)
        // Проверяем появление листа без отправки команды чужому приложению.
        processor.atPeak = true
        processor.requestQuit?(target)
        guard window.attachedSheet == nil else { exit(62) }
        processor.atPeak = false
        processor.requestQuit?(target)
        guard let confirmation = window.attachedSheet else { exit(63) }
        DispatchQueue.main.asyncAfter(deadline: .now()+0.4) { [self] in
            window.endSheet(confirmation, returnCode: .alertThirdButtonReturn)
        }
    }
    private func testSpeedInput() {
        var wheel = FanScroll()
        func step(_ delta: CGFloat, precise: Bool = false, inverted: Bool = false,
                  phase: NSEvent.Phase = [], momentum: NSEvent.Phase = [], time: Double = 1) -> Int {
            wheel.steps(delta: delta, precise: precise, inverted: inverted,
                        phase: phase, momentum: momentum, time: time)
        }
        precondition(step(1) == 2 && step(-3) == -2 && step(-1, inverted: true) == 2)
        precondition(step(4, precise: true, phase: .began) == 0)
        precondition(step(1, precise: true) == 1)
        precondition(step(-30, precise: true, momentum: .changed) == 0)
        precondition(step(-4, precise: true) == 0 && step(-2, precise: true, time: 2) == 0)
        precondition(step(4, precise: true, time: 2) == 0 && step(2, precise: true, time: 2) == 1)
        let client = MockStartupClient()
        let settings = Preferences(MemoryPreferences())
        settings.saveConfirmed(Config(profile: .standard, enabled: true, threshold: 81, action: .slow))
        let m = Model(client: client, preferences: settings)
        let sample = SensorReading(cpu: 64, gpu: 54, fans: [
            FanReading(index: 0, rpm: 3350, minimum: 1350, maximum: 5349, target: 3350, mode: 0),
            FanReading(index: 1, rpm: 3564, minimum: 1350, maximum: 5777, target: 3564, mode: 0)
        ], fanCount: 2)
        m.accept(sample, otherApp: false)
        precondition(m.fanLevel == 50)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.3) {
            m.setManualPercent(-1)
            precondition(m.config.profile == .standard)
            for value in 25...50 { m.setManualPercent(value) }
            precondition(m.fanLevel == 50 && m.config.profile == .manual)
            precondition(m.manualTargets == "3350 и 3564 об/мин")
            precondition(m.config.enabled && m.config.threshold == 81 && m.config.action == .slow)
            DispatchQueue.main.asyncAfter(deadline: .now()+0.35) {
                precondition(client.last == m.config && settings.load() == m.config)
                m.setManualPercent(60)
                m.setProfile(.auto)
                DispatchQueue.main.asyncAfter(deadline: .now()+0.35) {
                    precondition(client.last?.profile == .auto && settings.load().profile == .auto)
                    precondition(!m.state.forced && settings.load().enabled)
                    print("Колёсико, трекпад, ручные обороты, сохранение и возврат в «Авто» - успешно")
                }
            }
        }
    }

    private func inspectSlider() {
        func find(_ view: NSView) -> FanSliderControl? {
            if let slider = view as? FanSliderControl { return slider }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        host.layoutSubtreeIfNeeded()
        guard let slider = find(host) else { exit(40) }
        print("Ползунок", slider.convert(slider.bounds, to: host), "доступен", slider.isEnabled, "уровень", model.fanLevel as Any)
        guard slider.isEnabled, slider.bounds.width > 145,
              slider.convert(slider.bounds, to: host).midX > 277, slider.convert(slider.bounds, to: host).maxX < 535 else { exit(41) }
        // hitTest(_:) ожидает координаты родительского представления.
        let frame = slider.convert(slider.bounds, to: host.superview)
        let hit = host.hitTest(NSPoint(x: frame.midX, y: frame.midY))
        guard hit === slider || hit?.isDescendant(of: slider) == true else {
            print("Ползунок перекрыт", frame, hit as Any)
            exit(42)
        }
        precondition(slider.minValue == 0 && slider.maxValue == 100)
        slider.adjust(by: 105)
        precondition(model.config.profile == .manual && model.config.manualPercent == 100)
        slider.adjust(by: -105)
        precondition(model.config.manualPercent == 0)
        slider.doubleValue = 50.2
        precondition(slider.sendAction(slider.action, to: slider.target))
        precondition(model.config.manualPercent == 50)
        print("Положение ползунка справа, пределы и привязка перетаскивания - успешно")
    }

    private func renderDashboard() {
        guard let path = ProcessInfo.processInfo.environment["THERMO_DASHBOARD_PREVIEW"],
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    private func testRestore() {
        let store = MemoryPreferences()
        let settings = Preferences(store)
        let saved = Config(profile: .quiet, enabled: true, threshold: 77, action: .slow)
        let sample = SensorReading(cpu: 64, gpu: 54, fans: [], fanCount: 0)
        settings.saveConfirmed(saved)
        let ok = MockStartupClient()
        let first = Model(client: ok, preferences: settings)
        let denied = MockStartupClient()
        denied.shouldFail = true
        let second = Model(client: denied, preferences: settings)
        let otherApp = MockStartupClient()
        let third = Model(client: otherApp, preferences: settings)
        for instance in [first, second, third] {
            instance.reveal = { exit(20) }
            instance.accept(SensorReading(cpu: nil, gpu: nil, fans: [], fanCount: nil), otherApp: false)
            precondition(!instance.authorizing)
        }
        first.accept(sample, otherApp: false)
        second.accept(sample, otherApp: false)
        third.accept(sample, otherApp: true)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.35) {
            precondition(!first.authorizing && first.config == saved && ok.last == saved && first.state.forced)
            second.accept(sample, otherApp: false)
            third.accept(sample, otherApp: false)
            precondition(!second.authorizing && denied.startCount == 1 && !second.config.needsControl)
            precondition(second.warning != nil && otherApp.startCount == 0 && !third.config.needsControl)
            precondition(settings.load() == saved)
            first.enable(false)
            first.setProfile(.auto)
            precondition(!settings.load().needsControl)
            DispatchQueue.main.asyncAfter(deadline: .now()+0.3) {
                precondition(!ok.connected && !settings.load().needsControl && first.state == ControlState())
                print("Восстановление профиля, конфликт, отказ и отключение - успешно")
            }
        }
    }

    // Собирается отдельно от рабочего приложения. Используется обычный мониторинг,
    // управляющий помощник не запускается.
    func inspectWindow() {
        testPeaks()
        testESETAlerts()
        testRestore()
        testSpeedInput()
        let now = Date()
        let fake = (0..<30).map { i in
            let time = now.addingTimeInterval(-3600 * 24 * Double(i))
            return HistoryPoint(start: time, end: time, low: 44, high: 85, sum: 126, count: 2, session: "test")
        }.reversed()
        let summary = HistorySummary(points: Array(fake), period: .week, now: now, fit: false)
        precondition(summary.count == 16 && summary.high == 85 && summary.low == 44 && summary.mean == 63)
        precondition(summary.span == 604800 && summary.closest(1) != nil)
        for i in 1...120 {
            let time = now.addingTimeInterval(Double(i-121) * 2)
            let sample = Sample(time: time, value: 60 + 6 * sin(Double(i)/4) + (i % 22 == 0 ? 14 : 0))
            archive.record(sample)
        }

        DispatchQueue.main.asyncAfter(deadline: .now()+1.0) { [self] in
            guard !window.isVisible, NSApp.activationPolicy() == .accessory, model.peak != nil, let button = item.button,
                  item.isVisible, button.title.contains("°") else { exit(11) }
            for threshold in Config.limits {
                let scale = TemperatureScale(threshold: threshold)
                for value in 0...125 {
                    let expected: TemperatureScale.Band = value >= threshold ? .red :
                        value >= threshold - 10 ? .orange : value >= threshold - 25 ? .green : .white
                    precondition(scale.band(for: value) == expected)
                }
            }
            guard let rendered = button.image, !rendered.isTemplate, rendered.size.width >= 39,
                  button.window?.isVisible == true else { exit(16) }
            print("Все цветовые интервалы проверены, размер значка с температурой", rendered.size)
            let count = model.history.count
            let temperature = button.title
            print("Запуск без окна, температура в меню", temperature, "рамка", button.window?.frame as Any)
            testMenuWheel(button)
            menuClick(button)
            guard window.isVisible else { exit(17) }
            // Рабочее приложение может уже управлять реальными вентиляторами.
            // Для проверки ввода подаём показания отдельного макета без конфликта.
            model.accept(SensorReading(cpu: 57, gpu: 54, fans: [
                FanReading(index: 0, rpm: 3350, minimum: 1350, maximum: 5349, target: 3350, mode: 0),
                FanReading(index: 1, rpm: 3564, minimum: 1350, maximum: 5777, target: 3564, mode: 0)
            ], fanCount: 2), otherApp: false)
            DispatchQueue.main.asyncAfter(deadline: .now()+0.2) { [self] in inspectSlider() }
            DispatchQueue.main.asyncAfter(deadline: .now()+0.85) { [self] in
                precondition(model.config.profile == .manual && model.state.forced)
                renderDashboard()
                model.setProfile(.auto)
                window.performMiniaturize(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+1.95) { [self] in
                guard currentBadge?.fanLevel == nil && !window.isVisible else { exit(61) }
                showESET()
            }
            DispatchQueue.main.asyncAfter(deadline: .now()+2.7) { [self] in inspectESET() }
            DispatchQueue.main.asyncAfter(deadline: .now()+3.05) { [self] in inspectProcessor() }
            DispatchQueue.main.asyncAfter(deadline: .now()+4.3) { [self] in
                guard window.attachedSheet == nil else { exit(64) }
                window.performClose(nil)
                print("После сворачивания", window.isVisible, NSApp.activationPolicy().rawValue, item.isVisible, model.history.count, count, button.title, model.degrees as Any)
                guard !window.isVisible, NSApp.activationPolicy() == .accessory,
                      item.isVisible, model.history.count > count,
                      button.title == "\(Int(model.peak!))°" else { exit(12) }
                print("В фоне", button.title, "видимость значка", button.window?.isVisible as Any)
                menuClick(button)
                guard window.isVisible else { exit(13) }
                window.performClose(nil)
                guard !window.isVisible, item.isVisible else { exit(14) }
                showWindow()
                guard window.isVisible else { exit(15) }
                print("Сворачивание, возврат, закрытие и повторный показ окна - успешно")
                model.showHistory?()
                guard let chartWindow, chartWindow.isVisible else { exit(31) }
                for (i, period) in HistoryPeriod.allCases.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now()+0.3+0.45*Double(i)) { [self] in
                        archive.choose(period)
                        DispatchQueue.main.asyncAfter(deadline: .now()+0.3) { [self] in
                            let view = archive.result
                            guard !archive.failed, view.period == period, view.count >= 120 else { exit(32) }
                            print(period.rawValue, "записей", view.count, "точек", view.points.count)
                            if period == .month, let path = ProcessInfo.processInfo.environment["THERMO_PREVIEW"],
                               let panel = chartWindow.contentView,
                               let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
                                panel.cacheDisplay(in: panel.bounds, to: bitmap)
                                try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                            }
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now()+2.35) { [self] in
                    chartWindow.performClose(nil)
                    guard !chartWindow.isVisible && window.isVisible else { exit(33) }
                    NSApp.terminate(nil)
                }
            }
        }
    }
}
#endif
