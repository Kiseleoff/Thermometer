import Foundation

// Изолированная служба в тестовом процессе. Нет регистрации через launchd,
// чтения датчиков, записи в контроллер Mac или изменения системного питания.
private final class ServiceFixture {
    let listener = NSXPCListener.anonymous()
    let fans = FakeFanRegisters()
    let power = FakePower()
    let journal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let service: ThermoService
    let client: NSXPCConnection

    init(requirement: String, peerRequirement: String, uid: uid_t, timeout: Double) {
        let control = Controller(fans: FanController(testing: fans),
                                 power: PowerManager(journal: journal, pmset: power.run),
                                 read: {
            SensorReading(cpu: 84, gpu: 62, fans: (0...1).map {
                FanReading(index: $0, rpm: 5300, minimum: 1350, maximum: 5800, target: 5300, mode: 0)
            }, fanCount: 2, writableFans: true)
        }, thermal: { .nominal })
        service = ThermoService(listener: listener, uid: uid, requirement: requirement,
                                controller: control, timeout: timeout)
        client = NSXPCConnection(listenerEndpoint: listener.endpoint)
        client.remoteObjectInterface = NSXPCInterface(with: ThermoControlProtocol.self)
        client.setCodeSigningRequirement(peerRequirement)
        service.activate()
        client.activate()
    }

    func close() {
        client.invalidate()
        service.shutdown()
        try? FileManager.default.removeItem(at: journal)
    }

    // Отклонённое подключение вызывает обработчик ошибки. Зависший запрос
    // проверку не проходит, даже если отказ ожидался.
    private func call<T>(via connection: NSXPCConnection? = nil,
                         _ send: (ThermoControlProtocol, @escaping (T) -> Void) -> Void) throws -> T? {
        let finished = DispatchSemaphore(value: 0)
        var answer: T?
        let proxy = (connection ?? client).remoteObjectProxyWithErrorHandler { _ in finished.signal() }
        guard let channel = proxy as? ThermoControlProtocol else { throw Failure("Нет интерфейса службы.") }
        send(channel) { value in answer = value; finished.signal() }
        guard finished.wait(timeout: .now() + 3) == .success else { throw Failure("Нет ответа службы.") }
        return answer
    }

    func ping() throws -> String? { try call { $0.ping($1) } }

    func apply(via connection: NSXPCConnection? = nil,
               config: Config = Config(profile: .maximum, enabled: true, threshold: 80, action: .both)) throws -> ControlState {
        let request = try JSONEncoder().encode(Request(config: config))
        guard let answer: Data = try call(via: connection, { $0.apply(request, reply: $1) }) else {
            throw IPC.disconnected
        }
        return try JSONDecoder().decode(ControlState.self, from: answer)
    }

    func engage() throws {
        let result = try apply()
        guard result == ControlState(triggered: true, limited: true, forced: true),
              fans.values["F0md"] == 1, fans.values["F1md"] == 1,
              fans.values["F0Tg"] == 5349, fans.values["F1Tg"] == 5777,
              power.battery == 1, power.charger == 1, FileManager.default.fileExists(atPath: journal.path)
        else { throw Failure("Служба не применила тестовые обороты и режим питания.") }
    }

    func expectReset() throws {
        // Журнал исчезает только после восстановления обоих режимов питания.
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while FileManager.default.fileExists(atPath: journal.path),
              ProcessInfo.processInfo.systemUptime < deadline { usleep(10_000) }
        guard !FileManager.default.fileExists(atPath: journal.path),
              fans.values["F0md"] == 0, fans.values["F1md"] == 0,
              power.battery == 0, power.charger == 2 else {
            throw Failure("Служба не восстановила настройки охлаждения и питания.")
        }
    }
}

func runServiceTests() throws {
    let valid = try IPC.requirement(IPC.currentHash(), identifier: IPC.appID)
    let other = try IPC.requirement(String(repeating: "0", count: 40), identifier: IPC.appID)

    // По очереди меняем требование службы, требование клиента и допустимый UID.
    for (server, client, uid) in [(other, valid, getuid()), (valid, other, getuid()), (valid, valid, getuid() ^ 1)] {
        let test = ServiceFixture(requirement: server, peerRequirement: client, uid: uid, timeout: 10)
        defer { test.close() }
        guard try test.ping() == nil, test.fans.writes.isEmpty, test.power.writes.isEmpty else {
            throw Failure("Служба приняла подключение с несовпадающей подписью или UID.")
        }
    }

    do {
        let test = ServiceFixture(requirement: valid, peerRequirement: valid, uid: getuid(), timeout: 10)
        defer { test.close() }
        guard try test.ping() == IPC.version, test.fans.writes.isEmpty, test.power.writes.isEmpty else {
            throw Failure("Ошибка проверки версии службы.")
        }
        var manual = Config(profile: .manual, enabled: true, threshold: 81, action: .slow, manualPercent: 50)
        guard try test.apply(config: manual) == ControlState(triggered: true, limited: true, forced: true),
              test.fans.values["F0Tg"] == 3350, test.fans.values["F1Tg"] == 3564,
              test.power.battery == 1, test.power.charger == 1 else {
            throw Failure("Служба не совместила выбранные обороты с энергосбережением.")
        }
        manual.manualPercent = 101
        guard try test.apply(config: manual).message != nil else {
            throw Failure("Служба приняла недопустимую скорость.")
        }
        try test.expectReset()
        try test.engage()
        do {
            // Второй клиент с допустимой подписью не должен отнять управление.
            let second = NSXPCConnection(listenerEndpoint: test.listener.endpoint)
            second.remoteObjectInterface = NSXPCInterface(with: ThermoControlProtocol.self)
            second.setCodeSigningRequirement(valid)
            second.activate()
            defer { second.invalidate() }
            guard try test.apply(via: second).message != nil, test.fans.values["F1md"] == 1,
                  test.power.charger == 1 else { throw Failure("Нарушена изоляция сеансов управления.") }
        }
        test.service.pauseForSleep()
        try test.expectReset()
        let count = test.fans.writes.count
        guard try test.apply() == ControlState(), test.fans.writes.count == count else {
            throw Failure("Во сне принята команда управления.")
        }
        test.service.resumeAfterSleep()
        try test.engage()
        // Короткое ожидание меньше периода таймера. Здесь требуется именно
        // обработка разрыва связи со стороны клиента.
        test.client.invalidate()
        try test.expectReset()
    }

    do {
        let test = ServiceFixture(requirement: valid, peerRequirement: valid, uid: getuid(), timeout: 0.3)
        defer { test.close() }
        try test.engage()
        // Клиент подключён, но перестал присылать команды.
        try test.expectReset()
    }
}
