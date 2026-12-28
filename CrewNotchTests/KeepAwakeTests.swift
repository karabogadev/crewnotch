//
//  KeepAwakeTests.swift
//  CrewNotchTests
//
//  When Keep Awake switches itself off.
//

import Foundation
import Testing
@testable import CrewNotch

@Suite("Keep Awake")
struct KeepAwakeTests {
    let start = Date(timeIntervalSince1970: 1_000_000)

    @Test("A time limit counts from when it was turned on")
    func limited() {
        #expect(KeepAwakeController.deadline(enabledAt: start, maxHours: 3) == start.addingTimeInterval(3 * 3600))
    }

    @Test("Never means no deadline")
    func unlimited() {
        #expect(KeepAwakeController.deadline(enabledAt: start, maxHours: 0) == nil)
    }
}
