//
//  main.swift
//  abt
//
//  Created by apple on 2025/5/19.
//

import AppKit
import ArgumentParser

let fd = FileManager.default
let ud = UserDefaults.standard
let key = "com.lihaoyun6.AirBattery.widget"
let ncFolder = fd.urls(for: .libraryDirectory, in: .userDomainMask).first!.appendingPathComponent("Containers/\(AirBatteryModel.key)/Data/Documents/NearcastData")

extension Device {
    func toItem() -> item {
        var status = "?"
        if isCharged || acPowered || (isCharging != 0) {
            status = "+"
        } else if isPaused {
            status = "="
        } else {
            status = "-"
        }
        let stamp = realUpdate != 0.0 ? realUpdate : lastUpdate
        let min = Int((stamp - Double(Date().timeIntervalSince1970)) / 60)
        return item(
            device: deviceName,
            level: batteryLevel,
            status: status,
            update: min
        )
    }
}

struct item: Codable, Equatable {
    let device: String
    let level: Int
    let status: String
    let update: Int
    // Extra fields (SQLite-backed output); nil for Nearcast items.
    var charging: String? = nil
    var observed: String? = nil
    var sourceTime: String? = nil
    var freshness: String? = nil
    var type: String? = nil
    var source: String? = nil
}

func chargingText(_ c: Int?, charged: Bool) -> String { charged ? "full" : (c == nil ? "unknown" : (c == 0 ? "no" : "yes")) }

extension HistoryRow {
    func toItem(now: Double) -> item {
        let status = (charged || acPowered || (charging ?? 0) != 0) ? "+" : (charging == nil ? "?" : "-")
        return item(device: name, level: level, status: status, update: Int((observedAt - now) / 60),
                    charging: chargingText(charging, charged: charged), observed: BatteryHistory.iso(observedAt),
                    sourceTime: BatteryHistory.iso(sourceTime), freshness: freshness, type: type, source: source)
    }
}

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(1)
}


struct airbattery: ParsableCommand {
    static var configuration = CommandConfiguration(
        abstract: "Print AirBattery readings from the local SQLite history database.",
        discussion: "Database: ~/Library/Application Support/AirBattery/<app id>/history.sqlite. Set AIRBATTERY_APP_ID to choose the app (default: the app this binary lives in), or AIRBATTERY_DB / --db for an explicit file.",
        version: "0.2.0")

    @Flag(name: .shortAndLong, help: "Including Nearcast devices (latest view only)")
    var nearcast: Bool = false

    @Flag(name: .shortAndLong, help: "Print in JSON format")
    var json: Bool = false

    @Flag(name: .shortAndLong, help: "Print in CSV format")
    var csv: Bool = false

    @Flag(help: "Print stored samples (oldest first) instead of the latest reading per device")
    var history: Bool = false

    @Flag(name: .customLong("db-info"), help: "Print database path, schema version, row counts and time range")
    var dbInfo: Bool = false

    @Option(help: "Only this device: name substring, device type (e.g. Watch), device id or device key")
    var device: String?

    @Option(help: "History: samples observed at/after this time (ISO-8601, 'YYYY-MM-DD[ HH:mm]' local, epoch, or 30m/6h/2d)")
    var since: String?

    @Option(help: "History: samples observed at/before this time (same formats)")
    var until: String?

    @Option(help: "History: maximum rows; the most recent matches are returned, oldest first (default 100)")
    var limit: Int = 100

    @Option(name: .customLong("max-age"), help: "Latest: hide devices not observed within this many minutes (default: show all, with age)")
    var maxAge: Int?

    @Option(help: "Use this database file instead of the default location")
    var db: String?

    mutating func validate() throws {
        let arguments = [json, csv]
        let activeCount = arguments.filter { $0 }.count
        if activeCount > 1 {
            throw ValidationError("These options cannot be used together!")
        }
        if limit < 1 { throw ValidationError("--limit must be at least 1") }
        if !history && (since != nil || until != nil) { throw ValidationError("--since/--until need --history") }
    }

    func openStore() -> BatteryHistoryStore {
        let path = db ?? ProcessInfo.processInfo.environment["AIRBATTERY_DB"] ?? BatteryHistoryStore.defaultPath(appID: BatteryHistory.appID)
        do { return try BatteryHistoryStore(path: path, readOnly: true) }
        catch HistoryError.missing(let p) {
            fail("No battery history database at \(p).\nStart the AirBattery app (it creates the database and appends readings while it runs), or set AIRBATTERY_APP_ID / --db to the right app or file.")
        } catch { fail("Cannot read history database \(path): \(error)") }
    }

    mutating func run() throws {
        let store = openStore()
        let now = Date().timeIntervalSince1970
        if dbInfo {
            do {
                let sm = try store.summary()
                func t(_ v: Double?) -> String { v.map { BatteryHistory.iso($0) } ?? "-" }
                print("path: \(sm.path)\nschema: v\(sm.schemaVersion)\ndevices: \(sm.devices)\nsamples: \(sm.samples)\nsessions: \(sm.sessions)\nfirst observed: \(t(sm.firstObserved))\nlast observed: \(t(sm.lastObserved))")
            } catch { fail("Cannot read history database: \(error)") }
            return
        }
        if history { try runHistory(store, now: now); return }

        var items: [item]
        do { items = try store.latest(device: device, maxAgeSeconds: maxAge.map { Double($0) * 60 }, now: now).map { $0.toItem(now: now) } }
        catch { fail("Cannot read history database: \(error)") }
        if nearcast {
            var devices: [Device] = []
            for jsonUrl in getFiles(withExtension: "json", in: ncFolder) { devices += AirBatteryModel.ncGetAll(url: jsonUrl, fromWidget: true) }
            items += devices.map { $0.toItem() }
        }
        if json { printJSON(items); return }

        var rows = items.map { "\($0.device)\t\(String(format: "%3d", $0.level))%\t\($0.status)" }
        rows.insert("Device\tLevel\tStatus",at:0)
        var joined = rows.joined(separator: "\n") + "\n"

        if csv {
            print(joined.replacingOccurrences(of: "\t", with: ","))
            return
        }

        rows.insert("-------\t------\t-------",at:1)
        joined = rows.joined(separator: "\n") + "\n"
        printColumns(joined)
    }

    func printJSON<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) { print(text) }
        else { fail("Get JSON error") }
    }

    func printColumns(_ joined: String) {
        let process = Process()
        process.launchPath = "/usr/bin/env"
        process.arguments = ["column", "-t", "-s", "\t"]
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.launch()
        inputPipe.fileHandleForWriting.write(joined.data(using: .utf8)!)
        inputPipe.fileHandleForWriting.closeFile()
        let result = outputPipe.fileHandleForReading.readDataToEndOfFile()
        if let output = String(data: result, encoding: .utf8) { print(output.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func runHistory(_ store: BatteryHistoryStore, now: Double) throws {
        func parse(_ s: String?, _ name: String) -> Double? {
            guard let s = s else { return nil }
            guard let v = BatteryHistory.parseTime(s, now: now) else { fail("Cannot parse --\(name) '\(s)'. Use ISO-8601, 'YYYY-MM-DD HH:mm' (local), epoch seconds, or 30m/6h/2d.") }
            return v
        }
        let rows: [HistoryRow]
        do { rows = try store.history(device: device, since: parse(since, "since"), until: parse(until, "until"), limit: limit) }
        catch { fail("Cannot read history database: \(error)") }
        if json {
            struct Row: Encodable {
                let observed: String, observed_epoch: Double, source_time: String, source_epoch: Double
                let device: String, type: String, device_key: String, parent: String, level: Int
                let charging: String, ac_powered: Bool, low_power: Bool, freshness: String, source: String, session: Int64?
            }
            printJSON(rows.map { Row(observed: BatteryHistory.iso($0.observedAt), observed_epoch: $0.observedAt, source_time: BatteryHistory.iso($0.sourceTime), source_epoch: $0.sourceTime,
                                     device: $0.name, type: $0.type, device_key: $0.deviceKey, parent: $0.parent, level: $0.level,
                                     charging: chargingText($0.charging, charged: $0.charged), ac_powered: $0.acPowered, low_power: $0.lowPower,
                                     freshness: $0.freshness, source: $0.source, session: $0.sessionID) })
            return
        }
        var lines = ["observed\tsource_time\tdevice\ttype\tlevel\tcharging\tfreshness\tsource"]
        for r in rows {
            lines.append("\(BatteryHistory.iso(r.observedAt))\t\(BatteryHistory.iso(r.sourceTime))\t\(r.name)\t\(r.type)\t\(r.level)\t\(chargingText(r.charging, charged: r.charged))\t\(r.freshness)\t\(r.source)")
        }
        if csv { print(lines.joined(separator: "\n").replacingOccurrences(of: "\t", with: ",")); return }
        printColumns(lines.joined(separator: "\n") + "\n")
    }
}

airbattery.main()
