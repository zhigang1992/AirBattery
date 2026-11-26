//
//  AirBatteryHelperApp.swift
//  AirBatteryHelper
//
//  Created by apple on 2024/2/21.
//

import Cocoa

// Helper ID is "<app id>Helper" (upstream: com.lihaoyun6.AirBatteryHelper).
let mainAppID: String = {
    let id = Bundle.main.bundleIdentifier ?? "com.lihaoyun6.AirBatteryHelper"
    return id.hasSuffix("Helper") ? String(id.dropLast("Helper".count)) : id
}()

class HelperAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        let runningApps = NSWorkspace.shared.runningApplications
        let isRunning = runningApps.contains {
            $0.bundleIdentifier == mainAppID
        }
        
        if !isRunning {
            var path = Bundle.main.bundleURL
            for _ in 1...4 {
                path = path.deletingLastPathComponent()
            }
            NSWorkspace.shared.openApplication(at: path, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }
}
