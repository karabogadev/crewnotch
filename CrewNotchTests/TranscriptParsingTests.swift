//
//  TranscriptParsingTests.swift
//  CrewNotchTests
//
//  Transcripts are read again on every sync, and a long session's files pass a
//  gigabyte: each read must pick up only what was appended.
//

import Foundation
import Testing
@testable import CrewNotch

@Suite("Transcript parsing")
struct TranscriptParsingTests {
    let sessionId = UUID().uuidString.lowercased()
    let folder: URL
    let transcript: URL
    let agentFile: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("crewnotch-transcripts-\(sessionId)")
        transcript = folder.appendingPathComponent("\(sessionId).jsonl")
        agentFile = folder.appendingPathComponent("\(sessionId)/subagents/agent-a1.jsonl")
        try FileManager.default.createDirectory(at: agentFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        ClaudeTranscripts.register(sessionId: sessionId, path: transcript.path)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    private func append(_ text: String, to file: URL) throws {
        if !FileManager.default.fileExists(atPath: file.path) {
            try Data().write(to: file)
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func toolUse(_ id: String, _ name: String = "Bash") -> String {
        #"{"type":"assistant","uuid":"u-\#(id)","timestamp":"2026-12-24T19:00:00.000Z","message":{"content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":{"command":"ls"}}]}}"# + "\n"
    }

    private func toolResult(_ id: String) -> String {
        #"{"type":"user","uuid":"r-\#(id)","message":{"content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"ok"}]}}"# + "\n"
    }

    private func subagentTools() async -> [SubagentToolCall] {
        await ConversationParser.shared.parseSubagentTools(sessionId: sessionId, agentId: "a1", cwd: folder.path)
    }

    @Test("A subagent's tools follow its growing file")
    func subagentGrows() async throws {
        defer { cleanUp() }
        try append(toolUse("t1"), to: agentFile)
        var tools = await subagentTools()
        #expect(tools.map(\.id) == ["t1"])
        #expect(tools.first?.status == .running)
        #expect(tools.first?.input == ["command": "ls"])

        // The result arrives in a later read, with the next tool only half written
        let next = toolUse("t2", "Read")
        try append(toolResult("t1") + next.prefix(40), to: agentFile)
        tools = await subagentTools()
        #expect(tools.map(\.id) == ["t1"])
        #expect(tools.first?.status == .success)

        try append(String(next.dropFirst(40)), to: agentFile)
        tools = await subagentTools()
        #expect(tools.map(\.name) == ["Bash", "Read"])
        #expect(tools.map(\.status) == [.success, .running])
        #expect(await subagentTools() == tools)
    }

    @Test("A subagent file that was rewritten is read from the start")
    func subagentRewritten() async throws {
        defer { cleanUp() }
        try append(toolUse("t1") + toolUse("t2"), to: agentFile)
        #expect(await subagentTools().count == 2)
        try Data(toolUse("t3").utf8).write(to: agentFile)
        #expect(await subagentTools().map(\.id) == ["t3"])
    }

    @Test("Files larger than one read come through whole")
    func largeFile() async throws {
        defer { cleanUp() }
        // One line longer than a read, among many short ones
        let long = toolResult("t0").replacingOccurrences(of: "\"ok\"", with: "\"" + String(repeating: "ü", count: 5_000_000) + "\"")
        let many = (1...20_000).map { toolUse("t\($0)") }.joined()
        try append(toolUse("t0") + long + many, to: agentFile)
        let tools = await subagentTools()
        #expect(tools.map(\.id) == (0...20_000).map { "t\($0)" })
        #expect(tools.first?.status == .success)

        try append(toolUse("t0") + long + many, to: transcript)
        let result = await ConversationParser.shared.parseIncremental(sessionId: sessionId, cwd: folder.path)
        #expect(result?.newMessages.count == 20_001)
        #expect(result?.toolResults["t0"]?.content?.count == 5_000_000)
    }

    @Test("An unchanged transcript has no new messages")
    func unchangedTranscript() async throws {
        defer { cleanUp() }
        let parser = ConversationParser.shared
        #expect(await parser.parseIncremental(sessionId: sessionId, cwd: folder.path) == nil)

        try append(toolUse("t1"), to: transcript)
        #expect(await parser.parseIncremental(sessionId: sessionId, cwd: folder.path)?.newMessages.count == 1)
        let again = await parser.parseIncremental(sessionId: sessionId, cwd: folder.path)
        #expect(again?.newMessages.isEmpty == true)
        #expect(again?.allMessages.count == 1)

        // A line still being written waits for the rest of it
        let next = toolUse("t2")
        try append(String(next.prefix(50)), to: transcript)
        #expect(await parser.parseIncremental(sessionId: sessionId, cwd: folder.path)?.newMessages.isEmpty == true)
        try append(String(next.dropFirst(50)), to: transcript)
        #expect(await parser.parseIncremental(sessionId: sessionId, cwd: folder.path)?.newMessages.count == 1)

        // A result adds no message of its own, but must still be reported
        try append(toolResult("t1"), to: transcript)
        let done = await parser.parseIncremental(sessionId: sessionId, cwd: folder.path)
        #expect(done?.newMessages.isEmpty == true)
        #expect(done?.completedToolIds == ["t1"])
    }
}
