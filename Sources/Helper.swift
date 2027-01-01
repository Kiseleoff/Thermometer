import Foundation
import Darwin
import IOKit
import IOKit.pwr_mgt

/// У системного помощника нет пользовательского сеанса NSWorkspace.
/// Макросы iokit_common_msg из IOMessage.h в Swift не импортируются.
private final class SleepEvents {
    private let service: ThermoService
    private var root: io_connect_t = 0
    private var notifier: io_object_t = 0
    private var port: IONotificationPortRef?

    init?(_ service: ThermoService) {
        self.service = service
        let context = Unmanaged.passUnretained(self).toOpaque()
        root = IORegisterForSystemPower(context, &port, { context, _, message, argument in
            guard let context else { return }
            let events = Unmanaged<SleepEvents>.fromOpaque(context).takeUnretainedValue()
            switch message {
            case 0xe000_0280: // kIOMessageSystemWillSleep
                events.service.pauseForSleep()
                fallthrough
            case 0xe000_0270: // kIOMessageCanSystemSleep
                IOAllowPowerChange(events.root, Int(bitPattern: argument))
            case 0xe000_0300: // kIOMessageSystemHasPoweredOn
                events.service.resumeAfterSleep()
            default: break
            }
        }, &notifier)
        guard root != 0, let port else { return nil }
        IONotificationPortSetDispatchQueue(port, .main)
    }

    deinit {
        if notifier != 0 { IODeregisterForSystemPower(&notifier) }
        if let port { IONotificationPortDestroy(port) }
        if root != 0 { IOServiceClose(root) }
    }
}

@main
struct Helper {
    static func main() {
        let args = CommandLine.arguments
        guard geteuid() == 0, args.count == 3, let uid = uid_t(args[1]), uid != 0,
              hardwareString("hw.model") == "Mac17,6",
              let requirement = try? IPC.requirement(args[2], identifier: "ru.local.thermo") else { return }
        umask(0o077)
        let service = ThermoService(listener: NSXPCListener(machServiceName: IPC.name),
                                    uid: uid, requirement: requirement)
        guard let events = SleepEvents(service) else { return }
        let signals = [SIGTERM, SIGHUP, SIGINT, SIGQUIT].map { code in
            signal(code, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: code, queue: .main)
            source.setEventHandler {
                service.shutdown()
                exit(EXIT_SUCCESS)
            }
            source.resume()
            return source
        }
        service.activate()
        withExtendedLifetime((events, signals)) { dispatchMain() }
    }
}
