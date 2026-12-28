//
//  main.swift
//  SleepHelper
//
//  Root helper behind "Stay awake with the lid closed". launchd starts it when
//  CrewNotch connects, and once at boot to clean up. It only turns the
//  SleepDisabled setting on while CrewNotch is connected, and off after that.
//

import Foundation

final class SleepHelper: NSObject, NSXPCListenerDelegate, SleepHelperProtocol {
    private let sleepSwitch = SleepSwitch.system
    /// Guards everything below and orders the pmset calls
    private let queue = DispatchQueue(label: SleepHelperService.name)
    private var connections = 0
    private var idleExit: DispatchWorkItem?

    func start() {
        queue.async { self.disconnected() }
    }

    func stop() {
        queue.async { exit(self.sleepSwitch.allow() ? 0 : 1) }
    }

    func blockSleep(withReply reply: @escaping @Sendable (Bool) -> Void) {
        queue.async { reply(self.connections > 0 && self.sleepSwitch.block()) }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        queue.sync {
            connections += 1
            idleExit?.cancel()
        }
        connection.exportedInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        connection.exportedObject = self
        connection.invalidationHandler = { [self] in
            queue.async {
                self.connections -= 1
                self.disconnected()
            }
        }
        connection.resume()
        return true
    }

    /// Nobody needs the Mac awake: allow sleep, then don't linger as root.
    /// A failure exits with an error, and launchd starts the helper to try again.
    private func disconnected() {
        guard connections == 0 else { return }
        let allowed = sleepSwitch.allow()
        let work = DispatchWorkItem { exit(allowed ? 0 : 1) }
        idleExit = work
        queue.asyncAfter(deadline: .now() + 10, execute: work)
    }
}

let helper = SleepHelper()

signal(SIGTERM, SIG_IGN)
let terminated = DispatchSource.makeSignalSource(signal: SIGTERM)
terminated.setEventHandler { helper.stop() }
terminated.resume()

let listener = NSXPCListener(machServiceName: SleepHelperService.name)
listener.setConnectionCodeSigningRequirement(SleepHelperService.clientRequirement)
listener.delegate = helper
helper.start()
listener.resume()
dispatchMain()
