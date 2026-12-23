//
//  SessionFocuser.swift
//  CrewNotch
//
//  Brings a session's window to the front: the agent's own app for desktop
//  agents, the tmux pane (via yabai) or terminal app for terminal agents.
//

import AppKit

@MainActor
enum SessionFocuser {
    static func canFocus(_ session: SessionState) -> Bool {
        !session.agent.isTerminalAgent || session.pid != nil
    }

    /// While set, a closing panel must not hand focus back to the previous app.
    private(set) static var isFocusing = false

    static func focus(_ session: SessionState) async {
        isFocusing = true
        defer { isFocusing = false }

        if !session.agent.isTerminalAgent {
            await openApp(for: session)
            return
        }
        guard let pid = session.pid else { return }

        if session.isInTmux, await WindowFinder.shared.isYabaiAvailable(),
           await YabaiController.shared.focusWindow(forClaudePid: pid) {
            return
        }

        let tree = ProcessTreeBuilder.shared.buildTree()
        guard let terminalPid = ProcessTreeBuilder.shared.findTerminalPid(forProcess: pid, tree: tree) else { return }
        if let command = tree[terminalPid]?.command, RexTerminal.isServer(command) {
            await openApp(RexTerminal.bundleIdentifier)
            await RexTerminal.showPane(ofProcess: pid, rex: command)
        } else if let app = NSRunningApplication(processIdentifier: pid_t(terminalPid)) {
            await bringToFront(app)
        }
    }

    /// Whether the user is already looking at this session.
    static func isFocused(_ session: SessionState) async -> Bool {
        if !session.agent.isTerminalAgent {
            let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            return frontmost.map(session.agent.appBundleIdentifiers(surface: session.sourceApp).contains) ?? false
        }
        guard let pid = session.pid else { return false }
        return await TerminalVisibilityDetector.isSessionFocused(sessionPid: pid)
    }

    private static func openApp(for session: SessionState) async {
        let identifiers = session.agent.appBundleIdentifiers(surface: session.sourceApp)
        let running = identifiers.first { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty }
        if let identifier = running ?? identifiers.first { await openApp(identifier) }
    }

    private static func openApp(_ identifier: String) async {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first {
            await bringToFront(app)
        } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) {
            await open(url)
        }
    }

    /// macOS refuses `activate()` from an app that isn't active itself, which
    /// CrewNotch usually isn't: the panel opens on hover without taking focus.
    /// Opening the running app brings it forward either way.
    private static func bringToFront(_ app: NSRunningApplication) async {
        if let url = app.bundleURL { await open(url) } else { app.activate() }
    }

    private static func open(_ url: URL) async {
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }
}
