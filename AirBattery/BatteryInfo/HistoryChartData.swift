//
//  HistoryChartData.swift
//  AirBattery (local development addition)
//
//  Turns stored measurements into chart-ready data. Foundation only, so it is unit-tested by
//  tests/run-history-tests.sh without the app.
//
//  Time axis: every point is placed at its `source_time` (when the source measured the value). A value
//  replayed from an old bluetoothd log line therefore appears where it was measured, not where it was
//  recorded. `observed_at` (when AirBattery stored it) is only a tie-breaker and shown in the readings table.
//
//  Continuity rules (nothing is interpolated):
//  - A line only connects consecutive *live* measurements. It is cut when two neighbours are more than
//    `gapSeconds` apart, or when they belong to different app sessions and are more than `sessionGapSeconds`
//    apart (the app was not running, continuity unknown).
//  - `source-log` measurements are "last logged" events, not a continuous series: they are drawn as separate
//    markers and never joined to a line.
//  - Downsampling (only when there are more than `maxPoints` live points) keeps, for each time bucket, the first,
//    last, lowest and highest value plus every point where the charging state changes, so drops and charging
//    boundaries survive. The bucket width is reported in `bucketSeconds`.
//
import Foundation

struct ChartPoint: Identifiable, Equatable {
    var id: Int64                 // sample id
    var time: Double              // source_time, unix seconds
    var observed: Double
    var level: Int
    var charging: Int?            // nil = unknown
    var charged: Bool
    var freshness: String         // "live" | "source-log"
    var source: String
    var session: Int64?
    var date: Date { Date(timeIntervalSince1970: time) }
}

struct ChartSegment: Identifiable, Equatable {
    var id: Int
    var points: [ChartPoint]
}

struct ChargingInterval: Identifiable, Equatable {
    var id: Int
    var start: Double
    var end: Double
}

struct ChartData: Equatable {
    var segments: [ChartSegment] = []       // lines (>= 2 points each, after downsampling)
    var markers: [ChartPoint] = []          // single live points + all source-log points (no line)
    var charging: [ChargingInterval] = []   // from live data, before downsampling
    var measurementCount = 0                // rows in the range
    var plottedCount = 0                    // points drawn
    var bucketSeconds: Double? = nil        // set when downsampled
    var gapCount = 0                        // breaks between live segments
    var coveredSeconds: Double = 0          // sum of live segment spans
    var minLevel: Int? = nil
    var maxLevel: Int? = nil
    var firstTime: Double? = nil
    var lastTime: Double? = nil
    var truncated = false                   // query hit its row limit; older rows omitted
    /// Every drawn point in time order, for hover lookup.
    var hoverPoints: [ChartPoint] = []

    static let empty = ChartData()
}

enum ChartBuilder {
    static let defaultGap: Double = 10 * 60
    static let defaultSessionGap: Double = 2 * 60

    static func point(_ r: HistoryRow) -> ChartPoint {
        ChartPoint(id: r.sampleID, time: r.sourceTime, observed: r.observedAt, level: r.level, charging: r.charging,
                   charged: r.charged, freshness: r.freshness, source: r.source, session: r.sessionID)
    }

    static func build(rows: [HistoryRow], maxPoints: Int = 720, gapSeconds: Double = defaultGap,
                      sessionGapSeconds: Double = defaultSessionGap, truncated: Bool = false) -> ChartData {
        var out = ChartData()
        out.truncated = truncated
        out.measurementCount = rows.count
        guard !rows.isEmpty else { return out }
        let sorted = rows.sorted { ($0.sourceTime, $0.sampleID) < ($1.sourceTime, $1.sampleID) }
        out.firstTime = sorted.first!.sourceTime
        out.lastTime = sorted.last!.sourceTime
        out.minLevel = sorted.map { $0.level }.min()
        out.maxLevel = sorted.map { $0.level }.max()

        var live: [ChartPoint] = []
        var logPoints: [ChartPoint] = []
        for r in sorted { if r.freshness == "source-log" { logPoints.append(point(r)) } else { live.append(point(r)) } }

        // 1. split live points into continuous runs
        var runs: [[ChartPoint]] = []
        for p in live {
            if let prev = runs.last?.last {
                let gap = p.time - prev.time
                let newSession = p.session != prev.session
                if gap > gapSeconds || (newSession && gap > sessionGapSeconds) { runs.append([p]); continue }
                runs[runs.count - 1].append(p)
            } else { runs.append([p]) }
        }
        out.gapCount = max(0, runs.count - 1)
        out.coveredSeconds = runs.reduce(0) { $0 + (($1.last?.time ?? 0) - ($1.first?.time ?? 0)) }

        // 2. charging intervals from the full-resolution runs
        var cid = 0
        for run in runs {
            var start: Double? = nil, end: Double = 0
            for p in run {
                if p.charging == 1 { if start == nil { start = p.time }; end = p.time }
                else if let s = start { out.charging.append(ChargingInterval(id: cid, start: s, end: end)); cid += 1; start = nil }
            }
            if let s = start { out.charging.append(ChargingInterval(id: cid, start: s, end: end)); cid += 1 }
        }

        // 3. downsample if needed
        var plottedRuns = runs
        if live.count > maxPoints, let first = live.first, let last = live.last {
            let span = max(1, last.time - first.time)
            let bucket = max(60, ceil(span / Double(max(1, maxPoints / 4)) / 60) * 60)
            out.bucketSeconds = bucket
            plottedRuns = runs.map { downsample($0, bucket: bucket) }
        }

        // 4. segments vs lone markers
        var sid = 0
        for run in plottedRuns {
            if run.count >= 2 { out.segments.append(ChartSegment(id: sid, points: run)); sid += 1 }
            else { out.markers.append(contentsOf: run) }
        }
        out.markers.append(contentsOf: logPoints)
        out.markers.sort { ($0.time, $0.id) < ($1.time, $1.id) }
        out.plottedCount = out.segments.reduce(0) { $0 + $1.points.count } + out.markers.count
        out.hoverPoints = (out.segments.flatMap { $0.points } + out.markers).sorted { ($0.time, $0.id) < ($1.time, $1.id) }
        return out
    }

    /// Keep first, last, min, max of each bucket and every charging-state change.
    static func downsample(_ run: [ChartPoint], bucket: Double) -> [ChartPoint] {
        guard run.count > 2 else { return run }
        var keep = Set<Int>()           // indices
        var i = 0
        while i < run.count {
            let b = floor(run[i].time / bucket)
            var j = i, lo = i, hi = i
            while j + 1 < run.count, floor(run[j + 1].time / bucket) == b {
                j += 1
                if run[j].level < run[lo].level { lo = j }
                if run[j].level > run[hi].level { hi = j }
            }
            keep.insert(i); keep.insert(j); keep.insert(lo); keep.insert(hi)
            i = j + 1
        }
        for k in 1..<run.count where run[k].charging != run[k - 1].charging || run[k].charged != run[k - 1].charged {
            keep.insert(k - 1); keep.insert(k)
        }
        return keep.sorted().map { run[$0] }
    }

    /// Nearest drawn point to `time` (binary search); nil when there is none.
    static func nearest(in points: [ChartPoint], to time: Double) -> ChartPoint? {
        guard !points.isEmpty else { return nil }
        var lo = 0, hi = points.count - 1
        while lo < hi { let mid = (lo + hi) / 2; if points[mid].time < time { lo = mid + 1 } else { hi = mid } }
        if lo > 0, abs(points[lo - 1].time - time) <= abs(points[lo].time - time) { return points[lo - 1] }
        return points[lo]
    }

    /// Plain-language charge state. "unknown" stays unknown.
    static func chargeText(charging: Int?, charged: Bool) -> String {
        if charged { return "Fully charged" }
        guard let c = charging else { return "Charge state unknown" }
        return c == 0 ? "Not charging" : "Charging"
    }
}

/// Sidebar identity. Devices are keyed by their stable identifier. The one exception: Bluetooth LE advertisement
/// sources (AirPods) use rotating random addresses, so the same physical device appears under several identifiers.
/// Entries from that source with the same type, name and parent are merged into one (newest first).
enum DeviceGrouping {
    static let rotatingSources: Set<String> = ["apple-ble-advertisement"]

    static func merge(_ devices: [DeviceSummary]) -> [DeviceSummary] {
        var out: [DeviceSummary] = []
        var index: [String: Int] = [:]
        for d in devices.sorted(by: { $0.lastSourceTime > $1.lastSourceTime }) {
            guard rotatingSources.contains(d.source) else { out.append(d); continue }
            let k = "\(d.type)|\(d.name)|\(d.parent)"
            if let i = index[k] {
                out[i].deviceKeys.append(contentsOf: d.deviceKeys)
                out[i].sampleCount += d.sampleCount
                out[i].firstSourceTime = min(out[i].firstSourceTime, d.firstSourceTime)
            } else { index[k] = out.count; out.append(d) }
        }
        return out
    }
}
