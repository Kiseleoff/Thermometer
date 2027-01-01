import AppKit
import SwiftUI

struct Sample {
    let time: Date
    let value: Double
}

// Цвет зависит только от показания и порога, даже при отключённой автоматике.
struct TemperatureScale {
    enum Band {
        case white, green, orange, red

        func ink(dark: Bool) -> NSColor {
            switch (self, dark) {
            case (.white, _): return .white
            case (.green, true):  return NSColor(srgbRed: 0.39, green: 0.95, blue: 0.57, alpha: 1)
            case (.orange, true): return NSColor(srgbRed: 1, green: 0.69, blue: 0.26, alpha: 1)
            case (.red, true):    return NSColor(srgbRed: 1, green: 0.42, blue: 0.40, alpha: 1)
            case (.green, false):  return NSColor(srgbRed: 0, green: 0.40, blue: 0.17, alpha: 1)
            case (.orange, false): return NSColor(srgbRed: 0.70, green: 0.29, blue: 0, alpha: 1)
            case (.red, false):    return NSColor(srgbRed: 0.79, green: 0.05, blue: 0.10, alpha: 1)
            }
        }
    }

    let threshold: Int
    private var green: Int { threshold - 25 }
    private var orange: Int { threshold - 10 }

    func band(for value: Int?) -> Band {
        guard let value else { return .white }
        if value >= threshold { return .red }
        if value >= orange { return .orange }
        if value >= green { return .green }
        return .white
    }

    var hint: String {
        "Белый ниже \(green) °C, зелёный \(green)-\(orange - 1) °C.\n" +
        "Оранжевый \(orange)-\(threshold - 1) °C, красный от \(threshold) °C."
    }
}

protocol ControlClient: AnyObject {
    var connected: Bool { get }
    func start() throws
    func send(_ request: Request) throws -> ControlState
    func cancelAuthorization()
}

extension Client: ControlClient {}

final class Model: ObservableObject {
    @Published private(set) var reading: SensorReading?
    @Published private(set) var history: [Sample] = []
    @Published private(set) var config = Config()
    @Published private(set) var state = ControlState()
    @Published private(set) var authorizing = false
    @Published private(set) var otherApp = false
    @Published var warning: String?
    @Published private(set) var powerSupported = false
    var controls: MacControls { MacControls(reading, powerSupported: powerSupported) }
    var isFanless: Bool { reading?.fanCount == 0 }
    var fanHeading: String { reading?.fanCount == 1 ? "Вентилятор" : "Вентиляторы" }
    var coolingStatus: String {
        if reading == nil { return "Определяю тип охлаждения" }
        if isFanless { return "Без вентиляторов" }
        if reading?.fanCount == nil { return "Нет данных о вентиляторах" }
        if !controls.fans { return "Регулировка оборотов недоступна" }
        return fanHeading
    }
    var temperatureHint: String {
        switch (reading?.cpu, reading?.gpu) {
        case (.some, .some): return "Самая высокая температура доступных датчиков процессора и графики."
        case (.some, nil): return "Температура процессора. Отдельных показаний графики нет."
        case (nil, .some): return "Температура графики. Датчик процессора недоступен."
        default: return "Показания температуры недоступны."
        }
    }
    let chip: String = {
        let brand = hardwareString("machdep.cpu.brand_string")
        guard !brand.isEmpty else { return "Mac" }
        return brand.replacingOccurrences(of: "(R)", with: "")
            .replacingOccurrences(of: "(TM)", with: "").components(separatedBy: " CPU").first ?? brand
    }()
    var refreshStatus: (() -> Void)?
    var reveal: (() -> Void)?
    var showHistory: (() -> Void)?
    var measureProcessor: ((Double?, Date) -> Void)?
    var recordSample: ((Sample) -> Void)?
    var flushSamples: (() -> Void)?

    private let samples = DispatchQueue(label: "ru.local.thermo.read", qos: .utility)
    private let commands = DispatchQueue(label: "ru.local.thermo.control", qos: .userInitiated)
    private let sensors = Sensors()
    // Читается только в очереди samples. Не запускаем pmset при каждом замере.
    private var powerProbe: Bool?
    private let client: ControlClient
    private let preferences: Preferences
    private var pendingRestore: Config?
    private var restoredSession = false
    private var timer: DispatchSourceTimer?
    private var readingNow = false
    private var sending = false
    private var queued = false
    private var session = false
    private var sleeping = false
    private var quitting = false
    private var activity: NSObjectProtocol?
    private var debounce: DispatchWorkItem?
    private var speedUpdate: DispatchWorkItem?
    private var adjustingInMenu = false

    var peak: Double? { reading?.peak }
    var degrees: Int? { peak.map { Int($0) } }
    var scale: TemperatureScale { TemperatureScale(threshold: config.threshold) }
    var band: TemperatureScale.Band { scale.band(for: degrees) }
    var external: Bool {
        otherApp || (!state.forced && !config.needsFans && reading?.fans.contains { $0.mode == 1 } == true)
    }
    // В готовых режимах ползунок следует за текущей скоростью. Первое
    // движение колеса начинает регулировку с неё, без скачка к старой уставке.
    var fanLevel: Int? {
        guard let reading, reading.canControlFans else { return nil }
        var sum = 0.0
        for fan in reading.fans {
            guard let low = fan.minimum, let high = fan.maximum, high > low,
                  let rpm = fan.rpm else { return nil }
            let speed = fan.mode == 1 ? (fan.target ?? rpm) : rpm
            sum += min(1, max(0, (speed - low) / (high - low)))
        }
        if config.profile == .manual { return config.manualPercent }
        return Int((100 * sum / Double(reading.fans.count)).rounded())
    }

    var manualTargets: String? {
        guard controls.fans, let fans = reading?.fans else { return nil }
        let speeds = fans.compactMap { fan -> String? in
            guard let low = fan.minimum, let high = fan.maximum, high > low else { return nil }
            return String(Int((low + (high - low) * config.manualFraction).rounded()))
        }
        return speeds.count == fans.count ? speeds.joined(separator: " и ") + " об/мин" : nil
    }
    var statusDescription: String {
        if authorizing { return "Подключаю помощник" }
        if warning != nil { return "Проверьте настройки" }
        if reading == nil { return "Чтение датчиков" }
        if peak == nil { return "Нет данных" }
        if state.triggered {
            switch config.action {
            case .cool: return "Обдув усилен"
            case .slow: return "Энергосбережение"
            case .both: return "Обдув и энергосбережение"
            }
        }
        if ProcessInfo.processInfo.thermalState == .critical { return "Система перегрета" }
        if ProcessInfo.processInfo.thermalState == .serious { return "Сильный нагрев" }
        return atThreshold ? "Порог достигнут" : "Ниже порога"
    }
    var atThreshold: Bool { (peak ?? 0) >= Double(config.threshold) }
    var highlight: Bool {
        atThreshold || state.triggered || warning != nil || ProcessInfo.processInfo.thermalState.rawValue >= 2
    }

    init(client: ControlClient = Client(), preferences: Preferences = Preferences()) {
        self.client = client
        self.preferences = preferences
        let saved = preferences.load()
        config.threshold = saved.threshold
        config.action = saved.action
        config.manualPercent = saved.manualPercent
        if saved.needsControl { pendingRestore = saved }
    }

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    func poll() {
        guard !quitting, !sleeping, !readingNow else { return }
        readingNow = true
        samples.async { [self] in
            let sample = sensors.read()
            let powerAvailable = powerProbe ?? ((try? PowerManager().readModes()) != nil)
            powerProbe = powerAvailable
            DispatchQueue.main.async { [self] in
                readingNow = false
                let current = !NSRunningApplication.runningApplications(withBundleIdentifier:
                    "com.crystalidea.macsfancontrol").isEmpty
                accept(sample, otherApp: current, powerSupported: powerAvailable)
            }
        }
    }

    func accept(_ sample: SensorReading, otherApp current: Bool, powerSupported supported: Bool) {
        guard !quitting, !sleeping else { return }
        reading = sample
        if powerSupported != supported { powerSupported = supported }
        let available = controls
        // Если перенесли настройки на другой Mac, не заменяем включённое
        // действие новым без выбора пользователя.
        if config.needsControl && !available.permits(config) {
            config.profile = .auto
            config.enabled = false
            state = ControlState()
            warning = "Датчики или управление недоступны. «Термометр» приостановил управление."
            cancelSpeedUpdate()
            if session || sending { sync() }
        }
        if !config.enabled, !available.actions.contains(config.action), let action = available.actions.first {
            config.action = action
        }
        if current != otherApp { otherApp = current }
        if !external && warning == conflictWarning { warning = nil }
        let now = Date()
        measureProcessor?(sample.peak, now)
        history.removeAll { now.timeIntervalSince($0.time) > 300 }
        if let temperature = sample.peak {
            let point = Sample(time: now, value: temperature)
            history.append(point)
            recordSample?(point)
        }
        if var saved = pendingRestore, sample.controlPeak != nil {
            // Погашаем попытку до запуска помощника. Отказ или конфликт не
            // должны повторять запрос разрешения при каждом новом измерении.
            pendingRestore = nil
            if !saved.enabled { saved.action = config.action }
            if !available.permits(saved) {
                warning = "Сохранённый режим недоступен на этом Mac. Выберите новые настройки."
            } else if saved.needsFans && external {
                warning = conflictWarning
            } else {
                restoredSession = true
                config = saved
                sync()
            }
        }
        refreshStatus?()
        if session && !sending { sync() }
    }

    func restoreAfterInstallation() {
        let saved = preferences.load()
        if saved.needsControl && !config.needsControl { pendingRestore = saved }
        poll()
    }

    func setProfile(_ profile: Profile) {
        guard profile == .auto || controls.fans else { return }
        var c = config
        c.profile = profile
        change(c)
    }
    func setManualPercent(_ percent: Int) {
        guard Config.manualRange.contains(percent), fanLevel != nil else { return }
        var next = config
        next.profile = .manual
        next.manualPercent = percent
        if next != config { change(next, adjustingSpeed: true) }
    }
    // Указатель над температурой. Не перехватываем чужое управление и
    // не меняем профиль, если скорость уже упёрлась в край диапазона.
    func scrollInMenu(by steps: Int) -> Bool {
        guard steps != 0, !external, !authorizing, !sleeping, !quitting,
              let current = fanLevel else { return false }
        let range = Config.manualRange
        let percent = min(range.upperBound, max(range.lowerBound, current + steps))
        if percent != current {
            var next = config
            next.profile = .manual
            next.manualPercent = percent
            change(next, adjustingSpeed: true, fromMenu: true)
        }
        return true
    }
    func enable(_ on: Bool) {
        guard !on || controls.actions.contains(config.action) else { return }
        var c = config
        c.enabled = on
        change(c)
    }
    func setAction(_ action: HeatAction) {
        guard controls.actions.contains(action) else { return }
        if !config.needsControl {
            guard !authorizing, !sleeping, !quitting else { return }
            config.action = action
            pendingRestore?.action = action
            preferences.saveAction(action)
            return
        }
        var c = config
        c.action = action
        change(c)
    }
    func setThreshold(_ value: Int) {
        guard !authorizing, Config.limits.contains(value), value != config.threshold else { return }
        config.threshold = value
        refreshStatus?()
        pendingRestore?.threshold = value
        preferences.saveThreshold(value)
        debounce?.cancel()
        let next = DispatchWorkItem { [weak self] in
            guard let self, self.config.enabled else { return }
            self.sync()
        }
        debounce = next
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: next)
    }

    private func change(_ new: Config, adjustingSpeed: Bool = false, fromMenu: Bool = false) {
        guard !authorizing, !sleeping, !quitting else { return }
        if new.needsFans && external {
            warning = conflictWarning
            reveal?()
            return
        }
        if !controls.permits(new) {
            warning = "Это действие недоступно на данном Mac. Проверьте датчики и настройки."
            reveal?()
            return
        }
        pendingRestore = nil
        restoredSession = false
        adjustingInMenu = fromMenu
        warning = nil
        config = new
        if !new.needsControl { preferences.saveConfirmed(new) }
        refreshStatus?()
        if adjustingSpeed {
            // Обновляем число сразу, а помощнику посылаем последнюю позицию
            // не чаще раза в 120 мс даже при непрерывном перетаскивании.
            guard speedUpdate == nil else { return }
            let work = DispatchWorkItem { [weak self] in self?.sync() }
            speedUpdate = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(120), execute: work)
            return
        }
        if new.needsControl || session || sending { sync() }
    }

    private func cancelSpeedUpdate() {
        speedUpdate?.cancel()
        speedUpdate = nil
    }

    func sleep(_ value: Bool) {
        sleeping = value
        if value { flushSamples?() }
        if session || sending { sync() }
        if !value {
            history.removeAll()
            samples.async { [weak self] in self?.powerProbe = nil }
            poll()
        }
    }

    private func sync() {
        cancelSpeedUpdate()
        guard !quitting else { return }
        if sending { queued = true; return }
        let requested = config
        let fromMenu = adjustingInMenu
        let needsAuth = requested.needsControl && !session && !sleeping
        guard needsAuth || session else { return }
        let request = Request(config: requested, pause: sleeping,
                              stop: !requested.needsControl, conflict: otherApp)
        if needsAuth { authorizing = true }
        sending = true
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                             reason: "Контроль температуры Mac")
        }
        commands.async { [self] in
            do {
                if needsAuth { try client.start() }
                let reply = try client.send(request)
                DispatchQueue.main.async { [self] in
                    session = !request.stop
                    let switched = state.forced != reply.forced
                    state = reply
                    // Не записываем устаревший ответ поверх более свежего выбора.
                    if !request.pause, !request.stop, requested == config, preferences.load() != requested {
                        preferences.saveConfirmed(requested)
                    }
                    if requested == config && !request.pause { adjustingInMenu = false }
                    finishSync()
                    if switched { poll() }
                }
            } catch {
                DispatchQueue.main.async { [self] in
                    session = false
                    queued = false
                    cancelSpeedUpdate()
                    state = ControlState()
                    config.profile = .auto
                    config.enabled = false
                    warning = (error as? Failure)?.errorDescription ?? IPC.disconnected.localizedDescription
                    finishSync()
                    if !quitting && !restoredSession && !fromMenu && !adjustingInMenu { reveal?() }
                    adjustingInMenu = false
                }
            }
        }
    }

    private func finishSync() {
        authorizing = false
        sending = false
        if !session, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
        refreshStatus?()
        if queued { queued = false; sync() }
    }

    func stop() -> Bool {
        quitting = true
        flushSamples?()
        timer?.cancel()
        debounce?.cancel()
        cancelSpeedUpdate()
        if authorizing { client.cancelAuthorization() }
        guard session || sending else { return true }
        commands.async { [self] in
            var failure: String?
            if client.connected {
                do { _ = try client.send(Request(config: Config(), stop: true)) }
                catch { failure = error.localizedDescription }
            }
            let message = failure
            DispatchQueue.main.async {
                if let message {
                    let alert = NSAlert()
                    alert.messageText = "Проверьте настройки Mac"
                    alert.informativeText = message
                    alert.runModal()
                }
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        return false
    }
}
