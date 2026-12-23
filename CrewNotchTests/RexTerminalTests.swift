//
//  RexTerminalTests.swift
//  CrewNotchTests
//
//  Finding the Rex pane an agent runs in, so the arrow on its row can open it.
//

import Foundation
import Testing
@testable import CrewNotch

@Suite("Rex terminal")
struct RexTerminalTests {
    let server = "/Users/me/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"

    @Test("An agent in Rex is traced to the Rex Server that runs its shell")
    func findsServer() throws {
        let chain = [(50, 40, "claude"), (40, 30, "/bin/zsh"), (30, 20, "/usr/bin/login"), (20, 1, server)]
        let tree = Dictionary(uniqueKeysWithValues: chain.map { pid, ppid, command in
            (pid, CrewNotch.ProcessInfo(pid: pid, ppid: ppid, command: command, tty: nil))
        })
        let terminal = try #require(ProcessTreeBuilder.shared.findTerminalPid(forProcess: 50, tree: tree))
        #expect(terminal == 20)
        #expect(RexTerminal.isServer(server))
        #expect(!RexTerminal.isServer("/Applications/Rex.app/Contents/MacOS/Rex"))
        #expect(!RexTerminal.isServer("/Applications/Ghostty.app/Contents/MacOS/ghostty"))
    }

    @Test("The pane comes from the environment, not from a prompt that mentions one")
    func readsBlock() {
        let process = "claude explain REX_BLOCK=block:0000-dead HOME=/Users/me REX_BLOCK=block:01a2a498-bbc8-729f-ba75-068d760d7f66 TERM=xterm"
        #expect(RexTerminal.block(inEnvironment: process) == "block:01a2a498-bbc8-729f-ba75-068d760d7f66")
        #expect(RexTerminal.block(inEnvironment: "claude HOME=/Users/me TERM=xterm") == nil)
    }

    @Test("Steps to the agent's tab, then to its pane, then stops")
    func steps() throws {
        func layout(active: String, focused: String) throws -> RexTerminal.Layout {
            let json = """
                {"revision": 1, "session_id": "session:1", "active_window_id": "\(active)", "windows": [
                  {"window_id": "window:a", "focused_block_id": "\(focused)", "layers": [
                    {"kind": "tiled", "blocks": [{"block_id": "block:a1"}, {"block_id": "block:a2"}]}]},
                  {"window_id": "window:b", "focused_block_id": "block:b1", "layers": [{"blocks": [{"block_id": "block:b1"}]}]},
                  {"window_id": "window:c", "focused_block_id": "block:c1", "layers": [{"blocks": [{"block_id": "block:c1"}]}]}
                ]}
                """
            return try JSONDecoder().decode(RexTerminal.Layout.self, from: Data(json.utf8))
        }
        let far = try #require(try layout(active: "window:c", focused: "block:a1").step(toward: "block:a2"))
        #expect(far.contains("repeat 2 times") && far.contains("client.tab.previous"))
        let forward = try #require(try layout(active: "window:a", focused: "block:a1").step(toward: "block:b1"))
        #expect(forward.contains("repeat 1 times") && forward.contains("client.tab.next"))
        #expect(try layout(active: "window:a", focused: "block:a1").step(toward: "block:a2") == "perform \"pane.focus_next\"")
        #expect(try layout(active: "window:a", focused: "block:a2").step(toward: "block:a2") == nil)
        #expect(try layout(active: "window:a", focused: "block:a2").step(toward: "block:gone") == nil)
    }
}
