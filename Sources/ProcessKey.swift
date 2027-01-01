import Darwin

// Номер процесса может быть выдан повторно, в том числе пока открыто меню.
struct ProcessKey: Hashable {
    let pid: Int32
    let seconds: UInt64
    let micros: UInt64

    static func info(_ pid: Int32) -> proc_bsdinfo? {
        guard pid > 1, pid != getpid(), getuid() != 0 else { return nil }
        var b = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &b, size) == size,
              b.pbi_pid == UInt32(pid), b.pbi_uid == getuid(), b.pbi_ruid == getuid(),
              b.pbi_start_tvsec != 0 else { return nil }
        return b
    }

    static func read(_ pid: Int32) -> Self? {
        guard let b = info(pid) else { return nil }
        return Self(pid: pid, seconds: b.pbi_start_tvsec, micros: b.pbi_start_tvusec)
    }

    var current: proc_bsdinfo? {
        guard let b = Self.info(pid), b.pbi_start_tvsec == seconds,
              b.pbi_start_tvusec == micros else { return nil }
        return b
    }

    static func executable(_ pid: Int32) -> String? {
        var path = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        return String(cString: path)
    }
}

