import Foundation
import SQLite3

private enum HistoryTestFailure: Error {
    case check(Int), expectedError(Int), fixture
}

func runHistoryStoreTests() throws {
    func expect(_ success: Bool, line: Int = #line) throws {
        if !success { throw HistoryTestFailure.check(line) }
    }
    func expectFailure(line: Int = #line, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw HistoryTestFailure.expectedError(line)
    }
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? files.removeItem(at: folder) }
    let db = folder.appendingPathComponent("temperature.sqlite3")
    func sql(_ statement: String) throws {
        var handle: OpaquePointer?
        defer { sqlite3_close_v2(handle) }
        guard sqlite3_open_v2(db.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              sqlite3_exec(handle, statement, nil, nil, nil) == SQLITE_OK else { throw HistoryTestFailure.fixture }
    }

    let origin = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60 - 300)
    func time(_ seconds: Double) -> Date { origin.addingTimeInterval(seconds) }
    let session = UUID()
    let store = try HistoryStore(directory: folder, session: session)
    let other = try HistoryStore(directory: folder)
    try expect(store.load(from: nil, sessionOnly: false).isEmpty)
    for value in [Double.nan, .infinity, -1, 200] {
        try expectFailure { try store.record(at: origin, value: value) }
    }
    try expectFailure { try store.record(at: Date(timeIntervalSince1970: .nan), value: 65) }

    // Переставленные измерения и повторное чтение не меняют статистику.
    try store.record(at: time(12.5), value: 68)
    try store.record(at: time(1), value: 73)
    try store.record(at: time(3), value: 54)
    let first = HistoryPoint(start: time(1), end: time(12.5), low: 54, high: 73,
                             sum: 195, count: 3, session: session.uuidString)
    try expect(store.load(from: nil, sessionOnly: true) == [first])
    try expect(store.load(from: time(12.5), sessionOnly: false) == [first])
    try expect(store.load(from: time(13), sessionOnly: true).isEmpty)
    try expect(other.load(from: nil, sessionOnly: false).isEmpty)
    try store.record(at: time(60), value: 55)
    try expect(other.load(from: nil, sessionOnly: false) == [first])
    try expect(other.load(from: nil, sessionOnly: true).isEmpty)
    try store.flush()
    try store.flush()

    // После сна новая порция данных дополняет минуту, сохраняя её начало.
    try store.record(at: time(93), value: 78)
    let second = HistoryPoint(start: time(60), end: time(93), low: 55, high: 78,
                              sum: 133, count: 2, session: session.uuidString)
    try expect(store.load(from: time(90), sessionOnly: true) == [second])
    try store.flush()
    try expect(other.load(from: nil, sessionOnly: false) == [first, second])
    try other.record(at: time(104), value: 59)
    try other.flush()
    let all = try store.load(from: nil, sessionOnly: false)
    try expect(all.count == 3 && all[2].session != session.uuidString && all[2].low == 59)
    try expect(store.load(from: nil, sessionOnly: true) == [first, second])

    // Искусственный отказ записи. Неподтверждённая минута остаётся в памяти.
    try sql("CREATE TRIGGER fail_write BEFORE INSERT ON readings BEGIN SELECT RAISE(ABORT, 'test'); END;")
    try store.record(at: time(140), value: 72)
    try expectFailure { try store.record(at: time(190), value: 60) }
    let buffered = try store.load(from: nil, sessionOnly: true)
    try expect(buffered.count == 4 && buffered[2].low == 72 && buffered[3].high == 60)
    try expect(other.load(from: nil, sessionOnly: false).count == 3)
    try sql("DROP TRIGGER fail_write")
    try store.flush()
    let reopened = try HistoryStore(directory: folder, session: session)
    try expect(reopened.load(from: nil, sessionOnly: true) == buffered)

    // Данные текущего запуска старше 31 суток видны до следующего запуска.
    try store.record(at: time(-32 * 86400), value: 64)
    try store.record(at: time(-30 * 86400), value: 67)
    try store.flush()
    try expect(store.load(from: nil, sessionOnly: true).count == buffered.count + 2)
    let next = try HistoryStore(directory: folder)
    let retained = try next.load(from: nil, sessionOnly: false)
    try expect(retained.first?.start == time(-30 * 86400))
    try expect(next.load(from: time(-86400), sessionOnly: false).count == 5)
    try expect(next.load(from: nil, sessionOnly: true).isEmpty)

    // При закрытии записывается и неполная минута, даже без явного flush.
    do {
        let retiring = try HistoryStore(directory: folder)
        try retiring.record(at: time(245), value: 61)
    }
    try expect(next.load(from: time(245), sessionOnly: false).last?.low == 61)
    let permissions = try files.attributesOfItem(atPath: db.path)[.posixPermissions] as? NSNumber
    try expect(permissions?.intValue == 0o600)

    // Чужое или повреждённое содержимое не должно быть затёрто.
    let broken = folder.appendingPathComponent("damaged")
    try files.createDirectory(at: broken, withIntermediateDirectories: false)
    let file = broken.appendingPathComponent(db.lastPathComponent)
    let original = Data(repeating: 0x7f, count: 4096)
    try original.write(to: file)
    try expectFailure { _ = try HistoryStore(directory: broken) }
    try expect(Data(contentsOf: file) == original)
}
