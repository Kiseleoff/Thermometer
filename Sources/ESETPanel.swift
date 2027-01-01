import SwiftUI
import AppKit

struct ESETPanel: View {
    @ObservedObject var monitor: ESETMonitor
    let accent: Color
    @State private var moreProcesses = false
    @State private var moreAlerts = false
    @State private var confirm: Confirmation?

    private enum Confirmation: Identifiable {
        case local, stop(ESETScan)
        var id: String {
            switch self { case .local: "local"; case .stop(let scan): scan.id }
        }
    }

    private func pickItems() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = true
        picker.prompt = "Проверить"
        picker.title = "Что проверить с помощью ESET?"
        picker.message = "\(monitor.profile.title) проверка · приоритет «\(monitor.priority.title)»"
        guard let window = NSApp.keyWindow else { return }
        picker.beginSheetModal(for: window) { answer in
            if answer == .OK { monitor.launch(.items(picker.urls)) }
        }
    }

    private var scanControls: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Сканирование ESET", systemImage: "shield.lefthalf.filled")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button { monitor.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.plain).help("Обновить список проверок")
                Button("Открыть ESET") {
                    NSWorkspace.shared.openApplication(at: ESETScanTool.executable.deletingLastPathComponent()
                        .deletingLastPathComponent().deletingLastPathComponent(),
                        configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                }.controlSize(.small)
            }
            if let error = monitor.listError ?? monitor.issue {
                Text(error).font(.system(size: 12)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(monitor.jobs) { scan in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("№ \(String(scan.session)) · " + scan.started.formatted(date: .omitted, time: .shortened))
                            .fontWeight(.medium)
                        Spacer()
                        if monitor.updating { ProgressView().controlSize(.small) }
                        Text(scan.paused ? "На паузе" : scan.state == 0 ? "Идёт проверка" : "Обновление")
                            .foregroundStyle(scan.paused ? Color.orange : accent)
                    }
                    Text("Объектов \(scan.count ?? 0)  ·  Угроз \(scan.detected ?? 0)")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                    HStack {
                        let action: ScanAction = scan.paused ? .resume : .pause
                        Button { monitor.apply(action, to: scan) } label: {
                            Label(action.title, systemImage: scan.paused ? "play.fill" : "pause.fill")
                        }
                        Spacer()
                        Button("Остановить…") { confirm = .stop(scan) }
                    }
                    .disabled(monitor.updating || monitor.listError != nil || ![0, 1].contains(scan.state))
                }
                .padding(10).background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            }
            if let status = monitor.status {
                Text(status).font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !monitor.starting || monitor.jobs.isEmpty {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Проверка")
                        Picker("Тип проверки", selection: $monitor.profile) {
                            ForEach(ScanProfile.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().frame(maxWidth: .infinity)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Приоритет")
                        Picker("Приоритет", selection: $monitor.priority) {
                            ForEach(ScanPriority.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().frame(maxWidth: .infinity)
                    }
                }
                .font(.system(size: 12)).disabled(monitor.starting)
                HStack(spacing: 8) {
                    Button(action: pickItems) {
                        Label("Файл или папка…", systemImage: "folder").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).tint(Color(red: 0.02, green: 0.46, blue: 0.46))
                    Button("Локальные диски…") { confirm = .local }
                }
                .disabled(monitor.starting || monitor.updating || monitor.listError != nil)
                Text("Файлы проверяются без автоматического удаления.")
                    .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var permissionAction: String {
        switch monitor.permission {
        case .allowed: "Тест"
        case .quiet, .denied: "Настроить"
        case .waiting, .failed: "Разрешить"
        }
    }

    private var permissionHint: String {
        switch monitor.permission {
        case .allowed: "Баннеры macOS включены"
        case .quiet: "Проверьте показ баннеров в macOS"
        case .denied: "Баннеры macOS выключены"
        case .waiting: "Ожидается разрешение macOS"
        case .failed: "Проверьте разрешение macOS"
        }
    }

    private var notices: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                Image(systemName: "bell.badge").font(.system(size: 18))
                    .foregroundStyle(monitor.permission == .allowed ? accent : Color.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Выше 50 % дольше минуты").font(.system(size: 13, weight: .semibold))
                    Text(permissionHint).font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(permissionAction) { monitor.notificationAction() }.controlSize(.small)
                    .help(monitor.permission == .allowed ? "Отправить тестовое уведомление" : "Разрешить уведомления «Термометра»")
            }
            if !monitor.alerts.isEmpty {
                ForEach(monitor.alerts.prefix(moreAlerts ? 12 : 1)) { event in
                    HStack {
                        Text(event.time, style: .time).foregroundStyle(.secondary)
                        Text(event.row.displayName).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(event.row.usage).foregroundStyle(.orange)
                    }.font(.system(size: 12)).monospacedDigit().help(event.description)
                }
                if monitor.alerts.count > 1 {
                    Button(moreAlerts ? "Свернуть" : "Все предупреждения (\(monitor.alerts.count))") {
                        moreAlerts.toggle()
                    }.buttonStyle(.plain).foregroundStyle(accent).font(.system(size: 12))
                }
            }
        }
        .padding(11).background(accent.opacity(0.085), in: RoundedRectangle(cornerRadius: 11))
    }

    private var usage: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Процессы ESET").font(.system(size: 14, weight: .semibold))
                Spacer()
                if let rows = monitor.processes, rows.count > 3 {
                    Button(moreProcesses ? "Свернуть" : "Все (\(rows.count))") { moreProcesses.toggle() }
                        .buttonStyle(.plain).foregroundStyle(accent).font(.system(size: 12, weight: .medium))
                }
            }
            if let rows = monitor.processes, !rows.isEmpty {
                ForEach(rows.prefix(moreProcesses ? rows.count : 3), id: \.pid) { row in
                    HStack(spacing: 7) {
                        Circle().fill(row.percent > 50 ? Color.orange : accent).frame(width: 6, height: 6)
                        Text(row.displayName).lineLimit(1).truncationMode(.middle)
                        Text("№ \(String(row.pid))").font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer(minLength: 1)
                        Text(row.usage).monospacedDigit().fontWeight(.medium).fixedSize()
                            .foregroundStyle(row.percent > 50 ? Color.orange : Color.primary)
                    }.font(.system(size: 12.5)).help(row.name)
                }
            } else {
                Text(monitor.processes == nil ? "Нет данных о загрузке." : "Процессы ESET не найдены.")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Text("100 % равны нагрузке на одно ядро. Порог действует отдельно для каждого процесса.")
                .font(.system(size: 11.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 13) {
                notices
                scanControls
                Divider()
                usage
            }.padding(.trailing, 7).padding(.bottom, 4)
        }
        .alert(item: $confirm) { request in
            switch request {
            case .local:
                return Alert(title: Text("Проверить локальные диски?"),
                    message: Text("Проверка может занять много времени. Приоритет «\(monitor.priority.title)»."),
                    primaryButton: .default(Text("Проверить")) { monitor.launch(.local) },
                    secondaryButton: .cancel(Text("Отмена")))
            case .stop(let scan):
                return Alert(title: Text("Остановить проверку № \(String(scan.session))?"),
                    message: Text("Позже эту проверку придётся запустить заново."),
                    primaryButton: .destructive(Text("Остановить")) { monitor.apply(.stop, to: scan) },
                    secondaryButton: .cancel(Text("Отмена")))
            }
        }
    }
}
