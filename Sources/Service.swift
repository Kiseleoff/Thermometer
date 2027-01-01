import Foundation

/// У каждого принятого соединения свой объект. Диагностический запрос не
/// захватывает контроллер и не продлевает срок ручного управления.
private final class ThermoPeer: NSObject, ThermoControlProtocol {
    let id = UUID()
    weak var service: ThermoService?
    init(_ service: ThermoService) { self.service = service }

    func ping(_ reply: @escaping (String) -> Void) {
        reply(service?.accepts(id, NSXPCConnection.current()) == true ? IPC.version : "")
    }

    func apply(_ data: Data, reply: @escaping (Data) -> Void) {
        guard let service, service.accepts(id, NSXPCConnection.current()) else {
            reply(Data())
            return
        }
        let state = service.apply(data, from: id)
        reply((try? JSONEncoder().encode(state)) ?? Data())
    }
}

/// Доступ к оборудованию, таймеру и учёту подключений сериализован на queue.
final class ThermoService: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    private let uid: uid_t
    private let makeController: () -> Controller
    private let timeout: TimeInterval
    private let queue = DispatchQueue(label: "ru.local.thermo.control.serial")
    private var connections = [UUID: NSXPCConnection]()
    private var active: UUID?
    private var deadline: DispatchWorkItem?
    private var controller: Controller?
    private var recovered = false
    private var mustReset = false
    private var sleeping = false
    private var stopped = false

    // Отложенное создание контроллера не открывает SMC при проверке установки.
    init(listener: NSXPCListener, uid: uid_t, requirement: String,
         controller: @autoclosure @escaping () -> Controller = Controller(),
         timeout: TimeInterval = 10) {
        self.listener = listener
        self.uid = uid
        self.makeController = controller
        self.timeout = timeout
        super.init()
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
    }

    func activate() { listener.activate() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == uid else { return false }
        let peer = ThermoPeer(self)
        let id = peer.id
        connection.exportedInterface = NSXPCInterface(with: ThermoControlProtocol.self)
        connection.exportedObject = peer
        connection.interruptionHandler = { [weak self] in self?.disconnected(id) }
        connection.invalidationHandler = { [weak self] in self?.disconnected(id) }
        return queue.sync {
            guard !stopped else { return false }
            connections[id] = connection
            connection.activate()
            return true
        }
    }

    fileprivate func accepts(_ id: UUID, _ current: NSXPCConnection?) -> Bool {
        guard let current, current.effectiveUserIdentifier == uid else { return false }
        return queue.sync { !stopped && connections[id] === current }
    }

    private func disconnected(_ id: UUID) {
        queue.async { [weak self] in
            guard let self, let connection = self.connections.removeValue(forKey: id) else { return }
            if self.active == id { self.releaseControl() }
            connection.invalidate()
        }
    }

    fileprivate func apply(_ data: Data, from id: UUID) -> ControlState {
        queue.sync {
            guard !stopped, connections[id] != nil else {
                return ControlState(message: "Сеанс управления завершён.")
            }
            guard active == nil || active == id else {
                return ControlState(message: "Уже открыт другой сеанс управления.")
            }
            guard (1...4096).contains(data.count),
                  let request = try? JSONDecoder().decode(Request.self, from: data) else {
                let error = active == id ? releaseControl() : nil
                return ControlState(message: error ?? "Некорректный запрос управления.")
            }
            guard !sleeping else { return ControlState() }
            if request.pause || request.stop || !request.config.needsControl {
                return ControlState(message: releaseControl())
            }
            if active == nil, mustReset, let error = releaseControl() {
                return ControlState(message: error)
            }
            let expiration = DispatchTime.now() + timeout
            let control = controller ?? makeController()
            controller = control
            mustReset = true
            do {
                if !recovered {
                    try control.power.recover()
                    recovered = true
                }
                let state = try control.apply(request)
                guard DispatchTime.now() < expiration else {
                    throw Failure("Превышено время ожидания оборудования.")
                }
                active = id
                schedule(at: expiration) { service in
                    guard service.active == id else { return }
                    let connection = service.connections.removeValue(forKey: id)
                    service.releaseControl()
                    connection?.invalidate()
                }
                return state
            } catch {
                return ControlState(message: releaseControl() ?? error.localizedDescription)
            }
        }
    }

    private func schedule(at when: DispatchTime, _ body: @escaping (ThermoService) -> Void) {
        deadline?.cancel()
        let work = DispatchWorkItem { [weak self] in
            if let self { body(self) }
        }
        deadline = work
        queue.asyncAfter(deadline: when, execute: work)
    }

    /// При неудаче не отдаём контроллер следующему клиенту, пока не вернули автоматику.
    @discardableResult
    private func releaseControl() -> String? {
        deadline?.cancel()
        deadline = nil
        active = nil
        guard mustReset, let controller else { return nil }
        var failure: String?
        // Одна попытка может ожидать pmset несколько секунд. Не начинаем
        // ещё один длинный цикл при завершении службы или засыпании Mac.
        let retryUntil = DispatchTime.now() + 4
        for attempt in 0..<4 {
            if attempt > 0 {
                guard DispatchTime.now() < retryUntil else { break }
                Thread.sleep(forTimeInterval: 0.15)
            }
            do {
                try controller.reset()
                mustReset = false
                return nil
            } catch { failure = error.localizedDescription }
        }
        if !stopped && !sleeping {
            schedule(at: .now() + 3) { $0.releaseControl() }
        }
        return failure
    }

    func pauseForSleep() {
        queue.sync {
            sleeping = true
            releaseControl()
        }
    }

    func resumeAfterSleep() {
        queue.sync {
            sleeping = false
            if mustReset { releaseControl() }
        }
    }

    func shutdown() {
        let peers = queue.sync { () -> [NSXPCConnection] in
            stopped = true
            releaseControl()
            let peers = Array(connections.values)
            connections.removeAll()
            return peers
        }
        listener.invalidate()
        for connection in peers { connection.invalidate() }
    }
}
