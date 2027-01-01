import Foundation

// Одна последовательная очередь для запросов. Ответы XPC приходят на
// внутренних очередях, ожидание всегда ограничено по времени.
final class Client {
    private var connection: NSXPCConnection?
    private let cancellation = DispatchSemaphore(value: 0)
    var connected: Bool { connection != nil }
    func cancelAuthorization() { cancellation.signal() }

    deinit { connection?.invalidate() }

    func start() throws {
        guard connection == nil else { return }
        guard hardwareString("hw.model") == "Mac17,6" else {
            throw Failure("Управление доступно на MacBook Pro M5 Max (Mac17,6).")
        }
        guard Installer.isCurrent else {
            throw Failure("Откройте меню правой кнопкой на температуре и выберите «Установить помощник».")
        }
        guard cancellation.wait(timeout: .now()) == .timedOut else { throw IPC.disconnected }
        let channel = NSXPCConnection(machServiceName: IPC.name, options: .privileged)
        channel.remoteObjectInterface = NSXPCInterface(with: ThermoControlProtocol.self)
        channel.setCodeSigningRequirement(try IPC.requirement(helperCodeHash, identifier: IPC.name))
        channel.resume()
        do {
            let version: String = try exchange(channel) { $0.ping($1) }
            guard version == IPC.version else { throw IPC.invalid }
            connection = channel
        } catch {
            channel.invalidate()
            throw error
        }
    }

    private func exchange<T>(_ channel: NSXPCConnection,
                              _ send: (ThermoControlProtocol, @escaping (T) -> Void) -> Void) throws -> T {
        let signal = DispatchSemaphore(value: 0)
        var received: T?
        let proxy = channel.remoteObjectProxyWithErrorHandler { _ in signal.signal() }
        guard let remote = proxy as? ThermoControlProtocol else { throw IPC.disconnected }
        send(remote) { value in received = value; signal.signal() }
        guard signal.wait(timeout: .now()+10) == .success, let received else { throw IPC.disconnected }
        return received
    }

    func send(_ request: Request) throws -> ControlState {
        guard let channel = connection else { throw IPC.disconnected }
        do {
            let body = try JSONEncoder().encode(request)
            let data: Data = try exchange(channel) { $0.apply(body, reply: $1) }
            guard data.count <= 4096 else { throw IPC.disconnected }
            let reply = try JSONDecoder().decode(ControlState.self, from: data)
            if let message = reply.message { throw Failure(message) }
            if request.stop { channel.invalidate(); connection = nil }
            return reply
        } catch {
            channel.invalidate()
            connection = nil
            throw error
        }
    }
}
