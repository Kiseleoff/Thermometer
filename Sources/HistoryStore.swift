import Foundation
import SQLite3

struct HistoryPoint: Equatable {
    let start: Date
    let end: Date
    let low: Double
    let high: Double
    let sum: Double
    let count: Int
    let session: String

    fileprivate func adding(_ other: HistoryPoint) -> HistoryPoint {
        HistoryPoint(start: min(start, other.start), end: max(end, other.end),
                     low: min(low, other.low), high: max(high, other.high),
                     sum: sum + other.sum, count: count + other.count, session: session)
    }
}

/// Все вызовы для одного экземпляра выполняются на одной очереди.
/// Минуты считаются в UTC, поэтому перевод часов не склеивает разные измерения.
final class HistoryStore {
    private enum Issue: String, LocalizedError {
        case open = "Не удалось открыть историю температуры."
        case damaged = "История температуры повреждена. Исходный файл сохранён."
        case storage = "Не удалось прочитать или сохранить историю температуры."
        case sample = "Недопустимое измерение температуры."
        var errorDescription: String? { rawValue }
    }

    private let db: OpaquePointer
    private let session: String
    private var pending: [Int64: HistoryPoint] = [:]
    private var currentMinute: Int64?
    private static let lifetime: TimeInterval = 31 * 86400
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(directory: URL? = nil, session: UUID = UUID()) throws {
        self.session = session.uuidString
        let fs = FileManager.default
        let folder = try directory ?? fs.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
            .appendingPathComponent("ru.local.thermo", isDirectory: true)
        try fs.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // На Mac каталог /var ведёт в /private/var. Раскрываем ссылки
        // у каталога, но не у самого файла с историей.
        guard let resolved = realpath(folder.path, nil) else { throw Issue.open }
        defer { free(resolved) }
        let file = String(cString: resolved) + "/temperature.sqlite3"
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(file, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw Issue.open
        }
        db = handle
        try fs.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
        sqlite3_busy_timeout(db, 1000)
        // SQLite сам восстанавливает незавершённую транзакцию после сбоя.
        // Если проверка не пройдена, не удаляем и не перезаписываем историю.
        try statement("PRAGMA quick_check(1)") { query in
            let status = sqlite3_step(query)
            guard status == SQLITE_ROW else { throw issue(for: status) }
            guard let text = sqlite3_column_text(query, 0), String(cString: text) == "ok"
            else { throw Issue.damaged }
        }
        try execute("""
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS readings (
                minute INTEGER NOT NULL, session TEXT NOT NULL,
                first_time REAL NOT NULL, last_time REAL NOT NULL,
                low REAL NOT NULL, high REAL NOT NULL, total REAL NOT NULL,
                samples INTEGER NOT NULL CHECK(samples > 0),
                PRIMARY KEY(minute, session),
                CHECK(last_time >= first_time AND high >= low)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS by_session ON readings(session, minute);
            """)
        try prune()
    }

    deinit {
        try? flush()
        sqlite3_close_v2(db)
    }

    func record(at time: Date, value: Double) throws {
        guard time.timeIntervalSince1970.isFinite, time >= .distantPast, time <= .distantFuture,
              (0...150).contains(value)
        else { throw Issue.sample }
        let key = Self.minute(time)
        let item = HistoryPoint(start: time, end: time, low: value, high: value,
                                sum: value, count: 1, session: session)
        pending[key] = pending[key]?.adding(item) ?? item
        let previous = currentMinute
        currentMinute = key
        if let previous, previous != key { try persist(except: key) }
    }

    func flush() throws { try persist(except: nil) }

    /// Возвращаем целую минуту, если её последнее измерение входит в период.
    /// На диске и в памяти могут быть разные части одной минуты после сна.
    func load(from: Date?, sessionOnly: Bool) throws -> [HistoryPoint] {
        let start = from ?? .distantPast
        guard start.timeIntervalSince1970.isFinite else { throw Issue.sample }
        if start > .distantFuture { return [] }
        var result: [HistoryPoint] = []
        var remaining = pending
        let filter = sessionOnly ? " AND session = ?2" : ""
        try statement("""
            SELECT minute, session, first_time, last_time, low, high, total, samples
            FROM readings WHERE minute >= ?1\(filter) ORDER BY minute
            """) { query in
            try check(sqlite3_bind_int64(query, 1, Self.minute(max(start, .distantPast))))
            if sessionOnly { try bindSession(query, 2) }
            while true {
                let status = sqlite3_step(query)
                if status == SQLITE_DONE { break }
                guard status == SQLITE_ROW, let rawSession = sqlite3_column_text(query, 1)
                else { throw Issue.storage }
                let key = sqlite3_column_int64(query, 0)
                let stored = HistoryPoint(
                    start: Date(timeIntervalSince1970: sqlite3_column_double(query, 2)),
                    end: Date(timeIntervalSince1970: sqlite3_column_double(query, 3)),
                    low: sqlite3_column_double(query, 4), high: sqlite3_column_double(query, 5),
                    sum: sqlite3_column_double(query, 6), count: Int(sqlite3_column_int64(query, 7)),
                    session: String(cString: rawSession))
                guard stored.count > 0, stored.count < Int.max / 2, stored.sum.isFinite,
                      stored.start >= .distantPast, stored.end <= .distantFuture,
                      stored.end >= stored.start, Self.minute(stored.start) == key,
                      Self.minute(stored.end) == key, (0...150).contains(stored.low),
                      (stored.low...150).contains(stored.high) else { throw Issue.damaged }
                let point: HistoryPoint
                if stored.session == session, let delta = remaining.removeValue(forKey: key) {
                    point = stored.adding(delta)
                } else { point = stored }
                if point.end >= start { result.append(point) }
            }
        }
        result.append(contentsOf: remaining.values.filter { $0.end >= start })
        result.sort { $0.start < $1.start || ($0.start == $1.start && $0.session < $1.session) }
        return result
    }

    private static func minute(_ time: Date) -> Int64 {
        Int64(floor(time.timeIntervalSince1970 / 60))
    }

    private func persist(except current: Int64?) throws {
        let completed = pending.keys.filter { $0 != current }
        guard !completed.isEmpty else { return }
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("""
                INSERT INTO readings (minute, session, first_time, last_time, low, high, total, samples)
                VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                ON CONFLICT(minute, session) DO UPDATE SET
                    first_time = min(first_time, excluded.first_time),
                    last_time = max(last_time, excluded.last_time),
                    low = min(low, excluded.low), high = max(high, excluded.high),
                    total = total + excluded.total, samples = samples + excluded.samples
                """) { query in
                for key in completed {
                    guard let point = pending[key] else { continue }
                    try check(sqlite3_reset(query))
                    try check(sqlite3_bind_int64(query, 1, key))
                    try bindSession(query, 2)
                    try check(sqlite3_bind_double(query, 3, point.start.timeIntervalSince1970))
                    try check(sqlite3_bind_double(query, 4, point.end.timeIntervalSince1970))
                    try check(sqlite3_bind_double(query, 5, point.low))
                    try check(sqlite3_bind_double(query, 6, point.high))
                    try check(sqlite3_bind_double(query, 7, point.sum))
                    try check(sqlite3_bind_int64(query, 8, Int64(point.count)))
                    guard sqlite3_step(query) == SQLITE_DONE else { throw Issue.storage }
                }
            }
            try prune()
            try execute("COMMIT")
        } catch {
            // До подтверждения записи сохраняем весь буфер для следующей попытки.
            try? execute("ROLLBACK")
            throw error
        }
        for key in completed { pending[key] = nil }
    }

    private func prune() throws {
        let cutoff = Date().addingTimeInterval(-Self.lifetime)
        try statement("DELETE FROM readings WHERE minute <= ?1 AND last_time < ?2 AND session <> ?3") { query in
            try check(sqlite3_bind_int64(query, 1, Self.minute(cutoff)))
            try check(sqlite3_bind_double(query, 2, cutoff.timeIntervalSince1970))
            try bindSession(query, 3)
            guard sqlite3_step(query) == SQLITE_DONE else { throw Issue.storage }
        }
    }

    private func bindSession(_ query: OpaquePointer, _ index: Int32) throws {
        try check(sqlite3_bind_text(query, index, session, -1, Self.transient))
    }

    private func execute(_ sql: String) throws {
        try check(sqlite3_exec(db, sql, nil, nil, nil))
    }

    private func statement(_ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        var query: OpaquePointer?
        try check(sqlite3_prepare_v2(db, sql, -1, &query, nil))
        guard let query else { throw Issue.storage }
        defer { sqlite3_finalize(query) }
        try body(query)
    }

    private func issue(for code: Int32) -> Issue {
        code == SQLITE_CORRUPT || code == SQLITE_NOTADB ? .damaged : .storage
    }

    private func check(_ code: Int32) throws {
        if code != SQLITE_OK { throw issue(for: code) }
    }
}
