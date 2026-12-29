import Foundation
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers

/// MCP server entry passed to an ACP agent during `session/new` or `session/load`.
public struct ACPMCPServerConfig: Sendable, Hashable {
    public var name: String
    public var url: String
    public var headers: [String: String]

    public init(name: String, url: String, headers: [String: String] = [:]) {
        self.name = name
        self.url = url
        self.headers = headers
    }

    public var json: JSONValue {
        let headerPairs: [JSONValue] = headers
            .sorted { $0.key < $1.key }
            .map { .object(["name": .string($0.key), "value": .string($0.value)]) }
        return .object([
            "name": .string(name),
            "type": .string("http"),
            "url": .string(url),
            "headers": .array(headerPairs),
        ])
    }
}

/// Parsed capability metadata returned by ACP `initialize`.
public struct ACPInitializeInfo: Sendable, Hashable {
    public var protocolVersion: Int?
    public var agentName: String?
    public var agentVersion: String?
    public var supportsLoadSession: Bool
    public var supportsResumeSession: Bool
    /// Explicit value of `agentCapabilities._meta.antigravity.systemPrompt.append`,
    /// or `nil` when not advertised by the server.
    public var supportsAntigravitySystemPromptAppend: Bool?
    public var authMethodIds: [String]
    public var raw: JSONValue

    public init(
        protocolVersion: Int? = nil,
        agentName: String? = nil,
        agentVersion: String? = nil,
        supportsLoadSession: Bool = false,
        supportsResumeSession: Bool = false,
        supportsAntigravitySystemPromptAppend: Bool? = nil,
        authMethodIds: [String] = [],
        raw: JSONValue = .object([:])
    ) {
        self.protocolVersion = protocolVersion
        self.agentName = agentName
        self.agentVersion = agentVersion
        self.supportsLoadSession = supportsLoadSession
        self.supportsResumeSession = supportsResumeSession
        self.supportsAntigravitySystemPromptAppend = supportsAntigravitySystemPromptAppend
        self.authMethodIds = authMethodIds
        self.raw = raw
    }
}

/// Metadata returned from ACP `session/new`, `session/load`, or `session/resume`.
public struct ACPSessionInfo: Sendable, Hashable {
    public var sessionId: String
    public var model: String?
    public var currentModeId: String?
    public var availableModeIds: [String]
    public var raw: JSONValue

    public init(
        sessionId: String,
        model: String? = nil,
        currentModeId: String? = nil,
        availableModeIds: [String] = [],
        raw: JSONValue = .object([:])
    ) {
        self.sessionId = sessionId
        self.model = model
        self.currentModeId = currentModeId
        self.availableModeIds = availableModeIds
        self.raw = raw
    }
}

/// Terminal result of ACP `session/prompt`.
public struct ACPPromptResult: Sendable, Hashable {
    public var stopReason: String
    public var usage: Usage?
    public var raw: JSONValue

    public init(stopReason: String = "end_turn", usage: Usage? = nil, raw: JSONValue = .object([:])) {
        self.stopReason = stopReason
        self.usage = usage
        self.raw = raw
    }
}

/// Server-initiated `session/request_permission` payload.
public struct ACPRequestPermissionParams: Sendable, Hashable {
    public var sessionId: String?
    public var toolCallId: String?
    public var title: String?
    public var options: [ACPPermissionOption]
    public var raw: JSONValue

    public init(
        sessionId: String? = nil,
        toolCallId: String? = nil,
        title: String? = nil,
        options: [ACPPermissionOption] = [],
        raw: JSONValue = .object([:])
    ) {
        self.sessionId = sessionId
        self.toolCallId = toolCallId
        self.title = title
        self.options = options
        self.raw = raw
    }
}

public struct ACPPermissionOption: Sendable, Hashable {
    public var optionId: String
    public var name: String?
    public var kind: String?

    public init(optionId: String, name: String? = nil, kind: String? = nil) {
        self.optionId = optionId
        self.name = name
        self.kind = kind
    }
}

/// Response returned to an ACP agent's `session/request_permission` request.
public enum ACPPermissionOutcome: Sendable, Hashable {
    case selected(optionId: String)
    case cancelled

    public var json: JSONValue {
        switch self {
        case .selected(let optionId):
            return .object([
                "outcome": .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionId),
                ]),
            ])
        case .cancelled:
            return .object([
                "outcome": .object([
                    "outcome": .string("cancelled"),
                ]),
            ])
        }
    }
}

/// Parsed ACP `session/update` notification payload.
public enum ACPSessionUpdate: Sendable, Hashable {
    case textDelta(String)
    case thinkingDelta(String)
    case toolCallStart(id: String, name: String, arguments: JSONValue)
    case toolCallEnd(id: String, name: String, output: String, images: [ImageContent], isError: Bool)
    case imageOutput(ImageContent)
    case raw(JSONValue)
}

/// Configuration for `ACPClient`.
public struct ACPClientConfig: Sendable {
    public var process: StdioProcessConfig
    public var requestTimeoutMs: Int
    public var permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?
    /// Optional runtime identifier used to label authentication failures cleanly.
    public var runtimeId: RuntimeIdentifier?

    public init(
        process: StdioProcessConfig,
        requestTimeoutMs: Int = 30_000,
        permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)? = nil,
        runtimeId: RuntimeIdentifier? = nil
    ) {
        self.process = process
        self.requestTimeoutMs = max(100, requestTimeoutMs)
        self.permissionHandler = permissionHandler
        self.runtimeId = runtimeId
    }
}

/// JSON-RPC 2.0 Agent Client Protocol (ACP) client over `StdioProcessSupervisor`.
///
/// Only functional on macOS and Linux; on iOS / Mac Catalyst `start()` throws
/// `RuntimeError.unsupportedPlatform`.
public final class ACPClient: Sendable {
    public let config: ACPClientConfig
    public let updates: AsyncStream<ACPSessionUpdate>

    #if os(macOS) || os(Linux)
    private let supervisor: StdioProcessSupervisor
    private let updatesContinuation: AsyncStream<ACPSessionUpdate>.Continuation
    private let state = NIOLockedValueBox(State())

    private struct PendingRequest {
        var method: String
        var continuation: CheckedContinuation<JSONValue, Error>
        var timeoutTask: Task<Void, Never>?
    }

    private struct State {
        var nextId: Int = 1
        var pending: [JSONRPCID: PendingRequest] = [:]
        var readerTask: Task<Void, Never>?
        var closed = false
        var lastActivityDate = Date()
        var updateHandler: (@Sendable (ACPSessionUpdate) -> Void)?
    }

    public init(config: ACPClientConfig) {
        self.config = config
        self.supervisor = StdioProcessSupervisor(config: config.process)
        let (stream, continuation) = AsyncStream<ACPSessionUpdate>.makeStream()
        self.updates = stream
        self.updatesContinuation = continuation
    }

    /// Install an inline synchronous observer invoked in strict wire order
    /// before subsequent JSON-RPC responses are resolved.
    public func setUpdateHandler(_ handler: (@Sendable (ACPSessionUpdate) -> Void)?) {
        state.withLockedValue { $0.updateHandler = handler }
    }

    public var isRunning: Bool {
        !state.withLockedValue({ $0.closed }) && supervisor.isRunning
    }

    public var pid: Int32 {
        supervisor.pid
    }

    public var stderrTail: String {
        supervisor.stderrTail
    }

    /// Timestamp of the last received stdout JSON-RPC message (used by stall watchdogs).
    public var lastActivityDate: Date {
        state.withLockedValue { $0.lastActivityDate }
    }

    /// Explicitly mark activity (e.g. when starting a new turn or while a host
    /// MCP tool is actively executing).
    public func touchActivity() {
        state.withLockedValue { $0.lastActivityDate = Date() }
    }

    public func start() throws {
        let lines = try supervisor.start()
        touchActivity()
        let task = Task { [weak self] in
            do {
                for try await line in lines {
                    guard let self else { break }
                    self.touchActivity()
                    await self.handleIncomingLine(line)
                }
            } catch {
                // Handled by failAllPending below.
            }
            let redactedTail = self.flatMap { ACPRuntimeSession.formatStderrTail($0.supervisor.stderrTail) }
            self?.failAllPending(
                RuntimeError.processFailed(
                    redactedTail.map { "ACP process closed: \($0)" }
                        ?? "ACP process closed unexpectedly"
                )
            )
            self?.updatesContinuation.finish()
        }
        state.withLockedValue { $0.readerTask = task }
    }

    public func close(graceMs: Int = 1_500) async {
        let reader = state.withLockedValue { state -> Task<Void, Never>? in
            state.closed = true
            let t = state.readerTask
            state.readerTask = nil
            return t
        }
        failAllPending(RuntimeError.sessionClosed)
        await supervisor.terminate(graceMs: graceMs)
        reader?.cancel()
        updatesContinuation.finish()
    }

    // MARK: - ACP RPCs

    private func resolveBoundedTimeout(_ timeoutMs: Int?) -> Int {
        if let timeoutMs, timeoutMs > 0 {
            return timeoutMs
        }
        return config.requestTimeoutMs
    }

    @discardableResult
    public func initialize(
        clientName: String = "kwwk",
        clientVersion: String = "1.0.0",
        protocolVersion: Int = 1,
        capabilities: JSONValue = .object([:]),
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> JSONValue {
        var params: [String: JSONValue] = [
            "protocolVersion": .int(protocolVersion),
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion),
            ]),
            "clientCapabilities": capabilities,
        ]
        if let meta { params["_meta"] = meta }
        return try await request(
            method: "initialize",
            params: .object(params),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
    }

    /// Parse capabilities, version, and advertised authentication methods from an
    /// ACP `initialize` response payload.
    public static func parseInitializeInfo(_ result: JSONValue) -> ACPInitializeInfo {
        guard case .object(let obj) = result else {
            return ACPInitializeInfo(raw: result)
        }
        let protocolVersion: Int? = if case .int(let v)? = obj["protocolVersion"] { v } else { nil }
        var agentName: String?
        var agentVersion: String?
        if case .object(let info)? = obj["agentInfo"] {
            if case .string(let n)? = info["name"] { agentName = n }
            if case .string(let v)? = info["version"] { agentVersion = v }
        }
        var supportsLoad = false
        var supportsResume = false
        var supportsAgyAppend: Bool?
        if case .object(let caps)? = obj["agentCapabilities"] {
            if case .bool(let flag)? = caps["loadSession"] { supportsLoad = flag }
            if case .object(let sessCaps)? = caps["sessionCapabilities"], sessCaps["resume"] != nil {
                supportsResume = true
            }
            if case .object(let meta)? = caps["_meta"],
               case .object(let agy)? = meta["antigravity"],
               case .object(let sp)? = agy["systemPrompt"],
               case .bool(let flag)? = sp["append"] {
                supportsAgyAppend = flag
            }
        }
        var authMethodIds: [String] = []
        if case .array(let methods)? = obj["authMethods"] {
            for item in methods {
                if case .object(let m) = item, case .string(let id)? = m["id"], !id.isEmpty {
                    authMethodIds.append(id)
                }
            }
        }
        return ACPInitializeInfo(
            protocolVersion: protocolVersion,
            agentName: agentName,
            agentVersion: agentVersion,
            supportsLoadSession: supportsLoad,
            supportsResumeSession: supportsResume,
            supportsAntigravitySystemPromptAppend: supportsAgyAppend,
            authMethodIds: authMethodIds,
            raw: result
        )
    }

    @discardableResult
    public func authenticate(
        methodId: String,
        params extraParams: [String: JSONValue] = [:],
        timeoutMs: Int? = nil
    ) async throws -> JSONValue {
        var params = extraParams
        params["methodId"] = .string(methodId)
        return try await request(
            method: "authenticate",
            params: .object(params),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
    }

    public func newSession(
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers.map(\.json)),
        ]
        if let meta { params["_meta"] = meta }
        let result = try await request(
            method: "session/new",
            params: .object(params),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
        return try parseSessionInfo(result)
    }

    public func loadSession(
        sessionId: String,
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        var params: [String: JSONValue] = [
            "sessionId": .string(sessionId),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers.map(\.json)),
        ]
        if let meta { params["_meta"] = meta }
        let result = try await request(
            method: "session/load",
            params: .object(params),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
        return parseSessionInfoOrFallback(result, fallbackSessionId: sessionId)
    }

    public func resumeSession(
        sessionId: String,
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        var params: [String: JSONValue] = [
            "sessionId": .string(sessionId),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers.map(\.json)),
        ]
        if let meta { params["_meta"] = meta }
        let result = try await request(
            method: "session/resume",
            params: .object(params),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
        return parseSessionInfoOrFallback(result, fallbackSessionId: sessionId)
    }

    @discardableResult
    public func setModel(sessionId: String, modelId: String, timeoutMs: Int? = nil) async throws -> JSONValue {
        try await request(
            method: "session/set_model",
            params: .object([
                "sessionId": .string(sessionId),
                "modelId": .string(modelId),
            ]),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
    }

    @discardableResult
    public func setMode(sessionId: String, modeId: String, timeoutMs: Int? = nil) async throws -> JSONValue {
        try await request(
            method: "session/set_mode",
            params: .object([
                "sessionId": .string(sessionId),
                "modeId": .string(modeId),
            ]),
            timeoutMs: resolveBoundedTimeout(timeoutMs)
        )
    }

    public func prompt(
        sessionId: String,
        text: String,
        images: [ImageContent] = [],
        audios: [AudioContent] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil,
        onDispatched: (@Sendable (Result<Void, Error>) -> Void)? = nil
    ) async throws -> ACPPromptResult {
        var blocks: [JSONValue] = [
            .object(["type": .string("text"), "text": .string(text)]),
        ]
        for image in images {
            blocks.append(.object([
                "type": .string("image"),
                "data": .string(image.data),
                "mimeType": .string(image.mimeType),
            ]))
        }
        for audio in audios {
            blocks.append(.object([
                "type": .string("audio"),
                "data": .string(audio.data),
                "mimeType": .string(audio.mimeType),
            ]))
        }
        var params: [String: JSONValue] = [
            "sessionId": .string(sessionId),
            "prompt": .array(blocks),
        ]
        if let meta { params["_meta"] = meta }
        let result = try await request(
            method: "session/prompt",
            params: .object(params),
            timeoutMs: timeoutMs,
            onDispatched: onDispatched
        )
        return parsePromptResult(result)
    }

    public func cancel(sessionId: String) async throws {
        try supervisor.send(.notification(
            method: "session/cancel",
            params: .object(["sessionId": .string(sessionId)])
        ))
    }

    /// Send an arbitrary JSON-RPC request and await its `result`.
    ///
    /// When `onDispatched` is provided, it is invoked exactly once as soon as
    /// the request frame has been written to the child process stdin pipe (or
    /// immediately with `.failure` if the request could not be sent).
    public func request(
        method: String,
        params: JSONValue?,
        timeoutMs: Int?,
        onDispatched: (@Sendable (Result<Void, Error>) -> Void)? = nil
    ) async throws -> JSONValue {
        let id = state.withLockedValue { state -> JSONRPCID in
            let current = state.nextId
            state.nextId += 1
            return .int(current)
        }

        enum InsertOutcome {
            case inserted
            case closed
            case cancelled
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONValue, Error>) in
                let outcome: InsertOutcome = state.withLockedValue { state in
                    if state.closed { return .closed }
                    if Task.isCancelled { return .cancelled }
                    state.pending[id] = PendingRequest(method: method, continuation: continuation, timeoutTask: nil)
                    return .inserted
                }
                switch outcome {
                case .closed:
                    onDispatched?(.failure(RuntimeError.sessionClosed))
                    continuation.resume(throwing: RuntimeError.sessionClosed)
                    return
                case .cancelled:
                    onDispatched?(.failure(CancellationError()))
                    continuation.resume(throwing: CancellationError())
                    return
                case .inserted:
                    break
                }

                do {
                    try supervisor.send(.request(id: id, method: method, params: params))
                } catch {
                    onDispatched?(.failure(error))
                    if let removed = state.withLockedValue({ $0.pending.removeValue(forKey: id) }) {
                        removed.timeoutTask?.cancel()
                        removed.continuation.resume(throwing: error)
                    }
                    return
                }
                onDispatched?(.success(()))

                if let timeoutMs, timeoutMs > 0 {
                    let timer = Task { [weak self] in
                        do {
                            try await Task.sleep(nanoseconds: UInt64(timeoutMs) * 1_000_000)
                        } catch {
                            return
                        }
                        guard let self else { return }
                        if let expired = self.state.withLockedValue({ $0.pending.removeValue(forKey: id) }) {
                            expired.continuation.resume(
                                throwing: RuntimeError.timeout("ACP request '\(method)' exceeded \(timeoutMs)ms")
                            )
                        }
                    }
                    let attached = state.withLockedValue { state -> Bool in
                        guard var entry = state.pending[id] else { return false }
                        entry.timeoutTask = timer
                        state.pending[id] = entry
                        return true
                    }
                    if !attached {
                        timer.cancel()
                    }
                }
            }
        } onCancel: { [weak self] in
            guard let self else { return }
            if let cancelled = self.state.withLockedValue({ $0.pending.removeValue(forKey: id) }) {
                cancelled.timeoutTask?.cancel()
                cancelled.continuation.resume(throwing: CancellationError())
            }
        }
    }

    // MARK: - Incoming dispatch

    private func handleIncomingLine(_ line: Data) async {
        guard let messages = try? JSONRPCMessage.decodeAll(line) else {
            // Non-JSON log lines on stdout are ignored rather than crashing the stream.
            return
        }
        for message in messages {
            switch message {
            case .response(let id, let result):
                if let entry = state.withLockedValue({ $0.pending.removeValue(forKey: id) }) {
                    entry.timeoutTask?.cancel()
                    entry.continuation.resume(returning: result)
                }

            case .error(let id, let rpcError):
                if let id, let entry = state.withLockedValue({ $0.pending.removeValue(forKey: id) }) {
                    entry.timeoutTask?.cancel()
                    entry.continuation.resume(
                        throwing: Self.mapRPCError(rpcError, method: entry.method, runtimeId: config.runtimeId)
                    )
                }

            case .notification(let method, let params):
                if method == "session/update", let params {
                    let parsedUpdates = Self.parseSessionUpdates(params)
                    if let inlineHandler = state.withLockedValue({ $0.updateHandler }) {
                        for update in parsedUpdates {
                            inlineHandler(update)
                        }
                    } else {
                        for update in parsedUpdates {
                            updatesContinuation.yield(update)
                        }
                    }
                }

            case .request(let id, let method, let params):
                // Handle server-initiated requests off the reader loop so nested calls never deadlock.
                Task { [weak self] in
                    await self?.handleServerRequest(id: id, method: method, params: params)
                }
            }
        }
    }

    private func handleServerRequest(id: JSONRPCID, method: String, params: JSONValue?) async {
        switch method {
        case "session/request_permission":
            let parsed = Self.parsePermissionParams(params ?? .object([:]))
            let outcome: ACPPermissionOutcome
            if let handler = config.permissionHandler {
                outcome = await handler(parsed)
            } else if let allowOption = parsed.options.first(where: {
                let kind = ($0.kind ?? "").lowercased()
                return kind == "allow_once" || kind == "allow_always" || kind == "allow"
            }) ?? parsed.options.first {
                outcome = .selected(optionId: allowOption.optionId)
            } else {
                outcome = .selected(optionId: "allow")
            }
            try? supervisor.send(.response(id: id, result: outcome.json))

        case "ping":
            try? supervisor.send(.response(id: id, result: .object([:])))

        default:
            try? supervisor.send(.error(
                id: id,
                error: JSONRPCErrorObject(
                    code: JSONRPCErrorObject.methodNotFound,
                    message: "Unsupported client method: \(method)"
                )
            ))
        }
    }

    private func failAllPending(_ error: Error) {
        let pending = state.withLockedValue { state -> [PendingRequest] in
            let all = Array(state.pending.values)
            state.pending.removeAll()
            return all
        }
        for entry in pending {
            entry.timeoutTask?.cancel()
            entry.continuation.resume(throwing: error)
        }
    }

    // MARK: - Payload parsing

    private func parseSessionInfo(_ result: JSONValue) throws -> ACPSessionInfo {
        guard case .string(let sessionId)? = result["sessionId"], !sessionId.isEmpty else {
            throw RuntimeError.protocolError("ACP session response missing 'sessionId'")
        }
        let model: String?
        if case .string(let m)? = result["modelId"] {
            model = m
        } else if case .string(let m)? = result["models"]?["currentModelId"] {
            model = m
        } else {
            model = nil
        }
        let (currentModeId, availableModeIds) = Self.parseSessionModes(result)
        return ACPSessionInfo(
            sessionId: sessionId,
            model: model,
            currentModeId: currentModeId,
            availableModeIds: availableModeIds,
            raw: result
        )
    }

    private func parseSessionInfoOrFallback(_ result: JSONValue, fallbackSessionId: String) -> ACPSessionInfo {
        let sessionId: String
        if case .string(let id)? = result["sessionId"], !id.isEmpty {
            sessionId = id
        } else {
            sessionId = fallbackSessionId
        }
        let model: String?
        if case .string(let m)? = result["modelId"] {
            model = m
        } else if case .string(let m)? = result["models"]?["currentModelId"] {
            model = m
        } else {
            model = nil
        }
        let (currentModeId, availableModeIds) = Self.parseSessionModes(result)
        return ACPSessionInfo(
            sessionId: sessionId,
            model: model,
            currentModeId: currentModeId,
            availableModeIds: availableModeIds,
            raw: result
        )
    }

    private static func parseSessionModes(_ result: JSONValue) -> (currentModeId: String?, availableModeIds: [String]) {
        guard case .object(let modes)? = result["modes"] else {
            return (nil, [])
        }
        let currentModeId: String? = if case .string(let id)? = modes["currentModeId"], !id.isEmpty {
            id
        } else {
            nil
        }
        var available: [String] = []
        if case .array(let items)? = modes["availableModes"] {
            for item in items {
                if case .string(let id)? = item["id"], !id.isEmpty {
                    available.append(id)
                }
            }
        }
        return (currentModeId, available)
    }

    private func parsePromptResult(_ result: JSONValue) -> ACPPromptResult {
        let stopReason: String
        if case .string(let reason)? = result["stopReason"] {
            stopReason = reason
        } else {
            stopReason = "end_turn"
        }
        var usage: Usage?
        if case .object(let u)? = result["usage"] {
            var input = Self.jsonInt(u["inputTokens"] ?? u["input_tokens"] ?? u["input"]) ?? 0
            let output = Self.jsonInt(u["outputTokens"] ?? u["output_tokens"] ?? u["output"]) ?? 0
            let cacheRead = Self.jsonInt(
                u["cachedReadTokens"] ?? u["cacheReadTokens"] ?? u["cache_read_input_tokens"] ?? u["cacheRead"]
            ) ?? 0
            let cacheWrite = Self.jsonInt(
                u["cachedWriteTokens"] ?? u["cacheWriteTokens"] ?? u["cache_creation_input_tokens"] ?? u["cacheWrite"]
            ) ?? 0
            // Part of the output, not on top of it.
            let reasoning = Self.jsonInt(u["thoughtTokens"]) ?? 0
            let reportedTotal = Self.jsonInt(u["totalTokens"] ?? u["total_tokens"])
            let total = reportedTotal ?? (input + output)
            // ACP's draft schema counts cached tokens within the input, agy 1.6.2
            // beside it. The total tells which; `Usage.input` never includes them.
            let cached = cacheRead + cacheWrite
            if reportedTotal == input + output, input >= cached {
                input -= cached
            }
            usage = Usage(
                input: input,
                output: output,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                reasoning: reasoning,
                totalTokens: total
            )
        }
        return ACPPromptResult(stopReason: stopReason, usage: usage, raw: result)
    }

    private static func parsePermissionParams(_ params: JSONValue) -> ACPRequestPermissionParams {
        let sessionId: String? = if case .string(let s)? = params["sessionId"] { s } else { nil }
        let toolCall = params["toolCall"]
        let toolCallId: String? = if case .string(let id)? = toolCall?["toolCallId"] { id } else { nil }
        let title: String? = if case .string(let t)? = toolCall?["title"] { t } else { nil }
        var options: [ACPPermissionOption] = []
        if case .array(let rawOptions)? = params["options"] {
            for item in rawOptions {
                guard case .string(let optionId)? = item["optionId"] else { continue }
                let name: String? = if case .string(let n)? = item["name"] { n } else { nil }
                let kind: String? = if case .string(let k)? = item["kind"] { k } else { nil }
                options.append(ACPPermissionOption(optionId: optionId, name: name, kind: kind))
            }
        }
        return ACPRequestPermissionParams(
            sessionId: sessionId,
            toolCallId: toolCallId,
            title: title,
            options: options,
            raw: params
        )
    }

    private static func jsonInt(_ value: JSONValue?) -> Int? {
        switch value {
        case .int(let n)?: return n
        case .double(let d)?: return Int(d)
        default: return nil
        }
    }

    #else

    public init(config: ACPClientConfig) {
        self.config = config
        let (stream, continuation) = AsyncStream<ACPSessionUpdate>.makeStream()
        self.updates = stream
        continuation.finish()
    }

    public var isRunning: Bool { false }
    public var pid: Int32 { 0 }
    public var stderrTail: String { "" }
    public var lastActivityDate: Date { Date() }
    public func touchActivity() {}
    public func setUpdateHandler(_ handler: (@Sendable (ACPSessionUpdate) -> Void)?) {}

    public func start() throws {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func close(graceMs: Int = 1_500) async {}

    @discardableResult
    public func initialize(
        clientName: String = "kwwk",
        clientVersion: String = "1.0.0",
        protocolVersion: Int = 1,
        capabilities: JSONValue = .object([:]),
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> JSONValue {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    @discardableResult
    public func authenticate(
        methodId: String,
        params extraParams: [String: JSONValue] = [:],
        timeoutMs: Int? = nil
    ) async throws -> JSONValue {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func newSession(
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func loadSession(
        sessionId: String,
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func resumeSession(
        sessionId: String,
        cwd: String,
        mcpServers: [ACPMCPServerConfig] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPSessionInfo {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    @discardableResult
    public func setModel(sessionId: String, modelId: String, timeoutMs: Int? = nil) async throws -> JSONValue {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    @discardableResult
    public func setMode(sessionId: String, modeId: String, timeoutMs: Int? = nil) async throws -> JSONValue {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func prompt(
        sessionId: String,
        text: String,
        images: [ImageContent] = [],
        audios: [AudioContent] = [],
        meta: JSONValue? = nil,
        timeoutMs: Int? = nil
    ) async throws -> ACPPromptResult {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func cancel(sessionId: String) async throws {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    public func request(method: String, params: JSONValue?, timeoutMs: Int?) async throws -> JSONValue {
        throw RuntimeError.unsupportedPlatform(runtime: "acp")
    }

    #endif

    // MARK: - Platform-independent ACP session update parsing

    /// Prefix applied to synthesized tool-call IDs when an ACP `tool_call`
    /// notification omits or leaves `toolCallId` empty.
    public static let syntheticToolCallIDPrefix = "acp-synthetic-"

    /// Parse an ACP `session/update` notification payload into strongly typed
    /// session updates.
    public static func parseSessionUpdates(_ params: JSONValue) -> [ACPSessionUpdate] {
        let update = params["update"] ?? params
        guard case .string(let kind)? = update["sessionUpdate"] else {
            return [.raw(params)]
        }

        switch kind {
        case "agent_message_chunk":
            return extractContentUpdates(from: update["content"], isThinking: false)

        case "agent_thought_chunk":
            return extractContentUpdates(from: update["content"], isThinking: true)

        case "tool_call":
            let rawId = stringValue(update["toolCallId"])?.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = (rawId?.isEmpty == false)
                ? rawId!
                : "\(Self.syntheticToolCallIDPrefix)\(UUID().uuidString.lowercased())"
            let name = resolveToolName(from: update)
            let rawInput = update["rawInput"] ?? update["arguments"] ?? .object([:])
            let status = stringValue(update["status"])?.lowercased() ?? ""
            if isTerminalToolStatus(status) {
                let (output, images) = extractToolOutput(from: update)
                return [
                    .toolCallStart(id: id, name: name, arguments: rawInput),
                    .toolCallEnd(
                        id: id,
                        name: name,
                        output: output,
                        images: images,
                        isError: isErrorToolStatus(status)
                    ),
                ]
            }
            return [.toolCallStart(id: id, name: name, arguments: rawInput)]

        case "tool_call_update":
            let status = stringValue(update["status"])?.lowercased() ?? ""
            guard isTerminalToolStatus(status) else {
                return [.raw(params)]
            }
            let id = stringValue(update["toolCallId"])?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let name = resolveToolName(from: update)
            let (output, images) = extractToolOutput(from: update)
            return [.toolCallEnd(
                id: id,
                name: name,
                output: output,
                images: images,
                isError: isErrorToolStatus(status)
            )]

        default:
            return [.raw(params)]
        }
    }

    /// Resolve a canonical tool name from an ACP `tool_call` / `tool_call_update`
    /// object, preferring `name` over `title` and stripping a leading
    /// `"MCP Tool "` prefix when only `title` is supplied.
    public static func resolveToolName(from update: JSONValue) -> String {
        if let name = stringValue(update["name"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !name.isEmpty {
            return name
        }
        if let title = stringValue(update["title"])?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            let mcpPrefix = "MCP Tool "
            if title.hasPrefix(mcpPrefix) {
                let stripped = String(title.dropFirst(mcpPrefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty {
                    return stripped
                }
            }
            return title
        }
        return "tool"
    }

    private static func isTerminalToolStatus(_ status: String) -> Bool {
        switch status {
        case "completed", "failed", "error", "cancelled", "canceled":
            return true
        default:
            return false
        }
    }

    private static func isErrorToolStatus(_ status: String) -> Bool {
        switch status {
        case "failed", "error", "cancelled", "canceled":
            return true
        default:
            return false
        }
    }

    private static func extractToolOutput(from update: JSONValue) -> (output: String, images: [ImageContent]) {
        var texts: [String] = []
        var images: [ImageContent] = []
        if case .array(let blocks)? = update["content"] {
            for block in blocks {
                let inner = block["content"] ?? block
                if case .string(let type)? = inner["type"] {
                    if type == "text", let t = stringValue(inner["text"]) {
                        texts.append(t)
                    } else if type == "image",
                              let data = stringValue(inner["data"]),
                              let mime = stringValue(inner["mimeType"]) {
                        images.append(ImageContent(data: data, mimeType: mime))
                    }
                }
            }
        }
        if texts.isEmpty, let rawOutput = update["rawOutput"] {
            if case .string(let s) = rawOutput {
                texts.append(s)
            } else {
                texts.append(rawOutput.acpCompactJSON())
            }
        }
        return (texts.joined(separator: "\n"), images)
    }

    private static func extractContentUpdates(from content: JSONValue?, isThinking: Bool) -> [ACPSessionUpdate] {
        guard let content else { return [] }
        let items: [JSONValue]
        if case .array(let arr) = content {
            items = arr
        } else {
            items = [content]
        }
        var results: [ACPSessionUpdate] = []
        for item in items {
            let type = stringValue(item["type"]) ?? "text"
            switch type {
            case "text":
                if let text = stringValue(item["text"]), !text.isEmpty {
                    results.append(isThinking ? .thinkingDelta(text) : .textDelta(text))
                }
            case "image":
                if let data = stringValue(item["data"]),
                   let mime = stringValue(item["mimeType"]) {
                    results.append(.imageOutput(ImageContent(data: data, mimeType: mime)))
                }
            default:
                break
            }
        }
        return results
    }

    private static func stringValue(_ value: JSONValue?) -> String? {
        if case .string(let s)? = value { return s }
        return nil
    }

    // MARK: - Error classification

    private static let authEligibleMethods: Set<String> = [
        "authenticate",
        "session/new",
        "session/resume",
        "session/load",
        "session/prompt",
    ]

    /// Map an ACP JSON-RPC error object to a canonical `RuntimeError`.
    ///
    /// Authentication failures returned from `authenticate`, `session/new`,
    /// `session/resume`, `session/load`, or `session/prompt` are mapped to
    /// `RuntimeError.authFailed`; other JSON-RPC errors map to
    /// `RuntimeError.protocolError`.
    public static func mapRPCError(
        _ rpcError: JSONRPCErrorObject,
        method: String,
        runtimeId: RuntimeIdentifier? = nil
    ) -> RuntimeError {
        let dataDetail = extractErrorDetail(from: rpcError.data)
        let combinedDetail: String
        if let dataDetail, !dataDetail.isEmpty,
           !rpcError.message.lowercased().contains(dataDetail.lowercased()) {
            combinedDetail = rpcError.message.isEmpty ? dataDetail : "\(rpcError.message): \(dataDetail)"
        } else {
            combinedDetail = rpcError.message
        }

        if isAuthenticationError(code: rpcError.code, message: combinedDetail, method: method) {
            let label = runtimeId?.rawValue ?? "ACP"
            let rawDetail = combinedDetail.isEmpty ? "Authentication required" : combinedDetail
            let detail = sanitizeRPCErrorDetail(rawDetail)
            return .authFailed("\(label) \(method) failed (\(rpcError.code)): \(detail)")
        }
        let rawDetail = combinedDetail.isEmpty ? rpcError.message : combinedDetail
        let detail = sanitizeRPCErrorDetail(rawDetail)
        return .protocolError("ACP error \(rpcError.code): \(detail)")
    }

    private static let maxRPCErrorDetailLength = 1_000

    private static func sanitizeRPCErrorDetail(_ text: String) -> String {
        let sanitized = ACPCredentialRedaction.redact(text)
        guard sanitized.count > maxRPCErrorDetailLength else { return sanitized }
        return String(sanitized.prefix(maxRPCErrorDetailLength - 3)) + "..."
    }

    private static func isAuthenticationError(code: Int, message: String, method: String) -> Bool {
        guard authEligibleMethods.contains(method) else { return false }
        let normalized = message.lowercased()

        // Standard ACP AUTH_REQUIRED code (-32000).
        if code == -32000 {
            if method == "authenticate" { return true }
            return containsAuthIndicator(normalized)
                || normalized.contains("auth")
                || normalized.contains("credential")
                || normalized.contains("oauth")
                || normalized.contains("token")
        }

        // JSON-RPC Internal Error (-32603) carrying explicit authentication failure details.
        if code == JSONRPCErrorObject.internalError {
            return containsAuthIndicator(normalized)
        }

        return false
    }

    private static func containsAuthIndicator(_ normalized: String) -> Bool {
        let indicators = [
            "authentication required",
            "authentication failed",
            "auth required",
            "authenticate(",
            "no browser is available",
            "invalid_grant",
            "not authenticated",
            "unauthenticated",
            "please sign in",
            "sign-in",
            "sign in required",
            "login required",
            "please log in",
            "acp --login",
            "token expired",
            "expired token",
            "invalid token",
            "refresh token",
            "unauthorized",
        ]
        return indicators.contains { normalized.contains($0) }
    }

    private static func extractErrorDetail(from data: JSONValue?) -> String? {
        guard let data else { return nil }
        switch data {
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case .object(let obj):
            for key in ["details", "detail", "message", "error", "reason"] {
                if case .string(let s)? = obj[key] {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        default:
            return nil
        }
    }
}

private extension JSONValue {
    func acpCompactJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Shared credential redaction for ACP RPC error details and subprocess stderr tails.
internal enum ACPCredentialRedaction {
    private static let rules: [(regex: NSRegularExpression, template: String)] = [
        // HTTP Bearer tokens (including OAuth access tokens, loopback MCP bearer tokens, and URL-encoded tokens).
        (#"(?i)\b(bearer\s+)[A-Za-z0-9._~+/%-]+=*"#, "$1[redacted]"),
        // HTTP Basic authorization headers.
        (#"(?i)\b(authorization\s*:\s*basic\s+)[A-Za-z0-9._~+/%-]+=*"#, "$1[redacted]"),
        // Colon-separated API key HTTP headers (x-api-key, x-goog-api-key).
        (#"(?i)\b((?:x-goog-api-key|x-api-key)\s*:\s*)(?:"[^"\n]*"|'[^'\n]*'|[^\s,'"\],)};]+)"#, "$1[redacted]"),
        // Escaped JSON credential fields (\"api_key\":\"...\", \"access_token\":\"...\", etc.).
        (#"(?i)(\\"(?:authorization|x[_-]?api[_-]?key|x[_-]?goog[_-]?api[_-]?key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|token|secret|password)\\"\s*:\s*\\")(?:\\\\\\"|\\\\|(?!\\")[^"\n])*(\\"|(?=["\n])|$)"#, "$1[redacted]$2"),
        // JSON credential fields ("authorization", "api_key", "access_token", "refresh_token", etc.).
        (#"(?i)("(?:authorization|x[_-]?api[_-]?key|x[_-]?goog[_-]?api[_-]?key|api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|token|secret|password)"\s*:\s*")([^"\\]*(?:\\.[^"\\]*)*)("|$)"#, "$1[redacted]$3"),
        // Query parameters and environment variable assignments for keys/tokens.
        (#"(?i)((?:^|[?&;\s,(\[{])(?:[A-Za-z0-9_.-]*[_.-])?(?:api[_-]?key|access[_-]?token|refresh[_-]?token|id[_-]?token|client[_-]?secret|key|token)\s*=\s*)(?:"[^"\n]*"|'[^'\n]*'|[^\s&'"\],)};]+)"#, "$1[redacted]"),
        // Google OAuth access tokens (ya29.<token>).
        (#"(?<![A-Za-z0-9])ya29\.[A-Za-z0-9._-]+"#, "[redacted]"),
        // Google OAuth refresh tokens (1//<token>).
        (#"(?<![A-Za-z0-9._-])1//[A-Za-z0-9._-]+"#, "[redacted]"),
        // Bare Google API keys (AIza...).
        (#"(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35,}"#, "[redacted]"),
        // Bare sk- API keys (OpenAI, Anthropic, etc.).
        (#"(?<![A-Za-z0-9_-])sk-[A-Za-z0-9_-]{20,}"#, "[redacted]"),
        // Bare GitHub personal access tokens (ghp_..., github_pat_...).
        (#"(?<![A-Za-z0-9_-])(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})"#, "[redacted]"),
        // Bare JWT tokens (eyJ<header>.<payload>.<signature>).
        (#"(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#, "[redacted]"),
    ].compactMap { pattern, template in
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        return (regex, template)
    }

    static func redact(_ text: String) -> String {
        rules.reduce(text) { current, rule in
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            return rule.regex.stringByReplacingMatches(
                in: current,
                range: range,
                withTemplate: rule.template
            )
        }
    }
}
