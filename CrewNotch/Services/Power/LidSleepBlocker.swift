//
//  LidSleepBlocker.swift
//  CrewNotch
//
//  Keeps the Mac awake with the lid closed, on battery and without a display
//  too. A power assertion can't do that, only the root-owned SleepDisabled
//  setting can, so a small helper (SleepHelper) sets it while CrewNotch is
//  connected. An administrator allows the helper once in System Settings.
//

import AppKit
import Combine
import IOKit
import os.log
import ServiceManagement

@MainActor
final class LidSleepBlocker: ObservableObject {
    static let shared = LidSleepBlocker()

    enum Status: Equatable {
        case off
        /// Waiting for an administrator in System Settings
        case needsApproval
        case ready
        case failed
    }

    @Published private(set) var status: Status = .off

    /// Desktops have no lid
    static let macHasLid = rootDomainFlag("AppleClamshellState") != nil

    private let service = SMAppService.daemon(plistName: SleepHelperService.name + ".plist")
    /// The helper blocks sleep for as long as this is open
    private var connection: NSXPCConnection?
    private var isBlocking = false
    private var lidPort: IONotificationPortRef?
    private var lidNotification: io_object_t = 0
    private var displaySleep: Task<Void, Never>?
    private nonisolated static let logger = Logger(subsystem: "com.karabogadev.crewnotch", category: "LidSleep")

    private init() {}

    func setEnabled(_ enabled: Bool) {
        AppSettings.keepAwakeLidClosed = enabled
        if enabled {
            // Throws while the approval is pending; the status says so
            do { try service.register() } catch { Self.logger.info("Helper not registered yet: \(error)") }
        }
        KeepAwakeController.shared.evaluate()
        if !enabled { Task { try? await service.unregister() } }
        if status == .needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    /// `wanted` is whether Keep Awake is holding the Mac awake right now.
    func update(wanted: Bool) {
        guard AppSettings.keepAwakeLidClosed, Self.macHasLid else {
            release()
            setStatus(.off)
            return
        }
        switch service.status {
        case .enabled where wanted:
            block()
        case .enabled:
            release()
            setStatus(.ready)
        case .requiresApproval:
            release()
            setStatus(.needsApproval)
        default:
            release()
            setStatus(.failed)
        }
    }

    // MARK: - Helper

    private func block() {
        let connection = connection ?? connect()
        let id = ObjectIdentifier(connection)
        let helper = connection.remoteObjectProxyWithErrorHandler { @Sendable error in
            Self.logger.error("Sleep helper: \(error)")
            Task { @MainActor in Self.shared.finished(blocked: false, on: id) }
        } as? SleepHelperProtocol
        helper?.blockSleep { @Sendable blocked in
            Task { @MainActor in Self.shared.finished(blocked: blocked, on: id) }
        }
    }

    private func connect() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: SleepHelperService.name, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        // The helper crashed: ask the one launchd starts next
        connection.interruptionHandler = { @Sendable in
            Task { @MainActor in KeepAwakeController.shared.evaluate() }
        }
        connection.resume()
        self.connection = connection
        watchLid()
        return connection
    }

    /// Keep Awake ended. macOS doesn't look at the lid again when sleep is
    /// allowed, so put a closed Mac to sleep like closing the lid would have.
    private func release() {
        let wasBlocking = isBlocking
        disconnect()
        guard wasBlocking else { return }
        Task {
            for _ in 0..<10 where Self.rootDomainFlag("SleepDisabled") == true {
                try? await Task.sleep(for: .seconds(0.5))
            }
            if connection == nil, Self.isClosedWithoutDisplay { Self.pmset("sleepnow") }
        }
    }

    private func disconnect() {
        connection?.invalidate()
        connection = nil
        isBlocking = false
    }

    private func finished(blocked: Bool, on id: ObjectIdentifier) {
        guard let connection, ObjectIdentifier(connection) == id else { return }  // a late reply
        if !blocked { disconnect() }  // Keep Awake's next check connects again
        isBlocking = blocked
        setStatus(blocked ? .ready : .failed)
    }

    private func setStatus(_ newStatus: Status) {
        if status != newStatus { status = newStatus }
    }

    // MARK: - Lid

    /// With sleep blocked, closing the lid no longer locks the Mac by putting
    /// it to sleep. Turning the display off does, as set in Lock Screen settings.
    private func watchLid() {
        guard lidPort == nil, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        lidPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        defer { IOObjectRelease(root) }
        IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { context, _, message, _ in
            // kIOPMMessageClamshellStateChange, a macro Swift can't import
            guard message == 0xE003_4100, let context else { return }
            let blocker = Unmanaged<LidSleepBlocker>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { blocker.lidChanged() }
        }, Unmanaged.passUnretained(self).toOpaque(), &lidNotification)
    }

    /// Also sent when a display is unplugged while the lid is closed.
    private func lidChanged() {
        displaySleep?.cancel()
        displaySleep = Task {
            // Let the displays settle first
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled, isBlocking, Self.isClosedWithoutDisplay { Self.pmset("displaysleepnow") }
        }
    }

    private static func pmset(_ command: String) {
        _ = try? Process.run(URL(fileURLWithPath: "/usr/bin/pmset"), arguments: [command])
    }

    private static var isClosedWithoutDisplay: Bool {
        rootDomainFlag("AppleClamshellState") == true && !hasExternalDisplay
    }

    /// nil when this Mac doesn't have the property
    private static func rootDomainFlag(_ key: String) -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }

    private static var hasExternalDisplay: Bool {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &displays, &count) == .success else { return false }
        return displays.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }
}
