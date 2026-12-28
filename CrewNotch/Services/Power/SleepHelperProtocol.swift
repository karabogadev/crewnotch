//
//  SleepHelperProtocol.swift
//  CrewNotch and SleepHelper
//
//  What the app may ask its root helper to do.
//

import Foundation

@objc nonisolated protocol SleepHelperProtocol {
    /// Blocks all system sleep, a closed lid included, for as long as this
    /// connection lives. Disconnecting, even by crashing, allows sleep again.
    func blockSleep(withReply reply: @escaping @Sendable (Bool) -> Void)
}

nonisolated enum SleepHelperService {
    /// The launchd label and Mach service name
    static let name = "com.karabogadev.crewnotch.sleephelper"
    /// Only CrewNotch signed by its own team may connect
    static let clientRequirement = "anchor apple generic and identifier \"com.karabogadev.CrewNotch\" and certificate leaf[subject.OU] = \"6Y4KN2T4LL\""
}
