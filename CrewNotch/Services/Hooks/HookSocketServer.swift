//
//  HookSocketServer.swift
//  CrewNotch
//
//  Unix domain socket server for real-time hook events
//  Supports request/response for permission decisions
//

import Foundation
import os.log

/// Logger for hook socket server
private let logger = Logger(subsystem: "com.karabogadev.crewnotch", category: "Hooks")

/// Normalized event sent by `crewnotch-hook.py` (or a built-in watcher) for any agent.
struct HookEvent: Codable, Sendable {
    let sessionId: String
    let cwd: String
    let event: String
    let status: String
    let pid: Int?
    let tty: String?
    let tool: String?
    let toolInput: [String: AnyCodable]?
    var toolUseId: String?
    let notificationType: String?
    let message: String?

    /// Which agent produced the event. Missing means Claude Code (older hook scripts).
    let agent: AgentKind
    /// Whether the hook is waiting for a decision CrewNotch can answer.
    var canRespond: Bool
    /// Prompt the user just submitted (UserPromptSubmit), for agents without a parsed transcript.
    let prompt: String?
    /// Final assistant reply of the turn, when the agent reports it.
    let assistantMessage: String?
    /// Conversation title, when the agent reports it.
    let title: String?
    /// Front end of a multi-app agent (e.g. Antigravity "app" vs "ide").
    let sourceApp: String?
    /// Claude Code's own transcript file for the session
    let transcriptPath: String?
    /// Permission rules Claude Code offers as "always allow" for this request
    let permissionSuggestions: [AnyCodable]?
    /// Branch of the repo the agent works in, read by the hook
    let gitBranch: String?
    /// Result of a TaskCreate call (carries the new task's id)
    let toolResponse: [String: AnyCodable]?
    /// `crewnotch run`: how the command ended
    let exitCode: Int?
    let signal: Int?
    let durationSeconds: Double?

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case cwd, event, status, pid, tty, tool
        case toolInput = "tool_input"
        case toolUseId = "tool_use_id"
        case notificationType = "notification_type"
        case message, agent, prompt, title
        case canRespond = "can_respond"
        case assistantMessage = "assistant_message"
        case sourceApp = "source_app"
        case transcriptPath = "transcript_path"
        case permissionSuggestions = "permission_suggestions"
        case exitCode = "exit_code"
        case toolResponse = "tool_response"
        case gitBranch = "git_branch"
        case signal
        case durationSeconds = "duration_seconds"
    }

    nonisolated init(
        sessionId: String, cwd: String, event: String, status: String,
        pid: Int? = nil, tty: String? = nil, tool: String? = nil,
        toolInput: [String: AnyCodable]? = nil, toolUseId: String? = nil,
        notificationType: String? = nil, message: String? = nil,
        agent: AgentKind, canRespond: Bool = false, prompt: String? = nil,
        assistantMessage: String? = nil, title: String? = nil, sourceApp: String? = nil,
        transcriptPath: String? = nil, permissionSuggestions: [AnyCodable]? = nil
    ) {
        self.sessionId = sessionId
        self.cwd = cwd
        self.event = event
        self.status = status
        self.pid = pid
        self.tty = tty
        self.tool = tool
        self.toolInput = toolInput
        self.toolUseId = toolUseId
        self.notificationType = notificationType
        self.message = message
        self.agent = agent
        self.canRespond = canRespond
        self.prompt = prompt
        self.assistantMessage = assistantMessage
        self.title = title
        self.sourceApp = sourceApp
        self.transcriptPath = transcriptPath
        self.permissionSuggestions = permissionSuggestions
        self.exitCode = nil
        self.toolResponse = nil
        self.gitBranch = nil
        self.signal = nil
        self.durationSeconds = nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        event = try c.decode(String.self, forKey: .event)
        status = try c.decode(String.self, forKey: .status)
        pid = try c.decodeIfPresent(Int.self, forKey: .pid)
        tty = try c.decodeIfPresent(String.self, forKey: .tty)
        tool = try c.decodeIfPresent(String.self, forKey: .tool)
        toolInput = try? c.decodeIfPresent([String: AnyCodable].self, forKey: .toolInput)
        toolUseId = try c.decodeIfPresent(String.self, forKey: .toolUseId)
        notificationType = try c.decodeIfPresent(String.self, forKey: .notificationType)
        message = try c.decodeIfPresent(String.self, forKey: .message)
        agent = (try? c.decodeIfPresent(AgentKind.self, forKey: .agent)) ?? .claude
        canRespond = try c.decodeIfPresent(Bool.self, forKey: .canRespond) ?? agent.supportsApproval
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt)
        assistantMessage = try c.decodeIfPresent(String.self, forKey: .assistantMessage)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        sourceApp = try c.decodeIfPresent(String.self, forKey: .sourceApp)
        transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        permissionSuggestions = try? c.decodeIfPresent([AnyCodable].self, forKey: .permissionSuggestions)
        exitCode = try? c.decodeIfPresent(Int.self, forKey: .exitCode)
        toolResponse = try? c.decodeIfPresent([String: AnyCodable].self, forKey: .toolResponse)
        gitBranch = try? c.decodeIfPresent(String.self, forKey: .gitBranch)
        signal = try? c.decodeIfPresent(Int.self, forKey: .signal)
        durationSeconds = try? c.decodeIfPresent(Double.self, forKey: .durationSeconds)
    }

    /// A finished command's outcome in the user's language.
    var commandSummary: String? {
        guard agent == .command, let exitCode else { return nil }
        let took = Duration.seconds(durationSeconds ?? 0).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
        if exitCode == 0 { return String(localized: "Finished in \(took)") }
        if let signal, [2, 15, 1].contains(signal) { return String(localized: "Stopped after \(took)") }
        return String(localized: "Failed with exit code \(exitCode) after \(took)")
    }

    var sessionPhase: SessionPhase {
        determinePhase()
    }

    /// An approval request, whether or not CrewNotch can answer it.
    nonisolated var isPermissionRequest: Bool {
        event == "PermissionRequest" && status == "waiting_for_approval"
    }

    /// Whether the hook is blocked waiting for a decision from the app.
    nonisolated var expectsResponse: Bool {
        isPermissionRequest && canRespond
    }
}

/// Response to send back to the hook
struct HookResponse: Codable {
    let decision: String // "allow", "deny", or "ask"
    let reason: String?
    /// Replacement tool input (answers to AskUserQuestion)
    var updatedInput: [String: AnyCodable]? = nil
    /// Permission rules to save ("always allow")
    var updatedPermissions: [AnyCodable]? = nil

    enum CodingKeys: String, CodingKey {
        case decision, reason
        case updatedInput = "updated_input"
        case updatedPermissions = "updated_permissions"
    }
}

/// Pending permission request waiting for user decision
struct PendingPermission: Sendable {
    let sessionId: String
    let toolUseId: String
    let clientSocket: Int32
    let event: HookEvent
    let receivedAt: Date
}

/// Callback for hook events
typealias HookEventHandler = @Sendable (HookEvent) -> Void

/// Callback for permission response failures (socket died)
typealias PermissionFailureHandler = @Sendable (_ sessionId: String, _ toolUseId: String) -> Void

/// Unix domain socket server that receives events from Claude Code hooks
/// Uses GCD DispatchSource for non-blocking I/O
class HookSocketServer {
    static let shared = HookSocketServer()
    /// Lives in ~/.crewnotch (mode 0700) rather than /tmp so other local users
    /// can't impersonate the app and answer approval requests.
    nonisolated static let defaultSocketPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".crewnotch/crewnotch.sock").path

    /// Where the server listens; set once by `start` (tests pass their own).
    private var socketPath = HookSocketServer.defaultSocketPath

    private var serverSocket: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var eventHandler: HookEventHandler?
    private var permissionFailureHandler: PermissionFailureHandler?
    private let queue = DispatchQueue(label: "com.karabogadev.crewnotch.socket", qos: .userInitiated)

    /// Pending permission requests indexed by toolUseId
    private var pendingPermissions: [String: PendingPermission] = [:]
    /// Last time pending hooks were checked for having gone away
    private var lastProbe = Date.distantPast
    private let permissionsLock = NSLock()

    /// Cache tool_use_id from PreToolUse to correlate with PermissionRequest
    /// Key: "sessionId:toolName:serializedInput" -> Queue of tool_use_ids (FIFO)
    /// PermissionRequest events don't include tool_use_id, so we cache from PreToolUse
    private var toolUseIdCache: [String: [String]] = [:]
    private let cacheLock = NSLock()

    private init() {}

    /// Start the socket server
    func start(
        socketPath: String = HookSocketServer.defaultSocketPath,
        onEvent: @escaping HookEventHandler,
        onPermissionFailure: PermissionFailureHandler? = nil
    ) {
        queue.async { [weak self] in
            self?.startServer(socketPath: socketPath, onEvent: onEvent, onPermissionFailure: onPermissionFailure)
        }
    }

    private func startServer(socketPath: String, onEvent: @escaping HookEventHandler, onPermissionFailure: PermissionFailureHandler?) {
        guard serverSocket < 0 else { return }

        self.socketPath = socketPath
        eventHandler = onEvent
        permissionFailureHandler = onPermissionFailure

        let socketDirectory = (socketPath as NSString).deletingLastPathComponent
        do {
            try FileManager.default.createDirectory(atPath: socketDirectory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: socketDirectory)
        } catch {
            logger.error("Failed to prepare socket directory: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard socketPath.utf8.count < MemoryLayout.size(ofValue: sockaddr_un().sun_path) else {
            logger.error("Socket path too long: \(socketPath, privacy: .public)")
            return
        }

        unlink(socketPath)

        serverSocket = socket(AF_UNIX, SOCK_STREAM, 0)
        guard serverSocket >= 0 else {
            logger.error("Failed to create socket: \(errno)")
            return
        }

        let flags = fcntl(serverSocket, F_GETFL)
        _ = fcntl(serverSocket, F_SETFL, flags | O_NONBLOCK)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        socketPath.withCString { ptr in
            withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
                let pathBufferPtr = UnsafeMutableRawPointer(pathPtr)
                    .assumingMemoryBound(to: CChar.self)
                strcpy(pathBufferPtr, ptr)
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                bind(serverSocket, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }

        guard bindResult == 0 else {
            logger.error("Failed to bind socket: \(errno)")
            close(serverSocket)
            serverSocket = -1
            return
        }

        chmod(socketPath, 0o600)

        guard listen(serverSocket, 10) == 0 else {
            logger.error("Failed to listen: \(errno)")
            close(serverSocket)
            serverSocket = -1
            return
        }

        logger.info("Listening on \(socketPath, privacy: .public)")

        acceptSource = DispatchSource.makeReadSource(fileDescriptor: serverSocket, queue: queue)
        acceptSource?.setEventHandler { [weak self] in
            self?.acceptConnection()
        }
        acceptSource?.setCancelHandler { [weak self] in
            if let fd = self?.serverSocket, fd >= 0 {
                close(fd)
                self?.serverSocket = -1
            }
        }
        acceptSource?.resume()
    }

    /// Stop the socket server
    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        unlink(socketPath)

        permissionsLock.lock()
        for (_, pending) in pendingPermissions {
            close(pending.clientSocket)
        }
        pendingPermissions.removeAll()
        permissionsLock.unlock()
    }

    /// Respond to a pending permission request by toolUseId
    func respondToPermission(toolUseId: String, decision: String, reason: String? = nil) {
        respondToPermission(toolUseId: toolUseId, response: HookResponse(decision: decision, reason: reason))
    }

    /// `completion` gets whether the hook really received the answer.
    func respondToPermission(toolUseId: String, response: HookResponse, completion: (@Sendable (Bool) -> Void)? = nil) {
        queue.async { [weak self] in
            let delivered = self?.sendPermissionResponse(toolUseId: toolUseId, response: response) ?? false
            completion?(delivered)
        }
    }

    /// Finds requests whose hook has gone away (answered in the agent itself,
    /// timed out, or killed) by writing a newline, which a live hook ignores
    /// as leading whitespace before the JSON answer.
    func probePendingPermissions() {
        queue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            guard now.timeIntervalSince(self.lastProbe) >= 10 else { return }
            self.lastProbe = now
            self.permissionsLock.lock()
            let all = Array(self.pendingPermissions.values)
            self.permissionsLock.unlock()
            for pending in all {
                var newline: UInt8 = 10
                if write(pending.clientSocket, &newline, 1) < 0 && errno != EAGAIN && errno != EWOULDBLOCK {
                    self.permissionsLock.lock()
                    let removed = self.pendingPermissions.removeValue(forKey: pending.toolUseId) != nil
                    self.permissionsLock.unlock()
                    guard removed else { continue }
                    close(pending.clientSocket)
                    logger.debug("Hook went away for \(pending.sessionId.prefix(8), privacy: .public)")
                    self.permissionFailureHandler?(pending.sessionId, pending.toolUseId)
                }
            }
        }
    }

    /// Respond to permission by sessionId (finds the most recent pending for that session)
    func respondToPermissionBySession(sessionId: String, decision: String, reason: String? = nil) {
        queue.async { [weak self] in
            self?.sendPermissionResponseBySession(sessionId: sessionId, decision: decision, reason: reason)
        }
    }

    /// Cancel all pending permissions for a session (when Claude stops waiting)
    func cancelPendingPermissions(sessionId: String) {
        queue.async { [weak self] in
            self?.cleanupPendingPermissions(sessionId: sessionId)
        }
    }

    /// Check if there's a pending permission request for a session
    func hasPendingPermission(sessionId: String) -> Bool {
        permissionsLock.lock()
        defer { permissionsLock.unlock() }
        return pendingPermissions.values.contains { $0.sessionId == sessionId }
    }

    /// Get the pending permission details for a session (if any)
    func getPendingPermission(sessionId: String) -> (toolName: String?, toolId: String?, toolInput: [String: AnyCodable]?)? {
        permissionsLock.lock()
        defer { permissionsLock.unlock() }
        guard let pending = pendingPermissions.values.first(where: { $0.sessionId == sessionId }) else {
            return nil
        }
        return (pending.event.tool, pending.toolUseId, pending.event.toolInput)
    }

    /// A request whose hook is still waiting, with when it arrived.
    func pendingRequest(toolUseId: String) -> (event: HookEvent, receivedAt: Date)? {
        permissionsLock.lock()
        defer { permissionsLock.unlock() }
        return pendingPermissions[toolUseId].map { ($0.event, $0.receivedAt) }
    }

    /// Every request still waiting, oldest first. Read on the server's queue, so
    /// one that is just coming in is either listed or sees the current settings.
    func pendingRequests(_ completion: @escaping @Sendable ([HookEvent]) -> Void) {
        queue.async { [weak self] in
            guard let self else { return }
            self.permissionsLock.lock()
            let requests = self.pendingPermissions.values.sorted { $0.receivedAt < $1.receivedAt }.map(\.event)
            self.permissionsLock.unlock()
            completion(requests)
        }
    }

    /// Cancel a specific pending permission by toolUseId (when tool completes via terminal approval)
    func cancelPendingPermission(toolUseId: String) {
        queue.async { [weak self] in
            self?.cleanupSpecificPermission(toolUseId: toolUseId)
        }
    }

    private func cleanupSpecificPermission(toolUseId: String) {
        permissionsLock.lock()
        guard let pending = pendingPermissions.removeValue(forKey: toolUseId) else {
            permissionsLock.unlock()
            return
        }
        permissionsLock.unlock()

        logger.debug("Tool completed externally, closing socket for \(pending.sessionId.prefix(8), privacy: .public) tool:\(toolUseId.prefix(12), privacy: .public)")
        close(pending.clientSocket)
    }

    private func cleanupPendingPermissions(sessionId: String) {
        permissionsLock.lock()
        let matching = pendingPermissions.filter { $0.value.sessionId == sessionId }
        for (toolUseId, pending) in matching {
            logger.debug("Cleaning up stale permission for \(sessionId.prefix(8), privacy: .public) tool:\(toolUseId.prefix(12), privacy: .public)")
            close(pending.clientSocket)
            pendingPermissions.removeValue(forKey: toolUseId)
        }
        permissionsLock.unlock()
    }

    // MARK: - Tool Use ID Cache

    /// Encoder with sorted keys for deterministic cache keys
    private static let sortedEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    /// Generate cache key from event properties
    private func cacheKey(sessionId: String, toolName: String?, toolInput: [String: AnyCodable]?) -> String {
        let inputStr: String
        if let input = toolInput,
           let data = try? Self.sortedEncoder.encode(input),
           let str = String(data: data, encoding: .utf8) {
            inputStr = str
        } else {
            inputStr = "{}"
        }
        return "\(sessionId):\(toolName ?? "unknown"):\(inputStr)"
    }

    /// Cache tool_use_id from PreToolUse event (FIFO queue per key)
    private func cacheToolUseId(event: HookEvent) {
        guard let toolUseId = event.toolUseId else { return }

        let key = cacheKey(sessionId: event.sessionId, toolName: event.tool, toolInput: event.toolInput)

        cacheLock.lock()
        if toolUseIdCache[key] == nil {
            toolUseIdCache[key] = []
        }
        toolUseIdCache[key]?.append(toolUseId)
        cacheLock.unlock()

        logger.debug("Cached tool_use_id for \(event.sessionId.prefix(8), privacy: .public) tool:\(event.tool ?? "?", privacy: .public) id:\(toolUseId.prefix(12), privacy: .public)")
    }

    /// Pop and return cached tool_use_id for PermissionRequest (FIFO)
    private func popCachedToolUseId(event: HookEvent) -> String? {
        let key = cacheKey(sessionId: event.sessionId, toolName: event.tool, toolInput: event.toolInput)

        cacheLock.lock()
        defer { cacheLock.unlock() }

        guard var queue = toolUseIdCache[key], !queue.isEmpty else {
            return nil
        }

        let toolUseId = queue.removeFirst()

        if queue.isEmpty {
            toolUseIdCache.removeValue(forKey: key)
        } else {
            toolUseIdCache[key] = queue
        }

        logger.debug("Retrieved cached tool_use_id for \(event.sessionId.prefix(8), privacy: .public) tool:\(event.tool ?? "?", privacy: .public) id:\(toolUseId.prefix(12), privacy: .public)")
        return toolUseId
    }

    /// Clean up cache entries for a session (on session end)
    private func cleanupCache(sessionId: String) {
        cacheLock.lock()
        let keysToRemove = toolUseIdCache.keys.filter { $0.hasPrefix("\(sessionId):") }
        for key in keysToRemove {
            toolUseIdCache.removeValue(forKey: key)
        }
        cacheLock.unlock()

        if !keysToRemove.isEmpty {
            logger.debug("Cleaned up \(keysToRemove.count) cache entries for session \(sessionId.prefix(8), privacy: .public)")
        }
    }

    // MARK: - Private

    private func acceptConnection() {
        let clientSocket = accept(serverSocket, nil, nil)
        guard clientSocket >= 0 else { return }

        var nosigpipe: Int32 = 1
        setsockopt(clientSocket, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        handleClient(clientSocket)
    }

    private func handleClient(_ clientSocket: Int32) {
        let flags = fcntl(clientSocket, F_GETFL)
        _ = fcntl(clientSocket, F_SETFL, flags | O_NONBLOCK)

        var allData = Data()
        var buffer = [UInt8](repeating: 0, count: 131072)
        var pollFd = pollfd(fd: clientSocket, events: Int16(POLLIN), revents: 0)

        let startTime = Date()
        while Date().timeIntervalSince(startTime) < 0.5 {
            let pollResult = poll(&pollFd, 1, 50)

            if pollResult > 0 && (pollFd.revents & Int16(POLLIN)) != 0 {
                let bytesRead = read(clientSocket, &buffer, buffer.count)

                if bytesRead > 0 {
                    allData.append(contentsOf: buffer[0..<bytesRead])
                } else if bytesRead == 0 {
                    break
                } else if errno != EAGAIN && errno != EWOULDBLOCK {
                    break
                }
            } else if pollResult == 0 {
                if !allData.isEmpty {
                    break
                }
            } else {
                break
            }
        }

        guard !allData.isEmpty else {
            close(clientSocket)
            return
        }

        let data = allData

        guard let event = try? JSONDecoder().decode(HookEvent.self, from: data) else {
            logger.warning("Failed to parse event: \(String(data: data, encoding: .utf8) ?? "?", privacy: .public)")
            close(clientSocket)
            return
        }

        logger.debug("Received: \(event.event, privacy: .public) for \(event.sessionId.prefix(8), privacy: .public)")

        if event.event == "PreToolUse" {
            cacheToolUseId(event: event)
        }

        if event.event == "SessionEnd" {
            cleanupCache(sessionId: event.sessionId)
            cleanupPendingPermissions(sessionId: event.sessionId)
        }

        if event.agent == .command && !AppSettings.showCommandSessions {
            close(clientSocket)
            return
        }

        if event.expectsResponse && !AppSettings.approveFromNotch {
            // Let the agent show its own prompt; the notch still shows "needs you".
            close(clientSocket)
            var observedOnly = event
            observedOnly.canRespond = false
            eventHandler?(observedOnly)
            return
        }

        if event.expectsResponse && ApprovalActions.approvesAutomatically(event) {
            // Allowed before it becomes a request: nothing to show, no sound, and
            // no tool_use_id needed (its cache entry is still used up, so the
            // next identical call pairs with its own id)
            if event.toolUseId == nil { _ = popCachedToolUseId(event: event) }
            let delivered = send(HookResponse(decision: "allow", reason: nil), to: clientSocket)
            logger.info("Auto-approved \(event.tool ?? "?", privacy: .public) for \(event.sessionId.prefix(8), privacy: .public) (delivered: \(delivered, privacy: .public))")
            return
        }

        if event.expectsResponse {
            let toolUseId: String
            if let eventToolUseId = event.toolUseId {
                toolUseId = eventToolUseId
            } else if let cachedToolUseId = popCachedToolUseId(event: event) {
                toolUseId = cachedToolUseId
            } else {
                logger.warning("Permission request missing tool_use_id for \(event.sessionId.prefix(8), privacy: .public) - no cache hit")
                close(clientSocket)
                var observedOnly = event
                observedOnly.canRespond = false
                eventHandler?(observedOnly)
                return
            }

            logger.debug("Permission request - keeping socket open for \(event.sessionId.prefix(8), privacy: .public) tool:\(toolUseId.prefix(12), privacy: .public)")

            var updatedEvent = event
            updatedEvent.toolUseId = toolUseId

            let pending = PendingPermission(
                sessionId: event.sessionId,
                toolUseId: toolUseId,
                clientSocket: clientSocket,
                event: updatedEvent,
                receivedAt: Date()
            )
            permissionsLock.lock()
            let replaced = pendingPermissions.updateValue(pending, forKey: toolUseId)
            permissionsLock.unlock()
            // The same request sent twice: the older hook gets no answer, not a leak
            if let replaced { close(replaced.clientSocket) }

            eventHandler?(updatedEvent)
            return
        } else {
            close(clientSocket)
        }

        eventHandler?(event)
    }

    @discardableResult
    private func sendPermissionResponse(toolUseId: String, response: HookResponse) -> Bool {
        let decision = response.decision
        permissionsLock.lock()
        guard let pending = pendingPermissions.removeValue(forKey: toolUseId) else {
            permissionsLock.unlock()
            logger.debug("No pending permission for toolUseId: \(toolUseId.prefix(12), privacy: .public)")
            return false
        }
        permissionsLock.unlock()

        let age = Date().timeIntervalSince(pending.receivedAt)
        logger.info("Sending response: \(decision, privacy: .public) for \(pending.sessionId.prefix(8), privacy: .public) tool:\(toolUseId.prefix(12), privacy: .public) (age: \(String(format: "%.1f", age), privacy: .public)s)")
        return send(response, to: pending.clientSocket)
    }

    /// Sends the answer and closes the hook's socket. Returns whether all of it went out.
    private func send(_ response: HookResponse, to clientSocket: Int32) -> Bool {
        defer { close(clientSocket) }
        guard let data = try? JSONEncoder().encode(response) else { return false }

        // The socket is non-blocking; a short write would leave the hook with half an answer
        let flags = fcntl(clientSocket, F_GETFL)
        _ = fcntl(clientSocket, F_SETFL, flags & ~O_NONBLOCK)
        let written = data.withUnsafeBytes { bytes -> Int in
            guard let baseAddress = bytes.baseAddress else { return -1 }
            return write(clientSocket, baseAddress, data.count)
        }
        if written != data.count {
            logger.error("Write failed with errno: \(errno)")
            return false
        }
        return true
    }

    private func sendPermissionResponseBySession(sessionId: String, decision: String, reason: String?) {
        permissionsLock.lock()
        let matchingPending = pendingPermissions.values
            .filter { $0.sessionId == sessionId }
            .sorted { $0.receivedAt > $1.receivedAt }
            .first

        guard let pending = matchingPending else {
            permissionsLock.unlock()
            logger.debug("No pending permission for session: \(sessionId.prefix(8), privacy: .public)")
            return
        }

        pendingPermissions.removeValue(forKey: pending.toolUseId)
        permissionsLock.unlock()

        let response = HookResponse(decision: decision, reason: reason)
        guard let data = try? JSONEncoder().encode(response) else {
            close(pending.clientSocket)
            permissionFailureHandler?(sessionId, pending.toolUseId)
            return
        }

        let age = Date().timeIntervalSince(pending.receivedAt)
        logger.info("Sending response: \(decision, privacy: .public) for \(sessionId.prefix(8), privacy: .public) tool:\(pending.toolUseId.prefix(12), privacy: .public) (age: \(String(format: "%.1f", age), privacy: .public)s)")

        var writeSuccess = false
        data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else {
                logger.error("Failed to get data buffer address")
                return
            }
            let result = write(pending.clientSocket, baseAddress, data.count)
            if result < 0 {
                logger.error("Write failed with errno: \(errno)")
            } else {
                logger.debug("Write succeeded: \(result) bytes")
                writeSuccess = true
            }
        }

        close(pending.clientSocket)

        if !writeSuccess {
            permissionFailureHandler?(sessionId, pending.toolUseId)
        }
    }
}

// MARK: - AnyCodable for tool_input

/// Type-erasing codable wrapper for heterogeneous values
/// Used to decode JSON objects with mixed value types
struct AnyCodable: Codable, @unchecked Sendable {
    /// The underlying value (nonisolated(unsafe) because Any is not Sendable)
    nonisolated(unsafe) let value: Any

    /// Initialize with any value
    nonisolated init(_ value: Any) {
        self.value = value
    }

    /// Decode from JSON
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            value = NSNull()
        } else if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map { $0.value }
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Cannot decode value")
        }
    }

    /// Encode to JSON
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch value {
        case is NSNull:
            try container.encodeNil()
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            throw EncodingError.invalidValue(value, EncodingError.Context(codingPath: [], debugDescription: "Cannot encode value"))
        }
    }
}
