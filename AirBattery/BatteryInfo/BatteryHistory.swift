//
//  BatteryHistory.swift
//  AirBattery (local development addition)
//
//  Append-only SQLite history of battery observations. Foundation + SQLite3 only, so it
//  compiles in the app, the abt CLI and the widget, and in the standalone test harness
//  (tests/run-history-tests.sh).
//
import Foundation
import SQLite3

/// One battery measurement as the app learned it.
struct BatterySample {
    var deviceKey: String          // stable identity: "<type>:<deviceID>" (deviceID falls back to name)
    var deviceID: String
    var name: String
    var type: String
    var model: String?
    var parent: String
    var level: Int                 // 0...100
    var charging: Int?             // nil = unknown, 0 = not charging, 1 = charging
    var charged: Bool
    var acPowered: Bool
    var lowPower: Bool
    var observedAt: Double         // when AirBattery recorded it (unix seconds)
    var sourceTime: Double         // when the source says the value was measured (unix seconds)
    var source: String             // collector, e.g. "idevice-watch (via paired iPhone)"
    var freshness: String          // "live" (measured by the collector at sourceTime) or "source-log" (timestamp from a system log line)
}

/// A stored row joined with its device.
struct HistoryRow {
    var sampleID: Int64
    var deviceKey: String
    var deviceID: String
    var name: String
    var type: String
    var model: String
    var parent: String
    var level: Int
    var charging: Int?
    var charged: Bool
    var acPowered: Bool
    var lowPower: Bool
    var observedAt: Double
    var sourceTime: Double
    var source: String
    var freshness: String
    var sessionID: Int64?
}

/// A device with its newest measurement, for the history window's sidebar.
struct DeviceSummary: Identifiable, Equatable {
    var id: String { deviceKey }
    var deviceKey: String
    var deviceID: String
    var name: String
    var type: String
    var parent: String
    var level: Int
    var charging: Int?
    var charged: Bool
    var lastSourceTime: Double
    var lastObserved: Double
    var source: String
    var freshness: String
    var sampleCount: Int
    var firstSourceTime: Double
    /// All stored identities behind this entry (more than one only for sources with rotating addresses, see DeviceGrouping).
    var deviceKeys: [String] = []
}

struct HistorySummary {
    var path: String
    var schemaVersion: Int
    var devices: Int
    var samples: Int
    var sessions: Int
    var firstObserved: Double?
    var lastObserved: Double?
}

enum HistoryError: Error, CustomStringConvertible {
    case missing(String)
    case sqlite(String)
    case newerSchema(Int)
    var description: String {
        switch self {
        case .missing(let p): return "No battery history database at \(p)."
        case .sqlite(let m): return "SQLite error: \(m)"
        case .newerSchema(let v): return "Database schema v\(v) is newer than this build supports (v\(BatteryHistoryStore.schemaVersion))."
        }
    }
}

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class BatteryHistoryStore: @unchecked Sendable {
    static let schemaVersion = 1

    let path: String
    private var db: OpaquePointer?
    private let readOnly: Bool
    private let queue = DispatchQueue(label: "airbattery.history", qos: .utility)
    private var insertStmt: OpaquePointer?
    private var sessionID: Int64?
    // last stored (level, charging, observedAt) per device, for burst suppression
    private var lastStored: [String: (Int, Int?, Double)] = [:]

    // Surfaced counters; read with `status`.
    private(set) var storedCount = 0
    private(set) var ignoredDuplicateCount = 0
    private(set) var suppressedCount = 0
    private(set) var failureCount = 0
    private(set) var lastError: String?

    /// Standard location: <real home>/Library/Application Support/AirBattery/<app id>/history.sqlite.
    /// Uses the passwd home so a sandboxed process (widget) and the unsandboxed app/CLI agree.
    static func defaultPath(appID: String) -> String {
        var home = NSHomeDirectory()
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { home = String(cString: dir) }
        return "\(home)/Library/Application Support/AirBattery/\(appID)/history.sqlite"
    }

    init(path: String, readOnly: Bool = false) throws {
        self.path = path
        self.readOnly = readOnly
        if readOnly {
            guard FileManager.default.fileExists(atPath: path) else { throw HistoryError.missing(path) }
            try open(flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX)
            sqlite3_busy_timeout(db, 3000)
            let v = try userVersion()
            if v > BatteryHistoryStore.schemaVersion { throw HistoryError.newerSchema(v) }
            if v == 0 { throw HistoryError.sqlite("database has no schema yet (the app has not initialised it)") }
        } else {
            let dir = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try open(flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX)
            sqlite3_busy_timeout(db, 3000)
            try exec("PRAGMA journal_mode=WAL")
            try exec("PRAGMA synchronous=NORMAL")
            try exec("PRAGMA foreign_keys=ON")
            try migrate()
        }
    }

    deinit {
        if let s = insertStmt { sqlite3_finalize(s) }
        if let d = db { sqlite3_close(d) }
    }

    // MARK: - Low level

    private func open(flags: Int32) throws {
        if sqlite3_open_v2(path, &db, flags, nil) != SQLITE_OK {
            let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            throw HistoryError.sqlite(m)
        }
    }

    private func errMsg() -> String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "no database" }

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let m = err.map { String(cString: $0) } ?? errMsg()
            sqlite3_free(err)
            throw HistoryError.sqlite(m)
        }
    }

    private func userVersion() throws -> Int {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { throw HistoryError.sqlite(errMsg()) }
        return Int(sqlite3_column_int(st, 0))
    }

    /// Ordered migrations; index i upgrades schema v(i) to v(i+1). Add new steps at the end.
    private static let migrations: [String] = [
        """
        CREATE TABLE devices(
          id INTEGER PRIMARY KEY,
          device_key TEXT NOT NULL UNIQUE,
          device_id TEXT NOT NULL,
          name TEXT NOT NULL,
          type TEXT NOT NULL,
          model TEXT NOT NULL DEFAULT '',
          parent_name TEXT NOT NULL DEFAULT '',
          first_seen REAL NOT NULL,
          last_seen REAL NOT NULL);
        CREATE TABLE sessions(
          id INTEGER PRIMARY KEY,
          app_id TEXT NOT NULL,
          pid INTEGER NOT NULL,
          started_at REAL NOT NULL,
          ended_at REAL);
        CREATE TABLE samples(
          id INTEGER PRIMARY KEY,
          device_ref INTEGER NOT NULL REFERENCES devices(id),
          session_id INTEGER REFERENCES sessions(id),
          observed_at REAL NOT NULL,
          source_time REAL NOT NULL,
          level INTEGER NOT NULL CHECK(level BETWEEN 0 AND 100),
          charging INTEGER,
          charged INTEGER NOT NULL DEFAULT 0,
          ac_powered INTEGER NOT NULL DEFAULT 0,
          low_power INTEGER NOT NULL DEFAULT 0,
          source TEXT NOT NULL,
          freshness TEXT NOT NULL,
          UNIQUE(device_ref, source_time));
        CREATE INDEX idx_samples_device_time ON samples(device_ref, observed_at);
        CREATE INDEX idx_samples_time ON samples(observed_at);
        """
    ]

    private func migrate() throws {
        var v = try userVersion()
        if v > BatteryHistoryStore.schemaVersion { throw HistoryError.newerSchema(v) }
        while v < BatteryHistoryStore.schemaVersion {
            try exec("BEGIN IMMEDIATE")
            do {
                try exec(BatteryHistoryStore.migrations[v])
                try exec("PRAGMA user_version=\(v + 1)")
                try exec("COMMIT")
            } catch {
                _ = try? exec("ROLLBACK")
                throw error
            }
            v += 1
        }
    }

    // MARK: - Writing (serialized on a private queue; never blocks the caller)

    /// Start a run record. Samples written afterwards reference it. Gaps = time between sessions or between samples.
    func beginSession(appID: String, pid: Int32 = getpid(), at: Double = Date().timeIntervalSince1970) {
        queue.async {
            self.guardedWrite("begin session") {
                // Close any session left open by a crash, using its last sample time (or its start).
                try self.exec("""
                    UPDATE sessions SET ended_at = COALESCE((SELECT MAX(observed_at) FROM samples WHERE session_id = sessions.id), started_at)
                    WHERE ended_at IS NULL
                    """)
                var st: OpaquePointer?
                defer { sqlite3_finalize(st) }
                guard sqlite3_prepare_v2(self.db, "INSERT INTO sessions(app_id,pid,started_at) VALUES(?,?,?)", -1, &st, nil) == SQLITE_OK else { throw HistoryError.sqlite(self.errMsg()) }
                sqlite3_bind_text(st, 1, appID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_int(st, 2, pid)
                sqlite3_bind_double(st, 3, at)
                guard sqlite3_step(st) == SQLITE_DONE else { throw HistoryError.sqlite(self.errMsg()) }
                self.sessionID = sqlite3_last_insert_rowid(self.db)
            }
        }
    }

    func endSession(at: Double = Date().timeIntervalSince1970) {
        queue.sync {
            guard let sid = self.sessionID else { return }
            self.guardedWrite("end session") {
                var st: OpaquePointer?
                defer { sqlite3_finalize(st) }
                guard sqlite3_prepare_v2(self.db, "UPDATE sessions SET ended_at=? WHERE id=?", -1, &st, nil) == SQLITE_OK else { throw HistoryError.sqlite(self.errMsg()) }
                sqlite3_bind_double(st, 1, at)
                sqlite3_bind_int64(st, 2, sid)
                guard sqlite3_step(st) == SQLITE_DONE else { throw HistoryError.sqlite(self.errMsg()) }
                self.sessionID = nil
            }
        }
    }

    /// Queue a sample. Duplicates (same device and source_time) are ignored by a UNIQUE constraint;
    /// "live" bursts with an unchanged level/charging within `minRepeatSeconds` are suppressed.
    func record(_ s: BatterySample, minRepeatSeconds: Double = 20) {
        queue.async { self.recordNow(s, minRepeatSeconds: minRepeatSeconds) }
    }

    /// Wait for queued writes (tests, app shutdown).
    func flush() { queue.sync {} }

    var status: (stored: Int, duplicates: Int, suppressed: Int, failures: Int, lastError: String?) {
        queue.sync { (storedCount, ignoredDuplicateCount, suppressedCount, failureCount, lastError) }
    }

    private func guardedWrite(_ what: String, _ body: () throws -> Void) {
        do { try body() } catch {
            failureCount += 1
            lastError = "\(what): \(error)"
            NSLog("[AirBattery] history write failed (\(what)): \(error)")
            reportFailure("\(what): \(error)")
        }
    }

    private func reportFailure(_ text: String) {
        // Persistently surface failures next to the database (capped so it cannot grow unbounded).
        let logPath = (path as NSString).deletingLastPathComponent + "/history-errors.log"
        let line = "\(BatteryHistory.iso(Date().timeIntervalSince1970)) \(text)\n"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logPath), let size = attrs[.size] as? Int, size > 65536 { try? FileManager.default.removeItem(atPath: logPath) }
        if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? line.write(toFile: logPath, atomically: true, encoding: .utf8) }
    }

    private func recordNow(_ s: BatterySample, minRepeatSeconds: Double) {
        guard !readOnly else { return }
        if s.freshness == "live", let last = lastStored[s.deviceKey], last.0 == s.level, last.1 == s.charging, s.observedAt - last.2 < minRepeatSeconds {
            suppressedCount += 1
            return
        }
        guard (0...100).contains(s.level) else { return }
        guardedWrite("record sample") {
            try self.exec("BEGIN IMMEDIATE")
            do {
                let ref = try self.upsertDevice(s)
                if self.insertStmt == nil {
                    let sql = "INSERT OR IGNORE INTO samples(device_ref,session_id,observed_at,source_time,level,charging,charged,ac_powered,low_power,source,freshness) VALUES(?,?,?,?,?,?,?,?,?,?,?)"
                    guard sqlite3_prepare_v2(self.db, sql, -1, &self.insertStmt, nil) == SQLITE_OK else { throw HistoryError.sqlite(self.errMsg()) }
                }
                let st = self.insertStmt
                sqlite3_reset(st); sqlite3_clear_bindings(st)
                sqlite3_bind_int64(st, 1, ref)
                if let sid = self.sessionID { sqlite3_bind_int64(st, 2, sid) } else { sqlite3_bind_null(st, 2) }
                sqlite3_bind_double(st, 3, s.observedAt)
                sqlite3_bind_double(st, 4, s.sourceTime)
                sqlite3_bind_int(st, 5, Int32(s.level))
                if let c = s.charging { sqlite3_bind_int(st, 6, Int32(c)) } else { sqlite3_bind_null(st, 6) }
                sqlite3_bind_int(st, 7, s.charged ? 1 : 0)
                sqlite3_bind_int(st, 8, s.acPowered ? 1 : 0)
                sqlite3_bind_int(st, 9, s.lowPower ? 1 : 0)
                sqlite3_bind_text(st, 10, s.source, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                sqlite3_bind_text(st, 11, s.freshness, -1, SQLITE_TRANSIENT_DESTRUCTOR)
                guard sqlite3_step(st) == SQLITE_DONE else { throw HistoryError.sqlite(self.errMsg()) }
                let inserted = sqlite3_changes(self.db) > 0
                try self.exec("COMMIT")
                if inserted { self.storedCount += 1; self.lastStored[s.deviceKey] = (s.level, s.charging, s.observedAt) }
                else { self.ignoredDuplicateCount += 1 }
            } catch {
                _ = try? self.exec("ROLLBACK")
                throw error
            }
        }
    }

    private func upsertDevice(_ s: BatterySample) throws -> Int64 {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        let sql = """
            INSERT INTO devices(device_key,device_id,name,type,model,parent_name,first_seen,last_seen) VALUES(?,?,?,?,?,?,?,?)
            ON CONFLICT(device_key) DO UPDATE SET name=excluded.name, type=excluded.type,
              model=CASE WHEN excluded.model<>'' THEN excluded.model ELSE devices.model END,
              parent_name=excluded.parent_name, last_seen=MAX(devices.last_seen, excluded.last_seen)
            RETURNING id
            """
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw HistoryError.sqlite(errMsg()) }
        sqlite3_bind_text(st, 1, s.deviceKey, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(st, 2, s.deviceID, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(st, 3, s.name, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(st, 4, s.type, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(st, 5, s.model ?? "", -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_text(st, 6, s.parent, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        sqlite3_bind_double(st, 7, s.observedAt)
        sqlite3_bind_double(st, 8, s.observedAt)
        guard sqlite3_step(st) == SQLITE_ROW else { throw HistoryError.sqlite(errMsg()) }
        return sqlite3_column_int64(st, 0)
    }

    // MARK: - Reading

    private static let selectColumns = """
        s.id, d.device_key, d.device_id, d.name, d.type, d.model, d.parent_name,
        s.level, s.charging, s.charged, s.ac_powered, s.low_power,
        s.observed_at, s.source_time, s.source, s.freshness, s.session_id
        """

    private func rows(_ sql: String, binds: [Any]) throws -> [HistoryRow] {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { throw HistoryError.sqlite(errMsg()) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as String: sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            default: break
            }
        }
        var out: [HistoryRow] = []
        func text(_ c: Int32) -> String { sqlite3_column_text(st, c).map { String(cString: $0) } ?? "" }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw HistoryError.sqlite(errMsg()) }
            out.append(HistoryRow(
                sampleID: sqlite3_column_int64(st, 0), deviceKey: text(1), deviceID: text(2), name: text(3), type: text(4), model: text(5), parent: text(6),
                level: Int(sqlite3_column_int(st, 7)),
                charging: sqlite3_column_type(st, 8) == SQLITE_NULL ? nil : Int(sqlite3_column_int(st, 8)),
                charged: sqlite3_column_int(st, 9) != 0, acPowered: sqlite3_column_int(st, 10) != 0, lowPower: sqlite3_column_int(st, 11) != 0,
                observedAt: sqlite3_column_double(st, 12), sourceTime: sqlite3_column_double(st, 13),
                source: text(14), freshness: text(15),
                sessionID: sqlite3_column_type(st, 16) == SQLITE_NULL ? nil : sqlite3_column_int64(st, 16)))
        }
        return out
    }

    private static let deviceFilter = "(instr(lower(d.name), lower(?)) > 0 OR lower(d.type) = lower(?) OR d.device_id = ? OR d.device_key = ?)"

    /// Newest sample per device (ordered by parent then name).
    func latest(device: String? = nil, maxAgeSeconds: Double? = nil, now: Double = Date().timeIntervalSince1970) throws -> [HistoryRow] {
        var sql = "SELECT \(Self.selectColumns) FROM samples s JOIN devices d ON d.id = s.device_ref WHERE s.id = (SELECT id FROM samples WHERE device_ref = d.id ORDER BY observed_at DESC, id DESC LIMIT 1)"
        var binds: [Any] = []
        if let device = device { sql += " AND " + Self.deviceFilter; binds += [device, device, device, device] }
        if let age = maxAgeSeconds { sql += " AND s.observed_at >= ?"; binds.append(now - age) }
        sql += " ORDER BY d.parent_name, d.name, d.id"
        return try rows(sql, binds: binds)
    }

    /// Samples in ascending (observed_at, id) order. With a limit, the most recent `limit` matches are returned.
    func history(device: String? = nil, since: Double? = nil, until: Double? = nil, limit: Int = 100) throws -> [HistoryRow] {
        var cond: [String] = []
        var binds: [Any] = []
        if let device = device { cond.append(Self.deviceFilter); binds += [device, device, device, device] }
        if let since = since { cond.append("s.observed_at >= ?"); binds.append(since) }
        if let until = until { cond.append("s.observed_at <= ?"); binds.append(until) }
        let whereSQL = cond.isEmpty ? "" : " WHERE " + cond.joined(separator: " AND ")
        let inner = "SELECT \(Self.selectColumns) FROM samples s JOIN devices d ON d.id = s.device_ref\(whereSQL) ORDER BY s.observed_at DESC, s.id DESC LIMIT ?"
        binds.append(max(1, limit))
        return try rows("SELECT * FROM (\(inner)) ORDER BY 13, 1", binds: binds)  // columns: 13 = observed_at, 1 = id
    }

    // MARK: - Reading for the history window (time axis = source_time)

    /// One entry per known device: its newest *measurement* (by source_time, not by when it was recorded).
    func deviceSummaries() throws -> [DeviceSummary] {
        let latest = try rows("SELECT \(Self.selectColumns) FROM devices d JOIN samples s ON s.id = (SELECT id FROM samples WHERE device_ref = d.id ORDER BY source_time DESC, id DESC LIMIT 1)", binds: [])
        var stats: [String: (Int, Double)] = [:]
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "SELECT d.device_key, COUNT(*), MIN(s.source_time) FROM samples s JOIN devices d ON d.id = s.device_ref GROUP BY d.id", -1, &st, nil) == SQLITE_OK else { throw HistoryError.sqlite(errMsg()) }
        while sqlite3_step(st) == SQLITE_ROW {
            if let k = sqlite3_column_text(st, 0) { stats[String(cString: k)] = (Int(sqlite3_column_int64(st, 1)), sqlite3_column_double(st, 2)) }
        }
        return latest.map { r in
            DeviceSummary(deviceKey: r.deviceKey, deviceID: r.deviceID, name: r.name, type: r.type, parent: r.parent, level: r.level,
                          charging: r.charging, charged: r.charged, lastSourceTime: r.sourceTime, lastObserved: r.observedAt,
                          source: r.source, freshness: r.freshness, sampleCount: stats[r.deviceKey]?.0 ?? 0, firstSourceTime: stats[r.deviceKey]?.1 ?? r.sourceTime, deviceKeys: [r.deviceKey])
        }
    }

    /// Measurements of one device (exact `device_key`) with `from <= source_time <= to`, oldest first.
    /// When more than `limit` rows match, the most recent `limit` are returned and `truncated` is true.
    func chartRows(deviceKey: String, from: Double, to: Double, limit: Int) throws -> (rows: [HistoryRow], truncated: Bool) {
        try chartRows(deviceKeys: [deviceKey], from: from, to: to, limit: limit)
    }

    func chartRows(deviceKeys: [String], from: Double, to: Double, limit: Int) throws -> (rows: [HistoryRow], truncated: Bool) {
        guard !deviceKeys.isEmpty else { return ([], false) }
        let marks = Array(repeating: "?", count: deviceKeys.count).joined(separator: ",")
        let sql = "SELECT * FROM (SELECT \(Self.selectColumns) FROM samples s JOIN devices d ON d.id = s.device_ref WHERE d.device_key IN (\(marks)) AND s.source_time >= ? AND s.source_time <= ? ORDER BY s.source_time DESC, s.id DESC LIMIT ?) ORDER BY 14, 1"
        let got = try rows(sql, binds: deviceKeys as [Any] + [from, to, limit + 1])  // columns: 14 = source_time, 1 = id
        if got.count > limit { return (Array(got.dropFirst(got.count - limit)), true) }
        return (got, false)
    }

    func summary() throws -> HistorySummary {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        let sql = "SELECT (SELECT COUNT(*) FROM devices),(SELECT COUNT(*) FROM samples),(SELECT COUNT(*) FROM sessions),(SELECT MIN(observed_at) FROM samples),(SELECT MAX(observed_at) FROM samples)"
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { throw HistoryError.sqlite(errMsg()) }
        let hasRange = sqlite3_column_type(st, 3) != SQLITE_NULL
        return HistorySummary(path: path, schemaVersion: try userVersion(), devices: Int(sqlite3_column_int(st, 0)), samples: Int(sqlite3_column_int(st, 1)),
                              sessions: Int(sqlite3_column_int(st, 2)),
                              firstObserved: hasRange ? sqlite3_column_double(st, 3) : nil, lastObserved: hasRange ? sqlite3_column_double(st, 4) : nil)
    }
}

/// Process-wide access for the running app.
enum BatteryHistory {
    /// App ID that selects the database folder. AIRBATTERY_APP_ID wins (CLI/tests), then the host bundle
    /// (the CLI inside an .app is resolved from its own path), then the upstream default.
    static var appID: String {
        resolveAppID(environment: ProcessInfo.processInfo.environment["AIRBATTERY_APP_ID"], bundleID: Bundle.main.bundleIdentifier,
                     executable: CommandLine.arguments.first ?? "")
    }

    static func resolveAppID(environment: String?, bundleID: String?, executable: String) -> String {
        if let e = environment, !e.isEmpty { return e }
        if let id = bundleID { return id.hasSuffix(".widget") ? String(id.dropLast(".widget".count)) : id }
        var p = URL(fileURLWithPath: executable).resolvingSymlinksInPath()
        while p.pathComponents.count > 1 {
            if p.pathExtension == "app", let id = Bundle(url: p)?.bundleIdentifier { return id }
            p.deleteLastPathComponent()
        }
        return "com.lihaoyun6.AirBattery"
    }

    static func widgetBundleID(forAppID id: String) -> String { id + ".widget" }

    static let shared: BatteryHistoryStore? = {
        let path = ProcessInfo.processInfo.environment["AIRBATTERY_DB"] ?? BatteryHistoryStore.defaultPath(appID: appID)
        do { return try BatteryHistoryStore(path: path) } catch {
            NSLog("[AirBattery] history database unavailable at \(path): \(error)")
            return nil
        }
    }()

    static func iso(_ t: Double) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds, .withTimeZone]
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    /// Accepts epoch seconds, ISO-8601, "YYYY-MM-DD[ HH:mm[:ss]]" (local time) or a relative age like 30m, 6h, 2d.
    static func parseTime(_ text: String, now: Double = Date().timeIntervalSince1970) -> Double? {
        let t = text.trimmingCharacters(in: .whitespaces)
        if let v = Double(t), v > 1_000_000_000 { return v }
        if let unit = t.last, let n = Double(t.dropLast()), ["m": 60.0, "h": 3600.0, "d": 86400.0, "w": 604800.0][String(unit)] != nil {
            return now - n * ["m": 60.0, "h": 3600.0, "d": 86400.0, "w": 604800.0][String(unit)]!
        }
        for opts: ISO8601DateFormatter.Options in [[.withInternetDateTime, .withFractionalSeconds], [.withInternetDateTime]] {
            let f = ISO8601DateFormatter(); f.formatOptions = opts
            if let d = f.date(from: t) { return d.timeIntervalSince1970 }
        }
        for fmt in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd"] {
            let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current; f.dateFormat = fmt
            if let d = f.date(from: t) { return d.timeIntervalSince1970 }
        }
        return nil
    }
}
