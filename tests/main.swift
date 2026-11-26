// Focused persistence tests for BatteryHistory.swift. Uses only temporary fixture databases.
// Run: tests/run-history-tests.sh
import Foundation
import SQLite3

var failures = 0
func check(_ cond: @autoclosure () throws -> Bool, _ msg: String, line: Int = #line) rethrows {
    if try cond() { print("PASS  \(msg)") } else { print("FAIL  \(msg) (line \(line))"); failures += 1 }
}

let tmp = NSTemporaryDirectory() + "ab-history-tests-\(getpid())"
try? FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(atPath: tmp) }
func dbPath(_ n: String) -> String { "\(tmp)/\(n)/history.sqlite" }

func sample(key: String = "Watch:W1", name: String = "Test Watch", type: String = "Watch", level: Int, charging: Int? = 0,
            observed: Double, source: Double? = nil, freshness: String = "live") -> BatterySample {
    BatterySample(deviceKey: key, deviceID: key, name: name, type: type, model: nil, parent: "Phone", level: level, charging: charging, charged: false,
                  acPowered: false, lowPower: false, observedAt: observed, sourceTime: source ?? observed, source: "fixture", freshness: freshness)
}

do {
    // 1. create + schema
    let p = dbPath("a")
    let s = try BatteryHistoryStore(path: p)
    var sm = try s.summary()
    check(sm.schemaVersion == 1 && sm.samples == 0, "new database has schema v1 and no rows")
    check((try? FileManager.default.attributesOfItem(atPath: (p as NSString).deletingLastPathComponent)[.posixPermissions] as? Int) == 0o700, "database directory is private (0700)")

    // 2. equal percentage with new source time is kept; same source time is a duplicate
    s.beginSession(appID: "test.app", pid: 1, at: 1000)
    s.record(sample(level: 70, observed: 1000))
    s.record(sample(level: 70, observed: 1100))            // same level, new measurement -> kept
    s.record(sample(level: 70, observed: 1100))            // identical re-submit inside the burst window -> suppressed
    s.record(sample(level: 70, observed: 1100), minRepeatSeconds: 0)  // identical re-submit past burst check -> ignored by UNIQUE(device, source_time)
    s.record(sample(level: 69, charging: 1, observed: 1200))
    s.record(sample(level: 68, charging: nil, observed: 1300))
    s.flush()
    sm = try s.summary()
    check(sm.samples == 4, "equal-percentage measurement kept, identical re-submit ignored (rows=\(sm.samples))")
    check(s.status.duplicates == 1 && s.status.suppressed == 1 && s.status.failures == 0, "re-submit suppressed once and ignored once as duplicate, no failures")

    // 3. burst suppression for live samples (same level+charging within window)
    s.record(sample(level: 68, charging: nil, observed: 1305))
    s.flush()
    check(s.status.suppressed == 2, "unchanged live value within 20s is suppressed")
    s.record(sample(level: 68, charging: nil, observed: 1330))
    s.flush()
    try check(try s.summary().samples == 5, "unchanged live value after the window is stored")

    // 4. charging unknown stays unknown
    let hist = try s.history()
    check(hist.map { $0.charging } == [0, 0, 1, nil, nil], "charging 0/1/unknown round-trips (unknown is NULL)")
    check(hist.map { $0.observedAt } == hist.map { $0.observedAt }.sorted(), "history is ordered oldest first")

    // 5. source-log: observed vs source time are distinct and dedup by source time
    s.record(sample(key: "Headset:H1", name: "Headset X", type: "Headphone", level: 40, observed: 2000, source: 1500, freshness: "source-log"))
    s.record(sample(key: "Headset:H1", name: "Headset X", type: "Headphone", level: 40, observed: 2100, source: 1500, freshness: "source-log"))  // replayed log line
    s.flush()
    let hs = try s.history(device: "headphone")
    check(hs.count == 1 && hs[0].observedAt == 2000 && hs[0].sourceTime == 1500, "replayed log line stored once; observed (2000) and source time (1500) kept separate")

    // 6. latest vs history
    let latest = try s.latest()
    check(latest.count == 2, "latest returns one row per device")
    check(latest.first(where: { $0.deviceKey == "Watch:W1" })?.level == 68, "latest Watch row is the newest observation")
    try check(try s.history(device: "watch", limit: 2).map { $0.observedAt } == [1300, 1330], "limit returns the most recent N, oldest first")
    try check(try s.history(device: "Watch", since: 1150, until: 1250).count == 1, "since/until window filter")
    try check(try s.history(device: "nonexistent").isEmpty, "unmatched device filter returns nothing")
    try check(try s.latest(maxAgeSeconds: 100, now: 2050).map { $0.deviceKey } == ["Headset:H1"], "latest max-age hides devices not observed recently")

    // 7. restart durability + session handling (previous session left open = crash)
    s.flush()
    let before = try s.summary().samples
    let s2 = try BatteryHistoryStore(path: p)
    try check(try s2.summary().samples == before, "rows survive reopen (\(before))")
    s2.beginSession(appID: "test.app", pid: 2, at: 5000)
    s2.record(sample(level: 67, charging: nil, observed: 5001))
    s2.record(sample(key: "Headset:H1", name: "Headset X", type: "Headphone", level: 40, observed: 5002, source: 1500, freshness: "source-log")) // same log line again after restart
    s2.flush()
    sm = try s2.summary()
    check(sm.sessions == 2 && sm.samples == before + 1, "second session recorded; replayed log line after restart not duplicated")
    var st: OpaquePointer?
    var db: OpaquePointer?
    sqlite3_open_v2(p, &db, SQLITE_OPEN_READONLY, nil)
    sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sessions WHERE ended_at IS NULL", -1, &st, nil); sqlite3_step(st)
    check(sqlite3_column_int(st, 0) == 1, "crashed session closed on next start; only the current one is open")
    sqlite3_finalize(st); sqlite3_close(db)
    s2.endSession(at: 5100)

    // 8. read-only access and error paths
    let ro = try BatteryHistoryStore(path: p, readOnly: true)
    ro.record(sample(level: 1, observed: 9000)); ro.flush()
    try check(try ro.summary().samples == before + 1, "read-only store ignores writes")
    do { _ = try BatteryHistoryStore(path: dbPath("missing"), readOnly: true); check(false, "missing database throws") }
    catch HistoryError.missing { check(true, "missing database gives an actionable .missing error") }
    // newer schema refused
    let np = dbPath("newer"); try FileManager.default.createDirectory(atPath: (np as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
    var ndb: OpaquePointer?; sqlite3_open(np, &ndb); sqlite3_exec(ndb, "PRAGMA user_version=99", nil, nil, nil); sqlite3_close(ndb)
    do { _ = try BatteryHistoryStore(path: np); check(false, "newer schema refused") } catch HistoryError.newerSchema(let v) { check(v == 99, "newer schema (v99) refused instead of modified") }

    // 9. concurrent writer + reader (WAL)
    let cp = dbPath("conc")
    let w = try BatteryHistoryStore(path: cp)
    w.beginSession(appID: "test.app", pid: 3, at: 1)
    let readerErrors = NSLock(); var errs = 0; var maxSeen = 0
    let done = DispatchSemaphore(value: 0)
    let reader = try BatteryHistoryStore(path: cp, readOnly: true)
    DispatchQueue.global().async {
        for _ in 0..<300 {
            do { maxSeen = max(maxSeen, try reader.summary().samples); _ = try reader.latest(); _ = try reader.history(limit: 50) } catch { readerErrors.lock(); errs += 1; readerErrors.unlock() }
            usleep(2000)
        }
        done.signal()
    }
    for i in 0..<400 { w.record(sample(level: 100 - (i % 100), observed: Double(10_000 + i * 60))) }
    w.flush(); done.wait()
    check(errs == 0, "concurrent reader saw no errors while writer appended (reader max rows seen \(maxSeen))")
    try check(try w.summary().samples >= 395 && w.status.failures == 0, "all writes committed (\(try w.summary().samples)/400 minus equal-level suppression), no failures")
} catch {
    print("FAIL  unexpected error: \(error)"); failures += 1
}

// 11. history-window queries and chart construction (isolated fixture)
func row(_ id: Int64, t: Double, level: Int, charging: Int? = 0, fresh: String = "live", session: Int64? = 1, observed: Double? = nil) -> HistoryRow {
    HistoryRow(sampleID: id, deviceKey: "Watch:W1", deviceID: "W", name: "W", type: "Watch", model: "", parent: "", level: level, charging: charging,
               charged: false, acPowered: false, lowPower: false, observedAt: observed ?? t, sourceTime: t, source: "fixture", freshness: fresh, sessionID: session)
}
do {
    let p = dbPath("chart")
    let s = try BatteryHistoryStore(path: p)
    s.beginSession(appID: "t", pid: 1, at: 0)
    for i in 0..<10 { s.record(sample(level: 90 - i, observed: 1000 + Double(i) * 60), minRepeatSeconds: 0) }
    s.record(sample(key: "Phone:P", name: "Phone", type: "iPhone", level: 50, observed: 900), minRepeatSeconds: 0)
    // log replay: recorded late (observed 5000) but measured early (source 1010)
    s.record(sample(key: "Phone:P", name: "Phone", type: "iPhone", level: 55, observed: 5000, source: 800, freshness: "source-log"), minRepeatSeconds: 0)
    s.flush()
    let ro = try BatteryHistoryStore(path: p, readOnly: true)
    let all = try ro.chartRows(deviceKey: "Watch:W1", from: 0, to: 1e9, limit: 100)
    check(all.rows.count == 10 && !all.truncated, "chartRows returns the device's rows only")
    check(all.rows.map { $0.sourceTime } == all.rows.map { $0.sourceTime }.sorted(), "chartRows are ordered oldest first")
    let win = try ro.chartRows(deviceKey: "Watch:W1", from: 1120, to: 1300, limit: 100)
    check(win.rows.map { $0.sourceTime } == [1120, 1180, 1240, 1300], "chartRows honours inclusive from/to bounds")
    let lim = try ro.chartRows(deviceKey: "Watch:W1", from: 0, to: 1e9, limit: 3)
    check(lim.truncated && lim.rows.map { $0.sourceTime } == [1420, 1480, 1540], "limit keeps the most recent rows, flags truncation, stays ordered")
    try check(try ro.chartRows(deviceKey: "Nobody", from: 0, to: 1e9, limit: 5).rows.isEmpty, "unknown device gives empty history")
    try check(try ro.chartRows(deviceKey: "Watch:W", from: 0, to: 1e9, limit: 5).rows.isEmpty, "device_key match is exact (no substring)")
    let sums = try ro.deviceSummaries()
    check(sums.count == 2, "deviceSummaries lists each device once")
    let ph = sums.first(where: { $0.deviceKey == "Phone:P" })
    check(ph?.lastSourceTime == 900 && ph?.level == 50 && ph?.sampleCount == 2, "summary uses newest source_time (900), not newest observed_at (5000)")
    check(sums.first(where: { $0.deviceKey == "Watch:W1" })?.firstSourceTime == 1000, "summary first measurement time")
}

do {
    // gaps, sessions, charging intervals
    var rows: [HistoryRow] = []
    var id: Int64 = 1
    for i in 0..<5 { rows.append(row(id, t: Double(i) * 60, level: 80 - i)); id += 1 }            // 0...240 live
    for i in 0..<3 { rows.append(row(id, t: 5000 + Double(i) * 60, level: 70, charging: 1)); id += 1 } // after a 4760 s gap, charging
    rows.append(row(id, t: 5300, level: 71, charging: nil)); id += 1                                  // unknown charge state
    rows.append(row(id, t: 5330, level: 71, session: 2)); id += 1                                     // new session 30 s later (< 2 min): continuous
    rows.append(row(id, t: 5600, level: 70, session: 3)); id += 1                                     // new session after 270 s: break
    rows.append(row(id, t: 100, level: 33, fresh: "source-log", observed: 9000)); id += 1             // old log event
    let d = ChartBuilder.build(rows: rows)
    check(d.measurementCount == 12 && d.gapCount == 2, "gap > 10 min and session change after > 2 min both break the line (gaps=\(d.gapCount))")
    check(d.segments.count == 2 && d.segments[0].points.count == 5, "two continuous segments; first has the 5 early points")
    check(d.markers.contains(where: { $0.freshness == "source-log" && $0.time == 100 }), "source-log value is a marker at its source time, not joined to a line")
    check(!d.segments.flatMap { $0.points }.contains(where: { $0.freshness == "source-log" }), "no source-log point inside a line")
    check(d.markers.contains(where: { $0.time == 5600 }), "a lone point after a break is drawn as a marker")
    check(d.charging.count == 1 && d.charging[0].start == 5000 && d.charging[0].end == 5120, "charging interval from consecutive charging=1 points; unknown ends it")
    check(d.segments[1].points.first(where: { $0.time == 5300 })?.charging == nil, "unknown charge state survives as nil")
    check(d.minLevel == 33 && d.maxLevel == 80 && d.firstTime == 0 && d.lastTime == 5600, "range summary values")
    check(d.hoverPoints.map { $0.time } == d.hoverPoints.map { $0.time }.sorted(), "hover points are time ordered")
    check(ChartBuilder.nearest(in: d.hoverPoints, to: 118)?.time == 120, "nearest point lookup")
    check(ChartBuilder.nearest(in: [], to: 1) == nil, "nearest on empty is nil")
    check(ChartBuilder.chargeText(charging: nil, charged: false) == "Charge state unknown" && ChartBuilder.chargeText(charging: 0, charged: false) == "Not charging", "charge text keeps unknown distinct from not charging")
    let e = ChartBuilder.build(rows: [])
    check(e == ChartData.empty && e.plottedCount == 0, "empty history builds an empty chart")
    let one = ChartBuilder.build(rows: [row(1, t: 10, level: 50)])
    check(one.segments.isEmpty && one.markers.count == 1, "a single measurement is a marker, not a line")
}

do {
    // downsampling keeps drops, spikes and charging boundaries
    var rows: [HistoryRow] = []
    for i in 0..<6000 {
        var lvl = 80
        var ch: Int? = 0
        if i == 2501 { lvl = 12 }                 // one-sample dip
        if i == 4003 { lvl = 99 }                 // one-sample spike
        if i >= 5000 { ch = 1; lvl = 40 + (i - 5000) / 50 }
        rows.append(row(Int64(i + 1), t: Double(i) * 30, level: lvl, charging: ch))
    }
    let d = ChartBuilder.build(rows: rows, maxPoints: 600)
    check(d.bucketSeconds != nil && d.plottedCount < 1600, "6000 points are downsampled (plotted \(d.plottedCount), bucket \(d.bucketSeconds ?? 0) s)")
    check(d.measurementCount == 6000, "measurement count still reports all rows")
    let pts = d.segments.flatMap { $0.points }
    check(pts.contains(where: { $0.level == 12 }) && pts.contains(where: { $0.level == 99 }), "min/max in a bucket survive downsampling")
    check(pts.contains(where: { $0.time == 4970 * 30 || $0.time == 4999 * 30 }) && pts.contains(where: { $0.time == 5000 * 30 }), "charging boundary points kept")
    check(d.charging.count == 1 && d.charging[0].start == 5000 * 30, "charging interval computed from full-resolution data")
    check(d.segments.count == 1 && d.gapCount == 0, "downsampling does not create or hide gaps")
    let small = ChartBuilder.build(rows: Array(rows.prefix(100)), maxPoints: 600)
    check(small.bucketSeconds == nil && small.plottedCount == 100, "small histories are not downsampled")
}

// 12. identity merge for rotating-address sources
do {
    func dev(_ key: String, _ name: String, source: String, last: Double, count: Int = 10) -> DeviceSummary {
        DeviceSummary(deviceKey: key, deviceID: key, name: name, type: "ap_case", parent: "", level: 50, charging: 0, charged: false, lastSourceTime: last,
                      lastObserved: last, source: source, freshness: "live", sampleCount: count, firstSourceTime: last - 100, deviceKeys: [key])
    }
    let m = DeviceGrouping.merge([dev("a", "Pods", source: "apple-ble-advertisement", last: 100), dev("b", "Pods", source: "apple-ble-advertisement", last: 500),
                                  dev("c", "iPad", source: "idevice", last: 300), dev("d", "iPad", source: "idevice", last: 200)])
    check(m.count == 3, "rotating-address entries with the same name merge; same-name iDevices stay separate (\(m.count))")
    let pods = m.first(where: { $0.name == "Pods" })
    check(pods?.deviceKey == "b" && Set(pods?.deviceKeys ?? []) == ["a", "b"] && pods?.sampleCount == 20 && pods?.firstSourceTime == 0, "merged entry is the newest identity and keeps every key")
}

// 13. bundle id resolution and the widget snapshot location
check(BatteryHistory.resolveAppID(environment: nil, bundleID: "x.AirBattery", executable: "") == "x.AirBattery", "app id from the app bundle")
check(BatteryHistory.resolveAppID(environment: nil, bundleID: "x.AirBattery.widget", executable: "") == "x.AirBattery", "app id from the widget bundle")
check(BatteryHistory.resolveAppID(environment: "y.App", bundleID: "x.AirBattery", executable: "") == "y.App", "environment override wins")
check(BatteryHistory.resolveAppID(environment: "", bundleID: nil, executable: "/nonexistent/abt") == "com.lihaoyun6.AirBattery", "upstream default without bundle")
check(BatteryHistory.widgetBundleID(forAppID: "com.lihaoyun6.AirBattery") == "com.lihaoyun6.AirBattery.widget", "widget container id matches upstream's for the upstream app id")
check(BatteryHistory.widgetBundleID(forAppID: BatteryHistory.resolveAppID(environment: nil, bundleID: "x.AirBattery.widget", executable: "")) == "x.AirBattery.widget", "app and widget agree on the widget container")

// 10. time parsing
let now = 1_800_000_000.0
check(BatteryHistory.parseTime("2h", now: now) == now - 7200, "parseTime relative hours")
check(BatteryHistory.parseTime("1800000000", now: now) == now, "parseTime epoch")
check(BatteryHistory.parseTime("2026-11-22T14:02:00+08:00") == 1_795_327_320, "parseTime ISO-8601 with offset")
check(BatteryHistory.parseTime("garbage") == nil, "parseTime rejects garbage")

print(failures == 0 ? "\nALL TESTS PASSED" : "\n\(failures) TEST(S) FAILED")
exit(failures == 0 ? 0 : 1)
