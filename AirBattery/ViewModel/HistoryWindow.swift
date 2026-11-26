//
//  HistoryWindow.swift
//  AirBattery (local development addition)
//
//  The main "battery history" window: sidebar of known devices + detail with a Swift Charts line chart and a
//  readings table, both fed from the SQLite history (BatteryHistory.swift). Needs macOS 13 (Swift Charts,
//  NavigationSplitView). All database work runs off the main thread on a private read-only connection; a newer
//  request or a device/range change makes older results obsolete (they are discarded, never applied).
//
import SwiftUI
import Charts
import AppKit
import os

// MARK: - Model

enum HistoryRange: String, CaseIterable, Identifiable {
    case hour = "1h", day = "24h", week = "7d", month = "30d"
    var id: String { rawValue }
    var seconds: Double { switch self { case .hour: return 3600; case .day: return 86400; case .week: return 7 * 86400; case .month: return 30 * 86400 } }
    var title: String { rawValue }
    var longTitle: String { switch self { case .hour: return "Last hour"; case .day: return "Last 24 hours"; case .week: return "Last 7 days"; case .month: return "Last 30 days" } }
    var axisFormat: Date.FormatStyle {
        switch self {
        case .hour, .day: return .dateTime.hour().minute()
        case .week: return .dateTime.weekday(.abbreviated).day()
        case .month: return .dateTime.month(.abbreviated).day()
        }
    }
}

struct SourceDetail: Identifiable, Equatable {
    var id: String { source }
    var source: String
    var count: Int
    var first: Double
    var last: Double
    var note: String?
}

struct HistorySnapshot {
    var devices: [DeviceSummary]
    var selection: String?
    var chart: ChartData
    var table: [ChartPoint]
    var tableTotal: Int
    var sources: [SourceDetail]
    var from: Double
    var to: Double
}

final class HistoryModel: ObservableObject {
    enum Phase: Equatable { case loading, ready, missing(String), failed(String) }

    @Published var phase: Phase = .loading
    @Published var devices: [DeviceSummary] = []
    @Published var chart: ChartData = .empty
    @Published var table: [ChartPoint] = []
    @Published var tableTotal = 0
    @Published var sources: [SourceDetail] = []
    @Published var domain: ClosedRange<Date> = Date().addingTimeInterval(-86400)...Date()
    @Published var isLoading = false
    @Published var lastRefresh: Date?
    @Published var selection: String? { didSet { if !applying && oldValue != selection { UserDefaults.standard.set(selection, forKey: "history.selectedDevice"); refresh() } } }
    @Published var range: HistoryRange { didSet { if oldValue != range { UserDefaults.standard.set(range.rawValue, forKey: "history.range"); refresh() } } }
    var windowVisible = true

    private var applying = false
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    let dbPath: String
    static let chartRowLimit = 200_000
    static let tableRowLimit = 1000

    init(dbPath: String? = nil) {
        self.dbPath = dbPath ?? BatteryHistory.shared?.path ?? BatteryHistoryStore.defaultPath(appID: BatteryHistory.appID)
        self.range = HistoryRange(rawValue: UserDefaults.standard.string(forKey: "history.range") ?? "") ?? .day
        self.selection = UserDefaults.standard.string(forKey: "history.selectedDevice")
    }

    deinit { loadTask?.cancel() }

    /// Start a (re)load. Any load still in flight becomes obsolete: its result is dropped.
    func refresh() {
        generation += 1
        let gen = generation
        loadTask?.cancel()
        isLoading = true
        let path = dbPath, key = selection, range = range, now = Date().timeIntervalSince1970
        loadTask = Task { @MainActor [weak self] in
            let result: Result<HistorySnapshot, Error> = await Task.detached(priority: .userInitiated) {
                do { return .success(try HistoryModel.load(path: path, selection: key, range: range, now: now)) }
                catch { return .failure(error) }
            }.value
            guard !Task.isCancelled, let self = self, self.generation == gen else { return }
            self.apply(result)
        }
    }

    @MainActor private func apply(_ result: Result<HistorySnapshot, Error>) {
        isLoading = false
        switch result {
        case .success(let s):
            applying = true
            devices = s.devices
            if selection != s.selection { selection = s.selection }
            applying = false
            chart = s.chart; table = s.table; tableTotal = s.tableTotal; sources = s.sources
            domain = Date(timeIntervalSince1970: s.from)...Date(timeIntervalSince1970: s.to)
            lastRefresh = Date()
            phase = .ready
        case .failure(let e):
            if case HistoryError.missing(let p) = e { phase = .missing(p) } else { phase = .failed("\(e)") }
            devices = []; chart = .empty; table = []; sources = []
        }
    }

    /// Runs on a background thread with its own read-only connection.
    static func load(path: String, selection: String?, range: HistoryRange, now: Double) throws -> HistorySnapshot {
        guard FileManager.default.fileExists(atPath: path) else { throw HistoryError.missing(path) }
        let store = try BatteryHistoryStore(path: path, readOnly: true)
        let devices = DeviceGrouping.merge(try store.deviceSummaries()).sorted { a, b in
            let la = now - a.lastSourceTime < activeWindow, lb = now - b.lastSourceTime < activeWindow
            if la != lb { return la }
            if la { return a.name.localizedStandardCompare(b.name) == .orderedAscending }
            return a.lastSourceTime > b.lastSourceTime
        }
        let chosen = devices.first(where: { $0.deviceKeys.contains(selection ?? "") }) ?? devices.first
        let key = chosen?.deviceKey
        let from = now - range.seconds, to = now
        var chart = ChartData.empty, table: [ChartPoint] = [], total = 0, sources: [SourceDetail] = []
        if let key = key {
            let got = try store.chartRows(deviceKeys: chosen?.deviceKeys ?? [key], from: from, to: to + 60, limit: chartRowLimit)
            chart = ChartBuilder.build(rows: got.rows, truncated: got.truncated)
            total = got.rows.count
            table = got.rows.suffix(tableRowLimit).reversed().map(ChartBuilder.point)
            var by: [String: SourceDetail] = [:]
            for r in got.rows {
                if var d = by[r.source] { d.count += 1; d.first = min(d.first, r.sourceTime); d.last = max(d.last, r.sourceTime); by[r.source] = d }
                else { by[r.source] = SourceDetail(source: r.source, count: 1, first: r.sourceTime, last: r.sourceTime, note: sourceNote(r.source)) }
            }
            sources = by.values.sorted { $0.count > $1.count }
        }
        return HistorySnapshot(devices: devices, selection: key, chart: chart, table: table, tableTotal: total, sources: sources, from: from, to: to)
    }

    /// A device counts as "active" when its newest measurement is this recent.
    static let activeWindow: Double = 5 * 60
}

func sourceNote(_ source: String) -> String? {
    if source.hasPrefix("iobluetooth-private") { return "Read from a private, undocumented macOS property. Apple does not support it and it may stop working after a macOS update." }
    if source == "bluetooth-log" { return "Parsed from bluetoothd's system log. macOS logs a level when it changes or the device connects, so each value means “last logged”, not a continuous reading. It is plotted at the time it was logged." }
    if source.hasPrefix("idevice-comptest") || source.hasPrefix("idevice-watch") { return "Read through the paired iPhone over Wi-Fi or USB; it can lag the watch itself." }
    if source == "apple-ble-advertisement" { return "Broadcast by the device over Bluetooth Low Energy; the level is coarse." }
    if source.hasPrefix("system_profiler") { return "Reported by macOS's Bluetooth profile." }
    return nil
}

// MARK: - Presentation helpers

func deviceSymbol(_ type: String) -> String {
    let t = type.lowercased()
    var candidates: [String]
    if t.contains("iphone") { candidates = ["iphone"] }
    else if t.contains("ipad") { candidates = ["ipad"] }
    else if t.contains("watch") { candidates = ["applewatch"] }
    else if t.contains("pencil") { candidates = ["applepencil", "pencil"] }
    else if t.hasPrefix("ap_pod") || t.contains("airpod") { candidates = ["airpodspro", "airpods"] }
    else if t == "ap_case" { candidates = ["airpodspro.chargingcase", "airpods.chargingcase", "airpods"] }
    else if t.contains("headset") || t.contains("headphone") { candidates = ["headphones"] }
    else if t.contains("trackpad") { candidates = ["rectangle.and.hand.point.up.left.filled", "trackpad"] }
    else if t.contains("mouse") { candidates = ["magicmouse", "computermouse"] }
    else if t.contains("keyboard") { candidates = ["keyboard"] }
    else if t.contains("macbook") { candidates = ["laptopcomputer"] }
    else if t.hasPrefix("mac") || t.contains("imac") { candidates = ["macstudio", "macmini", "desktopcomputer"] }
    else { candidates = [] }
    candidates.append("battery.100")
    return candidates.first { NSImage(systemSymbolName: $0, accessibilityDescription: nil) != nil } ?? "battery.100"
}

func chargeSymbol(charging: Int?, charged: Bool) -> String {
    if charged { return "powerplug.fill" }
    guard let c = charging else { return "questionmark.circle" }
    return c == 0 ? "battery.50" : "bolt.fill"
}

func sourceTitle(_ s: String) -> String {
    if s.hasPrefix("iobluetooth-private") { return "IOBluetooth (private API)" }
    if s == "bluetooth-log" { return "Bluetooth system log" }
    if s.hasPrefix("idevice-comptest") || s.hasPrefix("idevice-watch") { return "Paired iPhone (Wi-Fi/USB)" }
    if s == "idevice" { return "iPhone/iPad (Wi-Fi/USB)" }
    if s == "apple-ble-advertisement" { return "Bluetooth LE advertisement" }
    if s.hasPrefix("system_profiler") { return "System Bluetooth profile" }
    if s == "iokit-internal" { return "Internal battery" }
    return s
}

private func isActive(_ d: DeviceSummary, now: Date = Date()) -> Bool { now.timeIntervalSince1970 - d.lastSourceTime < HistoryModel.activeWindow }

// MARK: - Views

struct HistoryRootView: View {
    @ObservedObject var model: HistoryModel
    @State private var visibility = NavigationSplitViewVisibility.all

    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            SidebarView(model: model)
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 340)
        } detail: {
            DetailView(model: model)
        }
        .frame(minWidth: 760, minHeight: 520)
        .navigationTitle(selected?.name ?? "AirBattery")
        .navigationSubtitle(selected.map { "\($0.level)% · " + ($0.parent.isEmpty ? $0.type : $0.parent) } ?? "")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Picker("Time range", selection: $model.range) {
                    ForEach(HistoryRange.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .help("Time range shown in the chart and table")
                Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    .keyboardShortcut("r", modifiers: .command)
                    .help("Reload from the history database (⌘R)")
            }
        }
        // Reloads while the window is open. The task ends with the view, so nothing keeps running afterwards.
        .task {
            model.refresh()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
                if model.windowVisible { model.refresh() }
            }
        }
    }

    private var selected: DeviceSummary? { model.devices.first { $0.deviceKey == model.selection } }
}

struct SidebarView: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        let now = Date()
        let active = model.devices.filter { isActive($0, now: now) }
        let earlier = model.devices.filter { !isActive($0, now: now) }
        List(selection: $model.selection) {
            if !active.isEmpty {
                Section("Active now") { ForEach(active) { SidebarRow(device: $0, active: true).tag($0.deviceKey) } }
            }
            if !earlier.isEmpty {
                Section("Not seen recently") { ForEach(earlier) { SidebarRow(device: $0, active: false).tag($0.deviceKey) } }
            }
        }
        .listStyle(.sidebar)
        .overlay {
            if model.devices.isEmpty {
                switch model.phase {
                case .loading: ProgressView().controlSize(.small)
                case .ready: Text("No devices yet").foregroundStyle(.secondary).font(.callout)
                default: EmptyView()
                }
            }
        }
    }
}

struct SidebarRow: View {
    let device: DeviceSummary
    let active: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: deviceSymbol(device.type))
                .frame(width: 22)
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name).lineLimit(1)
                subtitle.font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            Text("\(device.level)%").monospacedDigit().foregroundStyle(active ? Color.primary : Color.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var subtitle: some View {
        if active {
            Label(ChartBuilder.chargeText(charging: device.charging, charged: device.charged), systemImage: chargeSymbol(charging: device.charging, charged: device.charged))
                .labelStyle(.titleAndIcon)
        } else {
            Text("Measured \(Date(timeIntervalSince1970: device.lastSourceTime), format: .relative(presentation: .named))")
        }
    }
}

struct EmptyStateView: View {
    let symbol: String, title: String, message: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 34)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title).font(.title3.weight(.semibold))
            Text(message).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 380)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct DetailView: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        switch model.phase {
        case .loading where model.devices.isEmpty:
            ProgressView("Loading battery history…").frame(maxWidth: .infinity, maxHeight: .infinity)
        case .missing(let path):
            EmptyStateView(symbol: "externaldrive.badge.questionmark", title: "No history database yet",
                           message: "AirBattery creates it while the app runs and records readings. Expected at \(path).")
        case .failed(let msg):
            EmptyStateView(symbol: "exclamationmark.triangle", title: "Can't read battery history", message: msg)
        default:
            if let device = model.devices.first(where: { $0.deviceKey == model.selection }) {
                DeviceDetail(model: model, device: device)
            } else if model.devices.isEmpty {
                EmptyStateView(symbol: "battery.0", title: "No battery history yet",
                               message: "Readings are stored while AirBattery is running and can reach your devices. Connect or wake a device and check back.")
            } else {
                EmptyStateView(symbol: "sidebar.left", title: "Select a device", message: "Choose a device in the sidebar to see its battery history.")
            }
        }
    }
}

struct DeviceDetail: View {
    @ObservedObject var model: HistoryModel
    let device: DeviceSummary

    var body: some View {
        let active = isActive(device)
        VStack(alignment: .leading, spacing: 14) {
            header(active: active)
            if model.chart.measurementCount == 0 {
                EmptyStateView(symbol: "chart.xyaxis.line", title: "No measurements in \(model.range.longTitle.lowercased())",
                               message: active ? "Measurements will appear here as they arrive."
                                               : "This device was last measured \(Date(timeIntervalSince1970: device.lastSourceTime).formatted(date: .abbreviated, time: .shortened)). Pick a longer range to see older history.")
                    .frame(minHeight: 200)
            } else {
                BatteryChart(model: model)
                    .frame(minHeight: 230, idealHeight: 280, maxHeight: 340)
                summary
                ReadingsTable(model: model)
                    .frame(minHeight: 150)
            }
            sourceDetails
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func header(active: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(device.level)%").font(.system(size: 40, weight: .semibold)).monospacedDigit()
                    .accessibilityLabel("Battery \(device.level) percent")
                Label(ChartBuilder.chargeText(charging: device.charging, charged: device.charged),
                      systemImage: chargeSymbol(charging: device.charging, charged: device.charged))
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text("Last measured \(Date(timeIntervalSince1970: device.lastSourceTime).formatted(date: .abbreviated, time: .standard))")
                if !active {
                    Label("Not measured recently. Showing stored history.", systemImage: "clock")
                        .foregroundStyle(.secondary)
                } else {
                    Text("Source: \(sourceTitle(device.source))").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    private var summary: some View {
        let c = model.chart
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 22) {
                stat("Lowest", c.minLevel.map { "\($0)%" } ?? "–")
                stat("Highest", c.maxLevel.map { "\($0)%" } ?? "–")
                stat("Measurements", "\(c.measurementCount)")
                stat("First", c.firstTime.map { Date(timeIntervalSince1970: $0).formatted(date: .abbreviated, time: .shortened) } ?? "–")
                stat("Continuous coverage", formatDuration(c.coveredSeconds) + " of " + model.range.longTitle.replacingOccurrences(of: "Last ", with: ""))
                stat("Gaps", "\(c.gapCount)")
            }
            Text(chartNote).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var chartNote: String {
        var parts = ["Lines are drawn only between measurements less than 10 minutes apart; offline stretches stay empty and nothing is estimated."]
        if let b = model.chart.bucketSeconds { parts.append("Dense history is grouped into \(Int(b / 60))-minute buckets that keep each bucket's first, last, lowest and highest value and every charging change.") }
        if model.chart.truncated { parts.append("Only the most recent \(HistoryModel.chartRowLimit) measurements in this range are loaded.") }
        return parts.joined(separator: " ")
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).monospacedDigit()
        }
    }

    @ViewBuilder private var sourceDetails: some View {
        if !model.sources.isEmpty {
            DisclosureGroup("Source details") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Each point is placed at the time the source measured it. The table also shows when AirBattery recorded it.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(model.sources) { s in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(sourceTitle(s.source)) · \(s.count) in range").font(.callout)
                            if let n = s.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            }
        }
    }
}

func formatDuration(_ s: Double) -> String {
    let f = DateComponentsFormatter()
    f.allowedUnits = s >= 86400 ? [.day, .hour] : [.hour, .minute]
    f.unitsStyle = .abbreviated
    f.maximumUnitCount = 2
    return s < 60 ? "0m" : (f.string(from: s) ?? "–")
}

// MARK: - Chart

struct BatteryChart: View {
    @ObservedObject var model: HistoryModel
    @State private var hovered: ChartPoint?

    var body: some View {
        let chart = model.chart
        VStack(alignment: .leading, spacing: 6) {
            Chart {
                ForEach(chart.charging) { iv in
                    RectangleMark(xStart: .value("Charging from", Date(timeIntervalSince1970: iv.start)),
                                  xEnd: .value("Charging until", Date(timeIntervalSince1970: max(iv.end, iv.start + 30))),
                                  yStart: .value("Low", 0), yEnd: .value("High", 100))
                        .foregroundStyle(Color.green.opacity(0.16))
                }
                ForEach(chart.segments) { seg in
                    ForEach(seg.points) { p in
                        LineMark(x: .value("Time", p.date), y: .value("Battery", p.level), series: .value("Segment", seg.id))
                            .foregroundStyle(Color.accentColor)
                            .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    }
                }
                ForEach(chart.markers) { p in
                    PointMark(x: .value("Time", p.date), y: .value("Battery", p.level))
                        .symbol(p.freshness == "source-log" ? .diamond : .circle)
                        .symbolSize(44)
                        .foregroundStyle(Color.accentColor)
                }
                if let h = hovered {
                    RuleMark(x: .value("Selected", h.date))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                        .annotation(position: .top, alignment: tooltipAlignment(h), spacing: 4) { tooltip(h) }
                    PointMark(x: .value("Selected", h.date), y: .value("Battery", h.level))
                        .symbolSize(70)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .chartYScale(domain: 0...100)
            .chartXScale(domain: model.domain)
            .chartYAxis {
                AxisMarks(values: [0, 25, 50, 75, 100]) { v in
                    AxisGridLine().foregroundStyle(Color.secondary.opacity(0.25))
                    AxisValueLabel { if let i = v.as(Int.self) { Text("\(i)%") } }
                }
            }
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { _ in
                    AxisGridLine().foregroundStyle(Color.secondary.opacity(0.25))
                    AxisTick()
                    AxisValueLabel(format: model.range.axisFormat)
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(Color.clear).contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                let x = loc.x - geo[proxy.plotAreaFrame].origin.x
                                if let date: Date = proxy.value(atX: x) {
                                    hovered = ChartBuilder.nearest(in: chart.hoverPoints, to: date.timeIntervalSince1970)
                                }
                            case .ended: hovered = nil
                            }
                        }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Battery level over time, \(model.range.longTitle.lowercased())")
            .accessibilityValue(chartSummary)
            .accessibilityHint("The readings table below lists every value.")
            legend
        }
    }

    /// Keeps the tooltip inside the plot near either edge (the overflow-resolution API needs macOS 14).
    private func tooltipAlignment(_ p: ChartPoint) -> Alignment {
        let lo = model.domain.lowerBound.timeIntervalSince1970, hi = model.domain.upperBound.timeIntervalSince1970
        let f = (p.time - lo) / max(1, hi - lo)
        return f < 0.18 ? .leading : (f > 0.82 ? .trailing : .center)
    }

    private var chartSummary: String {
        let c = model.chart
        guard let lo = c.minLevel, let hi = c.maxLevel else { return "No data" }
        return "\(c.measurementCount) measurements between \(lo) and \(hi) percent, \(c.gapCount) gaps, \(c.charging.count) charging periods."
    }

    private func tooltip(_ p: ChartPoint) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(p.level)%").font(.headline).monospacedDigit()
            Text(p.date.formatted(date: .abbreviated, time: .standard)).font(.caption)
            Label(ChartBuilder.chargeText(charging: p.charging, charged: p.charged), systemImage: chargeSymbol(charging: p.charging, charged: p.charged)).font(.caption)
            if p.freshness == "source-log" { Text("Logged earlier by macOS").font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3), lineWidth: 0.5))
    }

    @ViewBuilder private var legend: some View {
        HStack(spacing: 14) {
            Label("Measured", systemImage: "minus").foregroundStyle(Color.accentColor)
            if !model.chart.charging.isEmpty { Label("Charging", systemImage: "bolt.fill").foregroundStyle(Color.green) }
            if model.chart.markers.contains(where: { $0.freshness == "source-log" }) { Label("Logged earlier", systemImage: "diamond.fill").foregroundStyle(.secondary) }
        }
        .font(.caption)
        .accessibilityHidden(true)
    }
}

// MARK: - Readings table

struct ReadingsTable: View {
    @ObservedObject var model: HistoryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Table(model.table) {
                TableColumn("Measured") { p in Text(p.date, format: .dateTime.month(.abbreviated).day().hour().minute().second()).monospacedDigit() }
                TableColumn("Battery") { p in Text("\(p.level)%").monospacedDigit() }.width(min: 50, ideal: 60, max: 80)
                TableColumn("Charging") { p in
                    Label(ChartBuilder.chargeText(charging: p.charging, charged: p.charged), systemImage: chargeSymbol(charging: p.charging, charged: p.charged))
                }
                TableColumn("Freshness") { p in
                    Text(p.freshness == "source-log" ? "Logged earlier (recorded \(Date(timeIntervalSince1970: p.observed).formatted(date: .omitted, time: .shortened)))" : "Live")
                }
                TableColumn("Source") { p in Text(sourceTitle(p.source)) }
            }
            if model.tableTotal > model.table.count {
                Text("Showing the most recent \(model.table.count) of \(model.tableTotal) measurements in this range.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Window controller

final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()
    private var window: NSWindow?
    private(set) lazy var model = HistoryModel()

    var isVisible: Bool { window?.isVisible ?? false }

    /// Create (once) and show the history window. Collectors are not touched, so this can be called any number of times.
    func show(activate: Bool = true) {
        if window == nil { makeWindow() }
        guard let window = window else { return }
        window.contentMinSize = NSSize(width: 760, height: 520)   // re-applied: the hosting view can reset it
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        model.windowVisible = true
        window.makeKeyAndOrderFront(nil)
        if activate { NSApp.activate(ignoringOtherApps: true) }
        model.refresh()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.logState() }
    }

    private func makeWindow() {
        let host = NSHostingController(rootView: HistoryRootView(model: model))
        host.sizingOptions = [.minSize]   // SwiftUI's 760x520 minimum becomes the window minimum; ideal/max sizes no longer resize the window
        let w = NSWindow(contentViewController: host)
        w.title = "AirBattery"
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        w.toolbarStyle = .unified
        w.contentMinSize = NSSize(width: 760, height: 520)
        w.setContentSize(NSSize(width: 980, height: 660))
        w.isReleasedWhenClosed = false
        w.center()
        w.setFrameAutosaveName("AirBatteryHistoryWindow")
        w.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(occlusionChanged(_:)), name: NSWindow.didChangeOcclusionStateNotification, object: w)
        window = w
    }

    /// Written to the unified log so the window can be checked without any UI inspection.
    private func logState() {
        guard let w = window else { return }
        let line = "visible=\(w.isVisible) title=\(w.title) frame=\(NSStringFromRect(w.frame)) minSize=\(NSStringFromSize(w.minSize)) toolbarItems=\(w.toolbar?.items.count ?? -1) toolbarStyle=\(w.toolbarStyle.rawValue) activationPolicy=\(NSApp.activationPolicy().rawValue) devices=\(model.devices.count) phase=\(model.phase) pid=\(getpid())"
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "AirBattery", category: "window").notice("history window: \(line, privacy: .public)")
    }

    @objc private func occlusionChanged(_ n: Notification) {
        guard let w = window else { return }
        let visible = w.occlusionState.contains(.visible) && w.isVisible
        model.windowVisible = visible
        if visible { model.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        model.windowVisible = false
        let mode = UserDefaults.standard.string(forKey: "showOn") ?? "sbar"
        let others = NSApp.windows.contains { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }
        if (mode == "sbar" || mode == "none") && !others { NSApp.setActivationPolicy(.accessory) }
    }
}
