//
//  RexTerminal.swift
//  CrewNotch
//
//  Rex keeps its shells under a background "Rex Server", so Rex.app is never
//  an ancestor of the agent. The server knows which tab and pane an agent is
//  in, but `rex focus` doesn't move what the app shows, and choosing a tab
//  directly needs Rex's Remote Control, which is off by default. Its
//  AppleScript actions work without it, so step to the tab with those.
//

import Foundation

nonisolated enum RexTerminal {
    static let bundleIdentifier = "com.superlogical.rex"

    /// Rex's command line tool. Always run it from here, never from a path in
    /// the process list: a process can claim any name there.
    static let tool = FileManager.default.homeDirectoryForCurrentUser.path
        + "/Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"

    static func isServer(_ command: String) -> Bool {
        command.hasSuffix("/Rex Server.app/Contents/MacOS/rex")
    }

    /// Shows the tab and pane `pid` runs in. Rex must be in front: it ignores
    /// tab actions otherwise.
    static func showPane(ofProcess pid: Int) async {
        let shell = ProcessExecutor.shared
        guard let process = await shell.runOrNil("/bin/ps", arguments: ["eww", "-o", "command=", "-p", String(pid)]),
              let block = block(inEnvironment: process) else { return }

        func layout() async -> Layout? {
            await shell.runOrNil(tool, arguments: ["session", "inspect", block, "--json"])
                .flatMap { try? JSONDecoder().decode(Layout.self, from: Data($0.utf8)) }
        }

        guard var current = await layout(),
              current.session_id.wholeMatch(of: /session:[0-9a-f-]+/) != nil,
              await tell("show (first session whose id ends with \"\(current.session_id)\")") else { return }
        // Each step tells the server what the app shows now, so look again after it.
        for _ in 0..<6 {
            guard let step = current.step(toward: block), await tell(step) else { return }
            try? await Task.sleep(for: .milliseconds(150))
            guard let next = await layout() else { return }
            current = next
        }
    }

    /// The pane Rex put in a process's environment. The environment follows
    /// the arguments, so the last match is the real one.
    static func block(inEnvironment process: String) -> String? {
        process.matches(of: /\bREX_BLOCK=(block:[0-9a-f-]+)/).last.map { String($0.1) }
    }

    private static func tell(_ statement: String) async -> Bool {
        await TerminalMessenger.run("""
            tell application id "\(bundleIdentifier)"
                \(statement)
            end tell
            return true
            """)
    }

    /// A session as `rex session inspect --json` prints it.
    struct Layout: Decodable {
        struct Window: Decodable {
            struct Layer: Decodable { let blocks: [Block]? }
            struct Block: Decodable { let block_id: String }
            let window_id: String
            let focused_block_id: String?
            let layers: [Layer]
        }
        let session_id: String
        let active_window_id: String?
        let windows: [Window]

        /// The AppleScript that brings `block` closer to being shown and focused; nil once it is.
        func step(toward block: String) -> String? {
            guard let active = windows.firstIndex(where: { $0.window_id == active_window_id }),
                  let target = windows.firstIndex(where: { window in
                      window.layers.contains { $0.blocks?.contains { $0.block_id == block } == true }
                  }) else { return nil }
            if active != target {
                let action = target > active ? "client.tab.next" : "client.tab.previous"
                return """
                    repeat \(abs(target - active)) times
                        perform "\(action)"
                    end repeat
                    """
            }
            return windows[target].focused_block_id == block ? nil : "perform \"pane.focus_next\""
        }
    }
}
