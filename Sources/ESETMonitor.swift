import AppKit
import Combine
import UserNotifications

struct ESETEvent: Identifiable {
    let id = UUID()
    let time = Date()
    let row: ESETProcessReading
    var description: String {
        "\(row.displayName) · \(row.name) (№ \(row.pid))\n\(row.usage) одного ядра. Выше 50 % больше минуты."
    }
}

extension ESETProcessReading {
    var usage: String {
        percent.formatted(.number.locale(Locale(identifier: "ru_RU")).precision(.fractionLength(1))) + " %"
    }
}

final class ESETMonitor: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    // На компьютерах без ESET не опрашиваем список процессов в фоне
    // и не запрашиваем разрешение на его уведомления.
    let available = FileManager.default.isExecutableFile(atPath: ESETScanTool.executable.path)
    enum Permission: String { case waiting, allowed, quiet, denied, failed }
    @Published private(set) var permission: Permission = .waiting {
        didSet {
            if oldValue != permission && CommandLine.arguments.contains("--check-startup") {
                print("Уведомления ESET", permission.rawValue)
                fflush(stdout)
            }
        }
    }
    @Published private(set) var processes: [ESETProcessReading]?
    @Published private(set) var alerts: [ESETEvent] = []
    @Published private(set) var unread = false
    @Published private(set) var showsPanel = false
    @Published private(set) var jobs: [ESETScan] = []
    @Published private(set) var updating = false
    @Published private(set) var starting = false
    @Published private(set) var status: String?
    @Published private(set) var issue: String?
    @Published private(set) var listError: String?
    @Published var priority = ScanPriority.lowest {
        didSet { UserDefaults.standard.set(priority.rawValue, forKey: "eset.priority") }
    }
    @Published var profile = ScanProfile.smart {
        didSet { UserDefaults.standard.set(profile.rawValue, forKey: "eset.profile") }
    }
    var reveal: (() -> Void)?
    var refreshBadge: (() -> Void)?
    private let sampler = ESETLoadSampler()
    private var tracker = ESETLoadTracker()
    private let usageQueue = DispatchQueue(label: "ru.local.thermo.eset.load", qos: .utility)
    private let scanQueue = DispatchQueue(label: "ru.local.thermo.eset.scan", qos: .userInitiated)
    private var sleepGeneration = 0
    private var sampling = false
    private var listing = false
    private var client: Process?
    private var launchToken: UUID?
    private var requesting = false
    private let prefix = "eset.load."
    #if WINDOW_CHECK
    var testDelivery: ((ESETEvent) -> Void)?
    #endif

    func start() {
        guard available else { return }
        #if !WINDOW_CHECK
        if let value = UserDefaults.standard.string(forKey: "eset.priority"),
           let saved = ScanPriority(rawValue: value) { priority = saved }
        if let value = UserDefaults.standard.string(forKey: "eset.profile"),
           let saved = ScanProfile(rawValue: value) { profile = saved }
        UNUserNotificationCenter.current().delegate = self
        checkPermission(request: true)
        #endif
    }

    func setPanel(_ open: Bool) {
        guard !open || available else { return }
        showsPanel = open
        if open {
            unread = false
            refreshBadge?()
            checkPermission()
            reload()
        }
    }

    func resetClock() {
        sleepGeneration += 1
        tracker.reset()
    }

    // Используем тот же двухсекундный такт, что и у датчиков температуры.
    // Данные обо всех процессах ESET нужны и при скрытом окне.
    func tick() {
        guard available else { return }
        if showsPanel || starting { reload() }
        guard !sampling else { return }
        sampling = true
        let generation = sleepGeneration
        usageQueue.async { [weak self, sampler] in
            let result = sampler.sample()
            let measured = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sampling = false
                if generation == self.sleepGeneration { self.accept(result, at: measured) }
            }
        }
    }

    func accept(_ result: [ESETProcessReading]?, at seconds: TimeInterval) {
        if processes != result { processes = result }
        for row in tracker.update(result, at: seconds) {
            let alert = ESETEvent(row: row)
            alerts = [alert] + alerts.prefix(11)
            unread = !showsPanel
            refreshBadge?()
            #if WINDOW_CHECK
            testDelivery?(alert)
            #else
            send(id: alert.id, title: "Высокая нагрузка ESET", body: alert.description)
            #endif
        }
    }

    func checkPermission(request: Bool = false) {
        guard available else { return }
        #if !WINDOW_CHECK
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { [weak self] settings in
            DispatchQueue.main.async {
                guard let self else { return }
                switch settings.authorizationStatus {
                case .authorized, .provisional:
                    self.permission = settings.alertSetting == .enabled && settings.alertStyle != .none ? .allowed : .quiet
                case .notDetermined:
                    self.permission = .waiting
                    guard request, !self.requesting else { return }
                    self.requesting = true
                    center.requestAuthorization(options: [.alert]) { [weak self] _, error in
                        DispatchQueue.main.async {
                            self?.requesting = false
                            if error != nil { self?.permission = .failed }
                            else { self?.checkPermission() }
                        }
                    }
                case .denied: self.permission = .denied
                default: self.permission = .quiet
                }
            }
        }
        #endif
    }

    func notificationAction() {
        #if !WINDOW_CHECK
        switch permission {
        case .allowed:
            send(id: UUID(), title: "Проверка уведомлений ESET",
                 body: "Тест от «Термометра». Уведомления о нагрузке включены.")
        case .denied, .quiet:
            if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=ru.local.thermo") {
                NSWorkspace.shared.open(url)
            }
        case .waiting, .failed: checkPermission(request: true)
        }
        #endif
    }

    private func send(id: UUID, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: prefix + id.uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if error != nil {
                DispatchQueue.main.async { self?.checkPermission() }
            }
            if CommandLine.arguments.contains("--check-startup") {
                print("Система приняла уведомление ESET", error == nil)
                fflush(stdout)
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
        completion([.banner, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completion: @escaping () -> Void) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              response.notification.request.identifier.hasPrefix(prefix) else { completion(); return }
        DispatchQueue.main.async { [weak self] in self?.reveal?(); completion() }
    }

    func reload() {
        guard !listing, !updating else { return }
        listing = true
        scanQueue.async { [weak self] in
            let result = Result { try ESETScanTool.list() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.listing = false
                switch result {
                case .success(let jobs):
                    self.listError = nil
                    if jobs != self.jobs { self.jobs = jobs }
                case .failure(let error):
                    self.listError = error.localizedDescription
                }
            }
        }
    }

    func launch(_ scope: ScanScope) {
        guard !starting, !updating else { return }
        let token = UUID()
        launchToken = token
        starting = true
        issue = nil
        status = "Запрашиваю проверку…"
        scanQueue.async { [weak self, profile, priority] in
            do {
                let client = try ESETScanTool.launch(scope, profile: profile, priority: priority) { [weak self] code in
                    DispatchQueue.main.async {
                        guard let self, self.launchToken == token else { return }
                        self.starting = false
                        self.client = nil
                        self.launchToken = nil
                        self.status = code == 0 ? "Результат проверки доступен в журнале ESET." : nil
                        if code != 0 { self.issue = "Код ответа ESET \(code). Проверьте журнал антивируса." }
                        self.reload()
                    }
                }
                DispatchQueue.main.async {
                    guard let self, self.launchToken == token else { return }
                    self.client = client
                    self.status = "Приоритет при запуске · \(priority.title.lowercased())"
                    self.reload()
                }
            } catch {
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.launchToken = nil
                    self.starting = false
                    self.issue = error.localizedDescription
                    self.status = nil
                }
            }
        }
    }

    func apply(_ action: ScanAction, to scan: ESETScan) {
        guard !updating, listError == nil, jobs.contains(where: { $0.id == scan.id }) else { return }
        updating = true
        issue = nil
        scanQueue.async { [weak self] in
            let result = Result { try ESETScanTool.apply(action, to: scan) }
            DispatchQueue.main.asyncAfter(deadline: .now()+0.55) { [weak self] in
                guard let self else { return }
                self.updating = false
                if case .failure(let error) = result { self.issue = error.localizedDescription }
                self.reload()
            }
        }
    }
}
