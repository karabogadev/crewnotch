//
//  OpenCodeIntegration.swift
//  CrewNotch
//
//  OpenCode has no shell hooks; it loads JS plugins from its config folder.
//  CrewNotch drops its own plugins there, one for each major version.
//

import Foundation

nonisolated struct OpenCodeIntegration: AgentIntegration {
    let agent = AgentKind.opencode
    var configDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/opencode")

    /// OpenCode loads plugins from both `plugin` and `plugins`; reuse a folder the user already has.
    private var pluginsDir: URL {
        let plural = configDir.appendingPathComponent("plugins")
        return FileManager.default.fileExists(atPath: plural.path) ? plural : configDir.appendingPathComponent("plugin")
    }

    /// For OpenCode 1, which loads single files and ignores folders.
    private var v1File: URL { pluginsDir.appendingPathComponent("crewnotch.js") }

    /// For OpenCode 2, which can't run version 1 plugins: `server.js` runs in its
    /// background server, `tui.js` in every terminal.
    private var v2Folder: URL { pluginsDir.appendingPathComponent("crewnotch") }
    private static let v2Files = ["server.js": "crewnotch-opencode-server", "tui.js": "crewnotch-opencode-tui"]

    var setupNote: String? { "OpenCode 2 loads the plugin right away. Restart OpenCode 1 to load it." }

    func isDetected() -> Bool {
        AgentDetection.binaryExists("opencode") || AgentDetection.exists(".config/opencode")
    }

    func isConnected() -> Bool {
        FileManager.default.fileExists(atPath: v1File.path) && FileManager.default.fileExists(atPath: v2Folder.path)
    }

    func connect() throws {
        let v1Source = try Self.bundled("crewnotch-opencode")
        let v2Sources = try Self.v2Files.mapValues(Self.bundled)
        let fm = FileManager.default
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        if v2Sources.contains(where: { (try? Data(contentsOf: v2Folder.appendingPathComponent($0.key))) != $0.value }) {
            // OpenCode 2 watches the folder and loads changes at once, so both files go in together
            let staged = fm.temporaryDirectory.appendingPathComponent("crewnotch-\(UUID().uuidString)")
            try fm.createDirectory(at: staged, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staged) }
            for (name, source) in v2Sources {
                try source.write(to: staged.appendingPathComponent(name))
            }
            if fm.fileExists(atPath: v2Folder.path) {
                _ = try fm.replaceItemAt(v2Folder, withItemAt: staged)
            } else {
                try fm.moveItem(at: staged, to: v2Folder)
            }
        }
        if (try? Data(contentsOf: v1File)) != v1Source {
            try v1Source.write(to: v1File, options: .atomic)
        }
    }

    func disconnect() throws {
        try JSONConfigFile.remove(v1File)
        try JSONConfigFile.remove(v2Folder)
    }

    private static func bundled(_ name: String) throws -> Data {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js") else {
            throw IntegrationError.missingBundledScript
        }
        return try Data(contentsOf: url)
    }
}

/// DeepSeek Harness is read from its session logs, so there is nothing to
/// install; connecting just turns the log watcher on.
nonisolated struct DeepSeekIntegration: AgentIntegration {
    let agent = AgentKind.deepseek

    func isDetected() -> Bool {
        AgentDetection.appInstalled(agent.appBundleIdentifiers()) || AgentDetection.exists(".dsh")
    }

    func isConnected() -> Bool {
        AppSettings.connectedAgents.contains(agent)
    }

    func connect() throws {}
    func disconnect() throws {}
}
