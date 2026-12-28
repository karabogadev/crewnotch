//
//  SleepSwitchTests.swift
//  CrewNotchTests
//
//  The root helper must never leave a Mac that can't sleep behind. Runs its
//  logic against a fake setting; nothing here touches the real one.
//

import Foundation
import Testing

@Suite("Sleep helper")
struct SleepSwitchTests {
    final class FakeMac {
        var sleepDisabled = false
        var refuses = false
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("sleep-\(UUID().uuidString)")
        var markerExists: Bool { FileManager.default.fileExists(atPath: marker.path) }

        /// A new one stands for the helper starting again
        func makeSwitch() -> SleepSwitch {
            SleepSwitch(marker: marker, isDisabled: { self.sleepDisabled }, setDisabled: {
                if self.refuses { return false }
                self.sleepDisabled = $0
                return true
            })
        }
    }

    @Test("Blocks sleep, then allows it again")
    func blockAndAllow() {
        let mac = FakeMac()
        #expect(mac.makeSwitch().block())
        #expect(mac.sleepDisabled)
        #expect(mac.makeSwitch().allow())
        #expect(!mac.sleepDisabled)
        #expect(!mac.markerExists)
    }

    @Test("A helper that died while blocking is cleaned up by the next one")
    func leftover() {
        let mac = FakeMac()
        _ = mac.makeSwitch().block()
        #expect(mac.markerExists)
        mac.makeSwitch().allow()
        #expect(!mac.sleepDisabled)
    }

    @Test("Sleep the user disabled themselves stays disabled")
    func usersOwnSetting() {
        let mac = FakeMac()
        mac.sleepDisabled = true
        #expect(mac.makeSwitch().block())
        mac.makeSwitch().allow()
        #expect(mac.sleepDisabled)
    }

    @Test("Blocks again when something else allowed sleep meanwhile")
    func reapplied() {
        let mac = FakeMac()
        _ = mac.makeSwitch().block()
        mac.sleepDisabled = false
        #expect(mac.makeSwitch().block())
        #expect(mac.sleepDisabled)
        mac.makeSwitch().allow()
        #expect(!mac.sleepDisabled)
    }

    @Test("A failed attempt to allow sleep is remembered")
    func retries() {
        let mac = FakeMac()
        _ = mac.makeSwitch().block()
        mac.refuses = true
        #expect(!mac.makeSwitch().allow())
        #expect(mac.markerExists)
        mac.refuses = false
        #expect(mac.makeSwitch().allow())
        #expect(!mac.sleepDisabled)
    }
}
