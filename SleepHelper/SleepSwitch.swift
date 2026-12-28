//
//  SleepSwitch.swift
//  SleepHelper
//
//  The system-wide SleepDisabled setting (`pmset disablesleep`), the only one
//  that also covers a closed lid. macOS keeps it across restarts, so a marker
//  file records that CrewNotch turned it on. Whatever ends the helper, its next
//  start finds the marker and allows sleep again. A setting the user made
//  themselves has no marker and is left alone.
//

import Foundation
import IOKit

nonisolated struct SleepSwitch {
    let marker: URL
    let isDisabled: () -> Bool
    let setDisabled: (Bool) -> Bool

    private var isOurs: Bool { FileManager.default.fileExists(atPath: marker.path) }

    func block() -> Bool {
        if isDisabled() { return true }
        guard isOurs || FileManager.default.createFile(atPath: marker.path, contents: nil) else { return false }
        return setDisabled(true)
    }

    /// Keeps the marker when it fails, so the next start tries again.
    @discardableResult
    func allow() -> Bool {
        guard isOurs else { return true }
        guard setDisabled(false) else { return false }
        try? FileManager.default.removeItem(at: marker)
        return true
    }
}

extension SleepSwitch {
    nonisolated static let system = SleepSwitch(
        marker: URL(fileURLWithPath: "/var/db/com.karabogadev.crewnotch.sleep-disabled"),
        isDisabled: readSetting,
        setDisabled: { disabled in
            let pmset = Process()
            pmset.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            pmset.arguments = ["-a", "disablesleep", disabled ? "1" : "0"]
            pmset.standardOutput = FileHandle.nullDevice
            pmset.standardError = FileHandle.nullDevice
            guard (try? pmset.run()) != nil else { return false }
            pmset.waitUntilExit()
            guard pmset.terminationStatus == 0 else { return false }
            // powerd passes it on to the kernel a moment later
            for _ in 0..<20 where readSetting() != disabled { usleep(100_000) }
            return readSetting() == disabled
        }
    )

    private nonisolated static func readSetting() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? Bool ?? false
    }
}
