import Foundation

func runESETLoadTests() {
    let package = "/Applications/ESET Cyber Security.app/Contents/"
    let extensions = "/Library/SystemExtensions/0CCE4A07-86F6-4DA5-9010-B6579C61713E/"
    let scan = ESETLoadSampler.executableName
    precondition(scan(package + "MacOS/scand") == "scand")
    precondition(scan(package + "XPCServices/guiserverd.xpc/Contents/MacOS/guiserverd") == "guiserverd")
    for name in ["com.eset.network", "com.eset.firewall", "com.eset.endpoint"] {
        precondition(scan(extensions + name + ".systemextension/Contents/MacOS/" + name) == name)
    }
    for path in ["/usr/sbin/oaeventd", "/tmp/ESET Cyber Security.app/Contents/MacOS/scand",
                 "/Applications/ESET VPN.app/Contents/MacOS/esetvpn",
                 package + "../oaeventd", package + "MacOS/",
                 extensions + "org.other.systemextension/Contents/MacOS/com.eset.network"] {
        precondition(scan(path) == nil)
    }

    let a = ESETProcessReading(pid: 589, name: "scand", percent: 50.1, started: 100)
    let b = ESETProcessReading(pid: 649, name: "com.eset.network", percent: 181, started: 101)
    let c = ESETProcessReading(pid: 589, name: "scand", percent: 50, started: 100)
    var state = ESETLoadTracker()
    for t in stride(from: 0, through: 60, by: 2) {
        precondition(state.update([a, b], at: Double(t)).isEmpty)
    }
    precondition(state.update([a, b, a], at: 62) == [a, b])
    for t in stride(from: 64, through: 128, by: 2) {
        precondition(state.update([b, a], at: Double(t)).isEmpty)
    }
    precondition(state.update([c, b], at: 130).isEmpty)
    for t in stride(from: 132, through: 192, by: 2) {
        precondition(state.update([a, b], at: Double(t)).isEmpty)
    }
    precondition(state.update([a, b], at: 194) == [a])

    // Один номер процесса может быть выдан снова. Сохранить интервал
    // нельзя также при смене исполняемого файла или после сна.
    for event in 0..<8 {
        state.reset()
        for t in stride(from: 0, through: 58, by: 2) {
            precondition(state.update([a], at: Double(t)).isEmpty)
        }
        switch event {
        case 0: _ = state.update(nil, at: 60)
        case 1: _ = state.update([], at: 60)
        case 2: _ = state.update([c], at: 60)
        case 3: _ = state.update([ESETProcessReading(pid: a.pid, name: a.name, percent: 101, started: 102)], at: 60)
        case 4: _ = state.update([ESETProcessReading(pid: a.pid, name: "oaeventd", percent: 101, started: 100)], at: 60)
        case 5: state.reset()
        case 6: _ = state.update([a], at: 45)
        default: break
        }
        let start = event == 7 ? 78.0 : 62.0
        for t in stride(from: 0, through: 60, by: 2) {
            precondition(state.update([a], at: start + Double(t)).isEmpty)
        }
        precondition(state.update([a], at: start + 62) == [a])
    }
}
