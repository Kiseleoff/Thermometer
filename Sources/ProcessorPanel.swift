import SwiftUI
import AppKit

struct LoadFrame: Equatable {
    let time: Date
    let temperature: Double?
    let snapshot: ProcessorSnapshot

    var clock: String {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second], from: time)
        return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
    }
}

// Данные о процессах живут только в памяти. В архив температуры они не попадают.
struct RecentLoads {
    private var frames = [LoadFrame]()

    mutating func expire(at now: Date) {
        frames.removeAll { now.timeIntervalSince($0.time) > 300 || $0.time > now }
    }

    mutating func append(_ frame: LoadFrame) {
        expire(at: frame.time)
        frames.append(frame)
    }

    var hottest: LoadFrame? {
        frames.reversed().filter { $0.temperature != nil }.max {
            ($0.temperature ?? 0) < ($1.temperature ?? 0)
        }
    }
}

final class ProcessorMonitor: ObservableObject {
    @Published private(set) var live: LoadFrame?
    @Published private(set) var peak: LoadFrame?
    @Published private(set) var failed = false
    @Published var atPeak = false
    @Published private(set) var notice: String?
    var requestQuit: ((ApplicationTarget) -> Void)?
    private var clearNotice: DispatchWorkItem?
    private let actions = ApplicationControl()
    private var icons = [ProcessKey: NSImage]()

    func icon(_ target: ApplicationTarget) -> NSImage? { icons[target.key] }

    func isLowered(_ target: ApplicationTarget) -> Bool { actions.isLowered(target) }

    private func inform(_ text: String) {
        clearNotice?.cancel()
        notice = text
        let clear = DispatchWorkItem { [weak self] in self?.notice = nil }
        clearNotice = clear
        DispatchQueue.main.asyncAfter(deadline: .now()+4, execute: clear)
    }

    func limit(_ target: ApplicationTarget) -> Int? { actions.limit(target) }

    func selectedProcess(_ target: ApplicationTarget) -> ProcessKey? { actions.selectedProcess(target) }

    func setBrake(_ percent: Int?, for row: ProcessorLoad, only: ProcessKey? = nil) {
        guard !atPeak, let target = row.target else { return }
        do {
            if isLowered(target) { try actions.restore(target) }
            if let percent {
                try actions.setLimit(percent, for: target, members: row.members, only: only)
                let which = only.map { "процесс № \(String($0.pid))" } ?? "каждый процесс"
                inform("«\(target.name)» · \(which) до ≈\(percent) % ядра. Повторный клик снимет ограничение.")
            } else {
                actions.removeLimit(target)
                inform("Ограничение для «\(target.name)» снято.")
            }
        } catch { inform(error.localizedDescription) }
    }

    func togglePriority(_ row: ProcessorLoad) {
        guard !atPeak, let target = row.target else { return }
        do {
            if isLowered(target) {
                try actions.restore(target)
                inform("«\(target.name)» снова работает с обычным приоритетом.")
            } else {
                actions.removeLimit(target)
                try actions.lower(target, members: row.members)
                inform("«\(target.name)» теперь уступает ресурсы другим программам.")
            }
        } catch { inform(error.localizedDescription) }
    }

    func quit(_ target: ApplicationTarget, force: Bool) {
        do {
            try actions.quit(target, force: force)
            inform("Запрос на завершение «\(target.name)» отправлен.")
        } catch { inform(error.localizedDescription) }
    }

    func stop() { actions.restoreAll() }

    private let queue = DispatchQueue(label: "ru.local.thermo.cpu", qos: .utility)
    private let sampler = ProcessorSampler()
    private var recent = RecentLoads()
    private var visible = false
    private var pending = false
    private var lastSnapshot = Date.distantPast

    func open(temperature: Double?) {
        atPeak = false
        guard !visible else { return }
        visible = true
        let now = Date()
        if let live, now.timeIntervalSince(live.time) > 3 { self.live = nil }
        measure(temperature: temperature, at: now)
    }

    func close() {
        visible = false
        clearNotice?.cancel()
        notice = nil
    }

    func measure(temperature: Double?, at date: Date) {
        guard !pending else { return }
        recent.expire(at: date)
        let previous = recent.hottest
        // При закрытой панели подробный замер нужен при новом пике и раз
        // в 15 с для обновления скользящей выборки. В остальное время
        // считываем только общую нагрузку через системные счётчики.
        let elapsed = date.timeIntervalSince(lastSnapshot)
        let newPeak = (temperature ?? 0) > (previous?.temperature ?? 0)
        let detailed = visible || actions.hasLimits || newPeak || elapsed >= 15 || elapsed < 0
        let apps = detailed ? NSWorkspace.shared.runningApplications.compactMap(ApplicationTarget.init) : []
        pending = true
        queue.async { [weak self, sampler] in
            let snapshot = detailed ? sampler.sample(apps: apps) : nil
            if !detailed { _ = sampler.sampleTotal() }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pending = false
                if detailed {
                    self.lastSnapshot = date
                    self.failed = snapshot == nil
                    if let snapshot {
                        let groups = snapshot.processes.compactMap { row in
                            row.target.map { ($0, row.members) }
                        }
                        if !self.actions.refresh(groups) {
                            self.inform("Ограничение ЦП прервалось. Проверьте список приложений.")
                        }
                        if self.visible {
                            let active = Set(apps.map(\.key))
                            self.icons = self.icons.filter { active.contains($0.key) }
                            for target in apps where self.icons[target.key] == nil {
                                self.icons[target.key] = target.running?.icon
                            }
                        }
                        let frame = LoadFrame(time: date, temperature: temperature, snapshot: snapshot)
                        self.live = frame
                        self.recent.append(frame)
                    } else { self.live = nil }
                } else if let live = self.live, date.timeIntervalSince(live.time) > 300 {
                    self.live = nil
                }
                let peak = self.recent.hottest
                if self.peak != peak { self.peak = peak }
            }
        }
    }
}

private extension ProcessorLoad {
    var display: (String, String) {
        if let target { return (target.name, "app") }
        return switch name {
        case "com.eset.network": ("Веб-защита и почта ESET", "network")
        case "com.eset.firewall": ("Сетевой экран ESET", "shield")
        case "com.eset.endpoint": ("Файловая защита ESET", "doc.badge.gearshape")
        case "scand": ("Проверка файлов ESET", "doc.text.magnifyingglass")
        case "oaeventd": ("Мониторинг ESET", "shield.lefthalf.filled")
        case "contactsd": ("Контакты", "person.crop.circle")
        case "coreaudiod": ("Аудиосистема", "speaker.wave.2")
        case "trustd": ("Проверка сертификатов", "checkmark.shield")
        case "WindowServer": ("Отрисовка окон", "macwindow")
        case "kernel_task": ("Ядро системы", "cpu")
        case "mds", "mds_stores", "mdworker_shared": ("Индексация поиска", "magnifyingglass")
        case "incy-ne-extension": ("Туннель INCY", "network")
        case "Thermo": ("Термометр", "thermometer.medium")
        default: (name, "app")
        }
    }
}

private struct AppActionButton: View {
    let image: String
    let label: String
    let tint: Color
    var active = false
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: image).font(.system(size: 14, weight: .medium))
                .foregroundStyle(hovered || active ? tint : Color.secondary)
                .frame(width: 27, height: 27)
                .background((hovered || active ? tint : Color.primary)
                    .opacity(hovered ? 0.18 : active ? 0.12 : 0.05), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }
}

struct ProcessorPanel: View {
    @ObservedObject var monitor: ProcessorMonitor
    @ObservedObject var eset: ESETMonitor
    @Environment(\.colorScheme) var appearance
    @State private var heldRows: [ProcessorLoad]?
    private var accent: Color {
        appearance == .dark ? Color(red: 0.39, green: 0.94, blue: 0.83) : Color(red: 0.02, green: 0.46, blue: 0.46)
    }
    private var frame: LoadFrame? { monitor.atPeak ? monitor.peak : monitor.live }
    private var rows: [ProcessorLoad] {
        let list = frame?.snapshot.processes ?? []
        guard !monitor.atPeak else { return list }
        guard let heldRows else {
            // Ограниченные приложения остаются под рукой, даже при 0 % ЦП.
            func active(_ row: ProcessorLoad) -> Bool {
                guard let target = row.target else { return false }
                return monitor.limit(target) != nil || monitor.isLowered(target)
            }
            return list.filter(active) + list.filter { !active($0) }
        }
        // Даже если служба выбывает из первых строк, кнопки под указателем
        // не перемещаются до его ухода со списка. Новые строки идут в конец.
        var current = Dictionary(uniqueKeysWithValues: list.map { ($0.pid, $0) })
        let stable = heldRows.map { old -> ProcessorLoad in
            if let row = current.removeValue(forKey: old.pid), row.target?.key == old.target?.key,
               row.name == old.name { return row }
            return ProcessorLoad(pid: old.pid, name: old.target?.name ?? old.name, percent: -1)
        }
        return stable + list.filter { current[$0.pid] != nil }
    }

    @ViewBuilder private func limitButton(_ app: ApplicationTarget, _ row: ProcessorLoad) -> some View {
        let cap = monitor.limit(app)
        let lowered = monitor.isLowered(app)
        let active = lowered || cap != nil
        let single = monitor.selectedProcess(app)
        let label = active ? "Снять ограничение для «\(app.name)»" : "Замедлить «\(app.name)» до 50 % одного ядра на процесс"
        AppActionButton(image: active ? "leaf.fill" : "leaf",
            label: label + ". Правый клик - другие варианты.", tint: accent, active: active) {
            monitor.setBrake(active ? nil : 50, for: row)
        }
        .contextMenu {
            Text("«\(app.name)» · на каждый процесс")
            ForEach([25, 50, 100], id: \.self) { value in
                Button {
                    monitor.setBrake(value, for: row)
                } label: {
                    Label("Около \(value) % одного ядра", systemImage: cap == value && single == nil ? "checkmark" : "speedometer")
                }
            }
            if row.components.count > 1 {
                Menu("Только один процесс") {
                    ForEach(row.components.sorted { $0.percent > $1.percent }, id: \.key) { component in
                        let pid = String(component.key.pid)
                        let usage = String(format: "%.1f", component.percent).replacingOccurrences(of: ".", with: ",")
                        Menu("\(component.name) · № \(pid) · \(usage) %") {
                            ForEach([25, 50, 100], id: \.self) { value in
                                Button {
                                    monitor.setBrake(value, for: row, only: component.key)
                                } label: {
                                    Label("Около \(value) % одного ядра",
                                          systemImage: single == component.key && cap == value ? "checkmark" : "speedometer")
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            Button(lowered ? "Вернуть приоритет" : "Только снизить приоритет") { monitor.togglePriority(row) }
            if active { Button("Снять ограничение") { monitor.setBrake(nil, for: row) } }
        }
    }

    @ViewBuilder private func processRow(_ row: ProcessorLoad) -> some View {
        let (title, symbol) = row.display
        let cap = monitor.atPeak ? nil : row.target.flatMap(monitor.limit)
        let lowered = !monitor.atPeak && row.target.map(monitor.isLowered) == true
        let single = monitor.atPeak ? nil : row.target.flatMap(monitor.selectedProcess)
        let number = row.percent.formatted(.number.locale(Locale(identifier: "ru_RU")).precision(.fractionLength(1))) + " %"
        HStack(spacing: 10) {
            if let app = row.target, let icon = monitor.icon(app) {
                Image(nsImage: icon).resizable().interpolation(.high).frame(width: 32, height: 32)
            } else {
                Image(systemName: symbol).font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color.secondary).frame(width: 32, height: 32)
                    .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 9))
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(title).font(.system(size: 13, weight: .medium))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if cap != nil || lowered {
                        Text(cap.map { (single != nil ? "1 × " : "") + "≈\($0) %" } ?? "Фон").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(accent).padding(.horizontal, 4).padding(.vertical, 1)
                            .background(accent.opacity(0.13), in: Capsule()).fixedSize()
                    }
                    Text(row.percent < 0 ? "-" : number)
                        .font(.system(size: 13, weight: .semibold, design: .rounded)).monospacedDigit()
                        .foregroundStyle(row.percent >= 100 ? .orange : Color.primary).fixedSize()
                }
                GeometryReader { geo in
                    Capsule().fill(Color.primary.opacity(0.08)).overlay(alignment: .leading) {
                        Capsule().fill(row.percent >= 100 ? .orange : accent.opacity(0.8))
                            .frame(width: geo.size.width * max(0, min(1, row.percent / 100)))
                    }
                }.frame(height: 3)
            }
            .help("\(row.name) · № \(String(row.pid))" + (row.members.isEmpty ? "" : "\nВключены дочерние процессы из пакета приложения"))
            .accessibilityElement(children: .combine)
            if !monitor.atPeak {
                HStack(spacing: 6) {
                    if let app = row.target {
                        limitButton(app, row)
                        AppActionButton(image: "xmark", label: "Завершить «\(title)»…", tint: .red) {
                            monitor.requestQuit?(app)
                        }
                    } else {
                        Image(systemName: "lock").font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.tertiary)
                            .help("Служебный процесс. Доступен только просмотр.")
                            .accessibilityLabel("Только просмотр")
                    }
                }.frame(width: 60)
            }
        }.frame(height: 46)
    }

    @ViewBuilder private var footer: some View {
        if let notice = monitor.notice {
            Label(notice, systemImage: "info.circle").foregroundStyle(accent)
        } else if monitor.atPeak {
            Text("Самый горячий замер за последние 5 минут. Для управления вернитесь в «Сейчас».")
        } else {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Image(systemName: "leaf").foregroundStyle(accent)
                    Text("Замедлить")
                    Spacer(minLength: 10)
                    Image(systemName: "xmark")
                    Text("Завершить приложение")
                }
                Text("Правый клик по листку - лимит на процесс. 100 % = 1 ядро.")
            }
        }
    }

    var body: some View {
        VStack(spacing: 11) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text("Нагрузка на ЦП").font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(frame?.snapshot.totalPercent.map { "\(Int($0.rounded())) %" } ?? "-")
                    .font(.system(size: 22, weight: .semibold, design: .rounded)).monospacedDigit()
                    .foregroundStyle(accent).help("Общая загрузка всех ядер")
            }
            Choice(options: eset.available ? [0, 1, 2] : [0, 1], selected: eset.showsPanel ? 2 : (monitor.atPeak ? 1 : 0),
                   title: { ["Сейчас", "Пик за 5 мин", "NOD32"][$0] },
                   symbol: { ["waveform.path.ecg", "chart.line.uptrend.xyaxis",
                              eset.unread ? "bell.badge.fill" : "shield.lefthalf.filled"][$0] }) {
                heldRows = nil
                monitor.atPeak = $0 == 1
                eset.setPanel($0 == 2)
            }
            if eset.showsPanel {
                ESETPanel(monitor: eset, accent: accent)
            } else {
                HStack(spacing: 8) {
                    Text("Приложения и службы")
                    Spacer()
                    if let temperature = frame?.temperature {
                        Text("\(Int(temperature)) °C")
                        Circle().frame(width: 3, height: 3)
                    }
                    Text(frame?.clock ?? "--:--:--")
                }
                .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                VStack(spacing: 0) {
                    Divider()
                    if frame?.snapshot.processes.isEmpty == false {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows, id: \.pid) { row in
                                    processRow(row)
                                    Divider().padding(.leading, 42)
                                }
                            }.padding(.trailing, 9)
                        }
                        .id(monitor.atPeak)
                        .onHover { over in
                            heldRows = over ? rows : nil
                        }
                    } else if monitor.atPeak || monitor.failed {
                        Text(monitor.atPeak ? "Пока нет замеров температуры." : "Не удалось получить список процессов.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                    Divider()
                }
                Group {
                    if eset.unread, let latest = eset.alerts.first {
                        Button {
                            monitor.atPeak = false
                            eset.setPanel(true)
                        } label: {
                            Label("ESET · " + latest.row.displayName + " · " + latest.row.usage + "  ›", systemImage: "bell.badge.fill")
                        }.buttonStyle(.plain).foregroundStyle(.orange).help(latest.description)
                    } else { footer.foregroundStyle(.secondary) }
                }.font(.system(size: 11.5))
                    .frame(maxWidth: .infinity, alignment: .leading).frame(height: 34)
                    .lineLimit(2)
            }
        }.onDisappear { heldRows = nil }
    }
}
