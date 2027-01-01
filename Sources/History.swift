import Foundation
import Combine

enum HistoryPeriod: String, CaseIterable {
    case run = "Текущий запуск"
    case day = "Сутки"
    case week = "Неделя"
    case month = "Месяц"

    func since(_ now: Date) -> Date? {
        switch self {
        case .run: nil
        case .day: now.addingTimeInterval(-86400)
        case .week: now.addingTimeInterval(-7 * 86400)
        case .month: Calendar.current.date(byAdding: .month, value: -1, to: now)
        }
    }
}

struct HistorySummary {
    var points = [HistoryPoint]()
    var low = 0.0, high = 0.0, mean = 0.0
    var first: Date?
    var last: Date?
    var count = 0
    var period: HistoryPeriod = .run
    var end = Date()
    var start = Date()
    var isPartial = false

    init() {}

    init(points input: [HistoryPoint], period: HistoryPeriod, now: Date, fit: Bool) {
        self.period = period
        let requested = period.since(now)
        let rows = input.filter { $0.count > 0 && $0.start <= now && $0.end >= (requested ?? .distantPast) }
        guard let a = rows.first, let b = rows.last else { return }
        first = a.start
        last = b.end
        end = now
        let dataStart = min(now.addingTimeInterval(-30), a.start)
        isPartial = requested.map { a.start.timeIntervalSince($0) > 90 } ?? false
        start = requested.map { fit ? max($0, dataStart) : $0 } ?? dataStart
        low = a.low
        high = a.high
        var total = 0.0
        let resolution = max(0.1, end.timeIntervalSince(start) / 560)
        var previousIndex = -1
        for row in rows {
            low = min(low, row.low)
            high = max(high, row.high)
            total += row.sum
            count += row.count
            let index = Int(max(0, row.start.timeIntervalSince(start)) / resolution)
            if let prev = points.last, index == previousIndex, prev.session == row.session,
               row.start.timeIntervalSince(prev.end) <= 75 {
                points[points.count-1] = HistoryPoint(start: prev.start, end: row.end,
                    low: min(prev.low, row.low), high: max(prev.high, row.high), sum: prev.sum + row.sum,
                    count: prev.count + row.count, session: row.session)
            } else {
                points.append(row)
            }
            previousIndex = index
        }
        mean = total / Double(count)
    }

    var span: TimeInterval { max(1, end.timeIntervalSince(start)) }
    func x(_ point: HistoryPoint) -> Double {
        max(0, min(1, (point.start.timeIntervalSince(start) + point.end.timeIntervalSince(start)) / 2 / span))
    }
    func closest(_ fraction: Double) -> HistoryPoint? {
        guard let nearest = points.min(by: { abs(x($0) - fraction) < abs(x($1) - fraction) }) else { return nil }
        return abs(x(nearest) - fraction) <= max(0.025, 35 / span) ? nearest : nil
    }
}

// Единственный владелец SQLite и буфера записей - фоновая очередь.
// Открытие окна истории и загрузка месяца не блокируют опрос оборудования.
final class HistoryArchive: ObservableObject {
    @Published private(set) var result = HistorySummary()
    @Published private(set) var failed = false
    @Published private(set) var selected = HistoryPeriod.run
    @Published private(set) var fit = true
    private let queue = DispatchQueue(label: "ru.local.thermo.history", qos: .utility)
    private let directory: URL?
    private let id = UUID()
    private var db: HistoryStore?
    private var recent = [HistoryPoint]()
    private var observing = false
    private var serial = 0
    private var lastLoad = Date.distantPast
    private let started = Date()

    init(directory: URL? = nil) { self.directory = directory }
    private func database() throws -> HistoryStore {
        if let db { return db }
        let store = try HistoryStore(directory: directory, session: id)
        db = store
        return store
    }

    func record(_ sample: Sample) {
        queue.async { [self] in
            do {
                try database().record(at: sample.time, value: sample.value)
                recent.removeAll { sample.time.timeIntervalSince($0.end) > 305 }
                recent.append(HistoryPoint(start: sample.time, end: sample.time, low: sample.value, high: sample.value,
                                           sum: sample.value, count: 1, session: id.uuidString))
            } catch {
                DispatchQueue.main.async { self.failed = true }
            }
        }
        guard observing else { return }
        let interval: TimeInterval = selected == .run && sample.time.timeIntervalSince(started) < 3600 ? 1.8 : 10
        if sample.time.timeIntervalSince(lastLoad) >= interval { refresh() }
    }

    func flush() {
        do { try queue.sync { try db?.flush() } } catch { failed = true }
    }

    func show(_ visible: Bool) {
        observing = visible
        if visible { refresh() }
    }
    func choose(_ period: HistoryPeriod) {
        selected = period
        refresh()
    }
    func fitData(_ value: Bool) { fit = value; refresh() }

    func refresh() {
        serial += 1
        let token = serial, period = selected, fit = fit, now = Date()
        lastLoad = now
        queue.async { [self] in
            do {
                let storage = try database()
                var rows = try storage.load(from: period.since(now), sessionOnly: period == .run)
                // В последних пяти минутах график показывает исходные отсчёты.
                // Заменяем только полные интервалы текущего запуска.
                if let oldest = recent.first?.start {
                    let key = id.uuidString
                    let boundary = rows.first { $0.session == key && $0.start >= oldest }?.start
                    if let boundary {
                        rows.removeAll { $0.session == key && $0.start >= boundary }
                        rows.append(contentsOf: recent.filter { $0.start >= boundary })
                    }
                }
                let summary = HistorySummary(points: rows, period: period, now: now, fit: fit)
                DispatchQueue.main.async { [self] in
                    guard serial == token else { return }
                    failed = false
                    result = summary
                }
            } catch { DispatchQueue.main.async { if self.serial == token { self.failed = true } } }
        }
    }
}
