//
//  AirBatteryModel.swift
//  AirBattery
//
//  Created by apple on 2024/2/9.
//

import Foundation

struct btdDevice: Codable, Equatable {
    let time: Date
    let vid: String
    let pid: String
    let type: String
    let mac: String
    let name: String
    let level: Int
}

struct Device: Hashable, Codable {
    var hasBattery: Bool = true
    var deviceID: String
    var deviceType: String
    var deviceName: String
    var deviceModel: String?
    var batteryLevel: Int
    var isCharging: Int
    var isCharged: Bool = false
    var isPaused: Bool = false
    var acPowered: Bool = false
    var isHidden: Bool = false
    var lowPower: Bool = false
    var parentName: String = ""
    var lastUpdate: Double
    var realUpdate: Double = 0.0
    
    public func hash(into hasher: inout Hasher) {
        hasher.combine(hasBattery)
        hasher.combine(deviceID)
        hasher.combine(deviceType)
        hasher.combine(deviceName)
        hasher.combine(deviceModel)
        hasher.combine(batteryLevel)
        hasher.combine(isCharging)
        hasher.combine(isCharged)
        hasher.combine(isPaused)
        hasher.combine(acPowered)
        hasher.combine(isHidden)
        hasher.combine(lowPower)
        hasher.combine(lastUpdate)
        hasher.combine(realUpdate)
        hasher.combine(parentName)
    }
}

class AirBatteryModel {
    static var lock = false
    static var Devices: [Device] = []
    static let machineType = ud.string(forKey: "machineType") ?? "Mac"
    // Widget bundle ID ("<app id>.widget", upstream: com.lihaoyun6.AirBattery.widget). The widget reads data.json,
    // singleDeviceName and Nearcast files from its own container; the app and abt write into that container.
    static let key = BatteryHistory.widgetBundleID(forAppID: BatteryHistory.appID)
    
    // Local change: the original `lock` Bool was an unsynchronised flag that silently dropped
    // concurrent updates (collectors run on several threads). Use a real lock instead.
    static let deviceLock = NSLock()

    /// `record: false` is for updates that carry no new measurement (UI edits, metadata refreshes);
    /// everything else is appended to the SQLite history (see BatteryHistory.swift).
    static func updateDevice(_ device: Device, record: Bool = true, source: String? = nil, chargingKnown: Bool = true) {
        //let blockedItems = (ud.object(forKey: "blockedDevices") as? [String]) ?? [String]()
        //if blockedItems.contains(device.deviceName) { return }
        deviceLock.lock()
        //self.Devices.removeAll(where: {blockedItems.contains($0.deviceName)})
        if let index = self.Devices.firstIndex(where: { $0.deviceName == device.deviceName }) {
            self.Devices[index] = device
        } else {
            self.Devices.append(device)
        }
        deviceLock.unlock()
        if record { recordHistory(device, source: source, chargingKnown: chargingKnown) }
    }

    /// Map a model update to a history sample. Returns without storing when the update is not a fresh measurement.
    /// `source` overrides the inferred collector label; `chargingKnown: false` stores charging as unknown when the
    /// collector has no charging information and just passes a placeholder 0.
    static func recordHistory(_ d: Device, source explicitSource: String? = nil, chargingKnown: Bool = true, now: Double = Date().timeIntervalSince1970) {
        guard d.hasBattery, d.batteryLevel >= 0, d.batteryLevel <= 100, let store = BatteryHistory.shared else { return }
        let fromLog = d.realUpdate > 0
        // Live collectors stamp lastUpdate when they measured. A value older than 5 min is a cached re-submit, not a fresh sample.
        if !fromLog && now - d.lastUpdate > 300 { return }
        var id = d.deviceID.isEmpty ? d.deviceName : d.deviceID
        // Bluetooth addresses arrive as "aa-bb-.." (IOBluetooth) or "AA:BB:.." (system_profiler, log): one canonical form per device.
        if id.range(of: "^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$", options: .regularExpression) != nil { id = id.uppercased().replacingOccurrences(of: "-", with: ":") }
        let source: String
        if let s = explicitSource, !fromLog { source = s }
        else if fromLog { source = "bluetooth-log" }
        else if d.deviceType == "Watch" { source = "idevice-watch (via paired iPhone)" }
        else if d.deviceID.hasPrefix("Pencil_") { source = "idevice-syslog" }
        else if d.deviceID == "@MacInternalBattery" { source = "iokit-internal" }
        else if ["iPhone", "iPad", "iPod"].contains(d.deviceType) { source = "idevice" }
        else if d.deviceType.hasPrefix("ap_") { source = "apple-ble-advertisement" }
        else { source = "app-collector" }
        store.record(BatterySample(
            deviceKey: "\(d.deviceType):\(id)", deviceID: id, name: d.deviceName, type: d.deviceType, model: d.deviceModel, parent: d.parentName,
            level: d.batteryLevel, charging: (d.isCharging < 0 || (!chargingKnown && d.isCharging == 0)) ? nil : (d.isCharging == 0 ? 0 : 1), charged: d.isCharged, acPowered: d.acPowered, lowPower: d.lowPower,
            observedAt: now, sourceTime: fromLog ? d.realUpdate : d.lastUpdate, source: source, freshness: fromLog ? "source-log" : "live"))
    }
    
    static func hideDevice(_ name: String) {
        for index in Devices.indices {
            if Devices[index].deviceName == name {
                Devices[index].isHidden = true
            }
        }
    }
    
    static func unhideDevice(_ name: String) {
        for index in Devices.indices {
            if Devices[index].deviceName == name {
                Devices[index].isHidden = false
            }
        }
    }
    
    static func getBlackList() -> [Device] {
        let blackList = (ud.object(forKey: "blackList") ?? []) as! [String]
        let devices = getAll(noFilter: true)
        return devices.filter({ blackList.contains($0.deviceName) })
    }
    
    static func getAll(reverse: Bool = false, noFilter: Bool = false) -> [Device] {
        let thisMac = ud.string(forKey: "deviceName")
        let disappearTime = (ud.object(forKey: "disappearTime") ?? 20) as! Int
        let blackList = (ud.object(forKey: "blackList") ?? []) as! [String]
        let now = Double(Date().timeIntervalSince1970)
        var list = (reverse ? Array(Devices.reversed()) : Devices).filter { (now - $0.lastUpdate < Double(disappearTime * 60)) }
        if !noFilter { list = list.filter { !blackList.contains($0.deviceName) && !$0.isHidden } }
        var newList: [Device] = list.filter({ $0.parentName == thisMac })
        for d in list {
            if d.parentName == "" && d.parentName != thisMac {
                newList.append(d)
                for sd in list.filter({ $0.parentName == d.deviceName }) {
                    newList.append(sd)
                }
            }
        }
        for dd in list.filter({ !newList.contains($0) }) { newList.append(dd) }
        return newList.filter({ !checkIfBlocked(name: $0.deviceName) })
    }
    
    static func getByName(_ name: String) -> Device? {
        for d in getAll(noFilter: true) { if d.deviceName == name { return d } }
        return nil
    }
    
    static func getByID(_ id: String) -> Device? {
        for d in getAll(noFilter: true) { if d.deviceID == id { return d } }
        return nil
    }
    
    static func singleDeviceName() -> String {
        var url: URL
        let bundleIdentifier = Bundle.main.bundleIdentifier
        if bundleIdentifier == key {
            url = fd.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent("singleDeviceName")
            let devicename = try? String(contentsOf: url, encoding: .utf8)
            return devicename ?? ""
        } else {
            url = fd.urls(for: .libraryDirectory, in: .userDomainMask).first!.appendingPathComponent("Containers/\(key)/Data/Documents/singleDeviceName")
            try? ud.string(forKey: "deviceOnWidget")?.write(to: url, atomically: true, encoding: .utf8)
        }
        return ""
    }
    
    static func getJsonURL() -> URL {
        var url: URL
        let bundleIdentifier = Bundle.main.bundleIdentifier
        if bundleIdentifier == key {
            url = fd.urls(for: .documentDirectory, in: .userDomainMask).first!.appendingPathComponent("data.json")
        } else {
            url = fd.urls(for: .libraryDirectory, in: .userDomainMask).first!.appendingPathComponent("Containers/\(key)/Data/Documents/data.json")
        }
        return url
    }
    
    static func writeData(){
        //let showMac = ud.object(forKey: "showMacOnWidget") as? Bool ?? true
        let revList = ud.object(forKey: "revListOnWidget") as? Bool ?? false
        
        var devices = getAll(reverse: revList)
        let ibStatus = InternalBattery.status
        if ibStatus.hasBattery { devices.insert(ib2ab(ibStatus), at: 0) }
        do {
            let jsonData = try JSONEncoder().encode(devices)
            try jsonData.write(to: getJsonURL())
        } catch {
            print("Write JSON error：\(error)")
        }
    }
    
    static func readData(url: URL = getJsonURL()) -> [Device]{
        do {
            let jsonData = try Data(contentsOf: url)
            let list = try JSONDecoder().decode([Device].self, from: jsonData)
            return list
        } catch {
            print("Read JSON error：\(error)")
        }
        return []
    }
    
    static func ncGetAll(url: URL, fromWidget: Bool = false) -> [Device] {
        let disappearTime = (ud.object(forKey: "disappearTime") ?? 20) as! Int
        let devices = readData(url: url)
        let now = Double(Date().timeIntervalSince1970)
        var localDevices = getAll().map({ $0.deviceName })
        if fromWidget { localDevices = readData().map({ $0.deviceName }) }
        var list = devices.filter{(now - $0.lastUpdate < Double(disappearTime * 60))}.filter({!localDevices.contains($0.deviceName)})
        if let first = devices.first { if !list.contains(first) && list.count != 0 { list.insert(first, at: 0) }}
        if let first = list.first { if list.count == 1 && !first.hasBattery { return [] }}
        return list
    }
    
    static func checkIfBlocked(name: String) -> Bool {
        let whitelistMode = ud.bool(forKey: "whitelistMode")
        let blockedItems = (ud.object(forKey: "blockedDevices") as? [String]) ?? [String]()
        if (blockedItems.contains(name) && !whitelistMode) || (!blockedItems.contains(name) && whitelistMode) {
            return true
        }
        return false
    }
}
