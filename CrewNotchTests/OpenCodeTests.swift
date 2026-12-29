//
//  OpenCodeTests.swift
//  CrewNotchTests
//
//  Installing the OpenCode plugins, and sessions of OpenCode 2, whose work and
//  terminal are reported by two different processes.
//

import Foundation
import Testing
@testable import CrewNotch

@Suite("OpenCode plugin files")
struct OpenCodePluginFilesTests {
    private let configDir = FileManager.default.temporaryDirectory.appendingPathComponent("crewnotch-opencode-\(UUID().uuidString)")

    private func files(in folder: String) -> [String] {
        ((try? FileManager.default.subpathsOfDirectory(atPath: configDir.appendingPathComponent(folder).path)) ?? []).sorted()
    }

    @Test("Connect installs both versions, disconnect leaves other plugins alone", arguments: ["plugin", "plugins"])
    func connectAndDisconnect(folder: String) throws {
        let fm = FileManager.default
        let dir = configDir.appendingPathComponent(folder)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: configDir) }
        try Data("mine".utf8).write(to: dir.appendingPathComponent("other.js"))
        let integration = OpenCodeIntegration(configDir: configDir)
        #expect(!integration.isConnected())

        try integration.connect()
        #expect(integration.isConnected())
        #expect(files(in: folder) == ["crewnotch", "crewnotch.js", "crewnotch/server.js", "crewnotch/tui.js", "other.js"])

        // An outdated copy is replaced
        let server = dir.appendingPathComponent("crewnotch/server.js")
        let current = try Data(contentsOf: server)
        try Data("old".utf8).write(to: server)
        try integration.connect()
        #expect(try Data(contentsOf: server) == current)

        try integration.disconnect()
        #expect(!integration.isConnected())
        #expect(files(in: folder) == ["other.js"])
    }

    @Test("Connecting again adds what an older CrewNotch didn't install")
    func upgrade() throws {
        let dir = configDir.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: configDir) }
        try Data("export const CrewNotch = async () => ({})".utf8).write(to: dir.appendingPathComponent("crewnotch.js"))
        let integration = OpenCodeIntegration(configDir: configDir)
        #expect(!integration.isConnected())
        try integration.connect()
        #expect(integration.isConnected())
        #expect(try String(contentsOf: dir.appendingPathComponent("crewnotch.js"), encoding: .utf8).contains("export default"))
    }
}

extension EndToEnd {
    @Suite("OpenCode 2 sessions")
    struct OpenCodeSessions {
        private let sessionId = "opencode:\(UUID().uuidString)"

        private func send(_ event: String, _ status: String, pid: Int? = nil) async -> SessionState? {
            let event = HookEvent(sessionId: sessionId, cwd: Pipeline.workspace.path, event: event, status: status, pid: pid, agent: .opencode)
            await SessionStore.shared.process(.hookReceived(event))
            return await SessionStore.shared.session(for: sessionId)
        }

        /// Sends a message over the socket like the plugin does; returns the app's answer.
        private func exchange(_ message: [String: Any]) async throws -> [String: Any]? {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
            process.arguments = ["-U", Pipeline.socketPath]
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: message))
            try input.fileHandleForWriting.close()
            let answer = await Task.detached { output.fileHandleForReading.readDataToEndOfFile() }.value
            return try? JSONSerialization.jsonObject(with: answer) as? [String: Any]
        }

        @Test("Always allow travels to the notch and back")
        func approval() async throws {
            try await Pipeline.start()
            let message: [String: Any] = [
                "agent": "opencode", "session_id": sessionId, "cwd": Pipeline.workspace.path, "title": "Fix the login",
                "event": "PermissionRequest", "status": "waiting_for_approval", "can_respond": true,
                "tool": "shell", "tool_input": ["command": "npm test", "patterns": "npm test"], "tool_use_id": "per_\(sessionId)",
                "permission_suggestions": [["type": "opencodeAlways", "patterns": ["npm *"]]],
            ]
            async let answer = exchange(message)
            let state = await Pipeline.waitFor(sessionId) { $0?.activePermission != nil }
            let request = try #require(state?.activePermission)
            #expect(request.canRespond)
            #expect(request.formattedInput == "npm test")
            #expect(state?.displayTitle == "Fix the login")

            ApprovalActions.approve(sessionId: sessionId, toolUseId: request.toolUseId, always: true)
            let decision = try #require(try await answer)
            #expect(decision["decision"] as? String == "allow")
            #expect((decision["updated_permissions"] as? [Any])?.count == 1)
            await Pipeline.waitFor(sessionId) { $0?.phase == .processing }
            await Pipeline.endSession(sessionId)
        }

        @Test("The terminal's pid survives events from the background server")
        func keepsPid() async throws {
            let pid = Int(ProcessInfo.processInfo.processIdentifier)
            #expect(await send("PostToolUse", "processing")?.pid == nil)

            // Knowing the terminal must not change what the session is doing
            let attached = try #require(await send("TerminalAttached", "metadata", pid: pid))
            #expect(attached.pid == pid)
            #expect(attached.phase == .processing)

            let stopped = try #require(await send("Stop", "waiting_for_input"))
            #expect(stopped.pid == pid)
            #expect(stopped.phase == .waitingForInput)
            await Pipeline.endSession(sessionId)
        }

        @Test("A finished session without a terminal goes after a while")
        func abandoned() async throws {
            let later = Date().addingTimeInterval(11 * 60)
            let working = try #require(await send("PostToolUse", "processing"))
            #expect(!SessionStore.isAbandoned(working, now: later))

            var finished = try #require(await send("Stop", "waiting_for_input"))
            #expect(!SessionStore.isAbandoned(finished))
            #expect(SessionStore.isAbandoned(finished, now: later))
            finished.pid = 1
            #expect(!SessionStore.isAbandoned(finished, now: later))
            await Pipeline.endSession(sessionId)
        }
    }
}
