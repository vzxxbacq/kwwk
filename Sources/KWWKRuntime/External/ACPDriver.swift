import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers

/// Strategy used by `ACPRuntimeSession.steer(_:)` when a prompt turn is
/// already in flight.
public enum ACPSteerStrategy: Sendable, Equatable {
    /// Legacy destructive takeover: sends `session/cancel` to abort the active
    /// turn, waits for it to settle, and then sends the queued steer prompt.
    case cancelThenPrompt

    /// Non-destructive concurrent prompt steer (supported by `agy acp`):
    /// sends a concurrent `session/prompt` directly on the live session
    /// without `session/cancel`. The server supersedes the earlier prompt RPC
    /// cleanly while keeping running foreground/background tasks and subagents
    /// alive.
    case concurrentPrompt
}

/// Configuration for `ACPDriver`.
public struct ACPDriverConfig: Sendable {
    public var runtimeId: RuntimeIdentifier
    public var command: String
    public var args: [String]
    public var envRemovals: Set<String>
    public var capabilities: RuntimeCapabilities
    public var requestTimeoutMs: Int
    /// Maximum duration (in milliseconds) allowed for each connect-phase RPC
    /// (`initialize`, `authenticate`, `session/new`, `session/resume`, `session/load`).
    public var connectTimeoutMs: Int
    /// Default stream inactivity watchdog (`ACP_STALL_MS`), in milliseconds.
    public var defaultStallTimeoutMs: Int
    /// Maximum bounded automatic process reopen attempts after a stall.
    public var maxStallRecoveries: Int
    /// Strategy used when `steer(_:)` is called during an active prompt turn.
    public var steerStrategy: ACPSteerStrategy
    /// Whether to filter out built-in coding/task/subagent tools before exposing
    /// host tools on the loopback MCP server.
    public var filterBuiltinCodingTools: Bool
    /// Name of the host MCP server entry passed to ACP `session/new` / `session/load`.
    public var mcpServerName: String
    public var permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)?
    /// Client capabilities advertised during ACP `initialize`. Explicitly
    /// disables client `fs.writeTextFile` and `terminal` by default so ACP
    /// agents preserve native diff editing instead of downgrading to whole-file
    /// client writes.
    public var clientCapabilities: JSONValue
    /// Optional ACP `authenticate` method ID invoked eagerly when advertised in
    /// the server's `initialize.authMethods`.
    public var authMethodId: String?
    /// Optional builder producing ACP `_meta` for `session/new` / `session/resume` / `session/load`.
    public var sessionMetaBuilder: (@Sendable (RuntimeSessionConfig, ACPInitializeInfo) -> JSONValue?)?

    public static let defaultClientCapabilities: JSONValue = .object([
        "fs": .object([
            "readTextFile": .bool(false),
            "writeTextFile": .bool(false),
        ]),
        "terminal": .bool(false),
    ])

    public init(
        runtimeId: RuntimeIdentifier,
        command: String,
        args: [String] = [],
        envRemovals: Set<String> = [],
        capabilities: RuntimeCapabilities = RuntimeCapabilities(
            supportsInTurnSteer: true,
            supportsNativeModelSwitch: true,
            supportsLoadSession: true,
            supportsImages: true,
            supportsUsageQuery: false,
            supportsAuth: false
        ),
        requestTimeoutMs: Int = 30_000,
        connectTimeoutMs: Int? = nil,
        defaultStallTimeoutMs: Int = ACPDriverConfig.resolveDefaultStallMs(),
        maxStallRecoveries: Int = 1,
        steerStrategy: ACPSteerStrategy = .cancelThenPrompt,
        filterBuiltinCodingTools: Bool = true,
        mcpServerName: String = "host",
        permissionHandler: (@Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome)? = nil,
        clientCapabilities: JSONValue = ACPDriverConfig.defaultClientCapabilities,
        authMethodId: String? = nil,
        sessionMetaBuilder: (@Sendable (RuntimeSessionConfig, ACPInitializeInfo) -> JSONValue?)? = nil
    ) {
        self.runtimeId = runtimeId
        self.command = command
        self.args = args
        self.envRemovals = envRemovals
        self.capabilities = capabilities
        self.requestTimeoutMs = max(100, requestTimeoutMs)
        self.connectTimeoutMs = max(100, connectTimeoutMs ?? self.requestTimeoutMs)
        self.defaultStallTimeoutMs = max(100, defaultStallTimeoutMs)
        self.maxStallRecoveries = max(0, maxStallRecoveries)
        self.steerStrategy = steerStrategy
        self.filterBuiltinCodingTools = filterBuiltinCodingTools
        self.mcpServerName = mcpServerName
        self.permissionHandler = permissionHandler
        self.clientCapabilities = clientCapabilities
        self.authMethodId = authMethodId
        self.sessionMetaBuilder = sessionMetaBuilder
    }

    public static func resolveDefaultStallMs(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int {
        if let raw = environment["ACP_STALL_MS"], let parsed = Int(raw), parsed > 0 {
            return parsed
        }
        return 300_000
    }
}

/// Generic Agent Client Protocol (ACP) `RuntimeDriver` supporting:
/// - Loopback MCP host tool bridging (`MCPLoopbackServer`)
/// - Mid-turn `steer(_:)` via `promptTakeover` (`session/cancel` + queued takeover)
/// - `ACP_STALL_MS` inactivity watchdog with bounded auto-reopen recovery
/// - Plain-text `end_turn` failure classification via `RuntimeNoticeFailureClassifier`
public final class ACPDriver: RuntimeDriver {
    public let driverConfig: ACPDriverConfig

    public var id: RuntimeIdentifier { driverConfig.runtimeId }
    public var capabilities: RuntimeCapabilities { driverConfig.capabilities }

    public init(config: ACPDriverConfig) {
        self.driverConfig = config
    }

    public func isAvailable() async -> Bool {
        #if os(macOS) || os(Linux)
        StdioProcessSupervisor.findExecutable(driverConfig.command) != nil
        #else
        false
        #endif
    }

    public func openSession(_ config: RuntimeSessionConfig) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let session = ACPRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: config,
            resumeSessionId: nil
        )
        try await session.connect()
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }

    public func resumeSession(_ resume: RuntimeResumeConfig) async throws -> any RuntimeSession {
        #if os(macOS) || os(Linux)
        let session = ACPRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: resume.config,
            resumeSessionId: resume.runtimeSessionId
        )
        try await session.connect(resumeExisting: true)
        return session
        #else
        throw RuntimeError.unsupportedPlatform(runtime: id.rawValue)
        #endif
    }
}

#if os(macOS) || os(Linux)

/// Active ACP `RuntimeSession` managing the child `ACPClient`, loopback MCP
/// server, `promptTakeover` steering, `ACP_STALL_MS` watchdog, and optional
/// external idle hooks (such as Antigravity's Stop hook).
public final class ACPRuntimeSession: RuntimeSession {
    public let runtimeId: RuntimeIdentifier
    public let loopbackServer: MCPLoopbackServer

    private let driverConfig: ACPDriverConfig
    private let sessionConfig: RuntimeSessionConfig
    private let eventHub = RuntimeEventHub()
    private let state: NIOLockedValueBox<State>
    private let onBeforeConnect: (@Sendable (MCPLoopbackServer) async throws -> [String: String])?
    private let onCleanup: (@Sendable () async -> Void)?
    private let stopHookGraceSeconds: TimeInterval

    private enum StopHookSignal: Sendable {
        case none
        case busy
        case idle
    }

    private struct InFlightConcurrentPrompt: Sendable {
        let turnId: UInt64
        let text: String
        let task: Task<ACPPromptResult, Error>
    }

    private struct State {
        var client: ACPClient?
        var activePromptClient: ACPClient?
        var updatesTask: Task<Void, Never>?
        var acpSessionId: String
        var currentModel: String
        var hasConnected = false
        var closed = false
        var activeLoop = false
        var promptInFlight = false
        var turnSequence: UInt64 = 0
        var inFlightTurnId: UInt64?
        var cancelledTurnId: UInt64?
        var activeToolCallIDs: Set<String> = []
        var completedToolCallIDs: Set<String> = []
        var turnHadToolCalls = false
        var stopHookEnabled = false
        var stopHookIdle: Bool?
        var stopHookSignal: StopHookSignal = .idle
        var lastTurnEndedAt: Date?
        var takeoverQueue: [String] = []
        var concurrentPrompts: [InFlightConcurrentPrompt] = []
        var accumulatedAssistantText = ""
        var extraEnv: [String: String] = [:]
        var pendingContextHandoff: String?
        var lastStderrTail: String?
    }

    public init(
        driverConfig: ACPDriverConfig,
        sessionConfig: RuntimeSessionConfig,
        resumeSessionId: String?,
        extraRegisteredTools: [MCPRegisteredTool] = [],
        stopHookEnabled: Bool = false,
        stopHookGraceSeconds: TimeInterval = 2.0,
        onBeforeConnect: (@Sendable (MCPLoopbackServer) async throws -> [String: String])? = nil,
        onCleanup: (@Sendable () async -> Void)? = nil
    ) {
        self.runtimeId = driverConfig.runtimeId
        self.driverConfig = driverConfig
        self.sessionConfig = sessionConfig
        self.stopHookGraceSeconds = max(0, stopHookGraceSeconds)
        self.onBeforeConnect = onBeforeConnect
        self.onCleanup = onCleanup

        let server = MCPLoopbackServer(
            serverInfo: MCPServerInfo(name: "kwwk-runtime-\(driverConfig.runtimeId.rawValue)", version: "1.0.0"),
            budgetConfig: sessionConfig.mcpBudget,
            interceptor: sessionConfig.toolCallInterceptor
        )
        let bridgedTools = driverConfig.filterBuiltinCodingTools
            ? RuntimeToolBridge.filterForExternalRuntime(sessionConfig.tools)
            : sessionConfig.tools
        RuntimeToolBridge.registerTools(
            bridgedTools,
            policies: sessionConfig.toolPolicies,
            extraRegisteredTools: extraRegisteredTools,
            on: server
        )
        self.loopbackServer = server

        self.state = NIOLockedValueBox(State(
            acpSessionId: resumeSessionId ?? sessionConfig.sessionId,
            currentModel: sessionConfig.model,
            stopHookEnabled: stopHookEnabled,
            stopHookIdle: stopHookEnabled ? true : nil,
            pendingContextHandoff: resumeSessionId == nil ? sessionConfig.initialContextHandoff : nil
        ))

        server.setActivityHandler { [weak self] in
            self?.recordMCPToolActivity()
        }
    }

    deinit {
        eventHub.finish()
    }

    public var events: AsyncThrowingStream<RuntimeEvent, Error> {
        eventHub.makeStream()
    }

    @discardableResult
    public func subscribe(_ handler: @escaping RuntimeEventListener) -> Unsubscribe {
        eventHub.subscribe(handler)
    }

    public func drainEvents() async {
        await eventHub.drainEvents()
    }

    public var runtimeSessionId: String {
        get async { state.withLockedValue { $0.acpSessionId } }
    }

    public var currentModel: String {
        get async { state.withLockedValue { $0.currentModel } }
    }

    /// Last trimmed stderr tail captured from the ACP child process on stall or exit.
    public var lastStderrTail: String? {
        state.withLockedValue { $0.lastStderrTail }
    }

    /// Record an external Stop-hook notification (used by `AgyDriver`).
    public func markStopHookIdle(_ isIdle: Bool) {
        state.withLockedValue { state in
            state.stopHookEnabled = true
            state.stopHookIdle = isIdle
            state.stopHookSignal = isIdle ? .idle : .busy
        }
    }

    /// Start the loopback MCP server and launch + initialize the ACP subprocess.
    /// Cleans up the loopback server and any session hook artifacts if startup fails.
    public func connect(resumeExisting: Bool = false) async throws {
        _ = try await loopbackServer.start()
        do {
            if let onBeforeConnect {
                let env = try await onBeforeConnect(loopbackServer)
                state.withLockedValue { $0.extraEnv = env }
            }
            try await spawnAndOpenACP(preferResume: resumeExisting)
            try state.withLockedValue { state in
                if state.closed { throw RuntimeError.sessionClosed }
                state.hasConnected = true
            }
        } catch {
            await loopbackServer.stop()
            if let onCleanup {
                await onCleanup()
            }
            throw error
        }
    }

    private func spawnAndOpenACP(preferResume: Bool) async throws {
        let extraEnv = state.withLockedValue { $0.extraEnv }
        var combinedEnv = sessionConfig.environment
        for removed in driverConfig.envRemovals {
            combinedEnv.removeValue(forKey: removed)
        }
        for (k, v) in extraEnv { combinedEnv[k] = v }

        let clientConfig = ACPClientConfig(
            process: StdioProcessConfig(
                command: driverConfig.command,
                args: driverConfig.args + sessionConfig.extraArgs,
                cwd: sessionConfig.cwd,
                environment: combinedEnv,
                envRemovals: driverConfig.envRemovals
            ),
            requestTimeoutMs: driverConfig.requestTimeoutMs,
            permissionHandler: driverConfig.permissionHandler,
            runtimeId: driverConfig.runtimeId
        )
        let client = ACPClient(config: clientConfig)
        try client.start()

        do {
            let connectTimeoutMs = driverConfig.connectTimeoutMs
            let initRaw = try await client.initialize(
                capabilities: driverConfig.clientCapabilities,
                timeoutMs: connectTimeoutMs
            )
            let initInfo = ACPClient.parseInitializeInfo(initRaw)
            if let authMethodId = driverConfig.authMethodId,
               initInfo.authMethodIds.contains(authMethodId) {
                _ = try await client.authenticate(
                    methodId: authMethodId,
                    timeoutMs: connectTimeoutMs
                )
            }
            let mcpServers: [ACPMCPServerConfig]
            if let mcpURL = loopbackServer.url {
                mcpServers = [
                    ACPMCPServerConfig(
                        name: driverConfig.mcpServerName,
                        url: mcpURL.absoluteString,
                        headers: loopbackServer.mcpConfigHeaders
                    ),
                ]
            } else {
                mcpServers = []
            }

            let meta = driverConfig.sessionMetaBuilder?(sessionConfig, initInfo)
            let existingId = state.withLockedValue { $0.acpSessionId }
            let sessionInfo: ACPSessionInfo
            var resumedExistingSession = false
            if preferResume {
                // Prefer `session/resume` over `session/load` so the agent resumes
                // without replaying full historical `session/update` notifications.
                // Only fall back on non-auth protocol errors so auth failures and
                // connect timeouts fail fast instead of burning multiple timeouts.
                var resolved: ACPSessionInfo?
                do {
                    resolved = try await client.resumeSession(
                        sessionId: existingId,
                        cwd: sessionConfig.cwd,
                        mcpServers: mcpServers,
                        meta: meta,
                        timeoutMs: connectTimeoutMs
                    )
                    resumedExistingSession = true
                } catch RuntimeError.protocolError {
                    // Fall through to `session/load`.
                }
                if resolved == nil {
                    do {
                        resolved = try await client.loadSession(
                            sessionId: existingId,
                            cwd: sessionConfig.cwd,
                            mcpServers: mcpServers,
                            meta: meta,
                            timeoutMs: connectTimeoutMs
                        )
                        resumedExistingSession = true
                    } catch RuntimeError.protocolError {
                        // Fall through to `session/new`.
                    }
                }
                if let resolved {
                    sessionInfo = resolved
                } else {
                    sessionInfo = try await client.newSession(
                        cwd: sessionConfig.cwd,
                        mcpServers: mcpServers,
                        meta: meta,
                        timeoutMs: connectTimeoutMs
                    )
                }
            } else {
                sessionInfo = try await client.newSession(
                    cwd: sessionConfig.cwd,
                    mcpServers: mcpServers,
                    meta: meta,
                    timeoutMs: connectTimeoutMs
                )
            }

            let desiredModel = state.withLockedValue { $0.currentModel }
            if !desiredModel.isEmpty, sessionInfo.model != desiredModel {
                _ = try await client.setModel(
                    sessionId: sessionInfo.sessionId,
                    modelId: desiredModel,
                    timeoutMs: connectTimeoutMs
                )
            }

            client.setUpdateHandler { [weak self] update in
                self?.handleACPUpdate(update)
            }

            let installed = state.withLockedValue { state -> Bool in
                if state.closed { return false }
                state.client = client
                state.updatesTask = nil
                state.acpSessionId = sessionInfo.sessionId
                if let reportedModel = sessionInfo.model, desiredModel.isEmpty {
                    state.currentModel = reportedModel
                }
                if resumedExistingSession {
                    state.pendingContextHandoff = nil
                } else if preferResume, state.pendingContextHandoff == nil {
                    state.pendingContextHandoff = sessionConfig.initialContextHandoff
                }
                return true
            }
            if !installed {
                await client.close()
                throw RuntimeError.sessionClosed
            }
        } catch {
            await client.close()
            throw error
        }
    }

    public func sendPrompt(_ text: String, options: RuntimePromptOptions = RuntimePromptOptions()) async throws {
        try state.withLockedValue { state in
            if state.closed { throw RuntimeError.sessionClosed }
            if state.activeLoop {
                throw RuntimeError.invalidState("A prompt turn is already active; use steer(_:) to interject")
            }
            state.activeLoop = true
        }
        try await executePromptLoop(initialText: text, options: options)
    }

    public func steer(_ text: String) async throws {
        enum SteerAction {
            case startLoop
            case cancelInFlight(client: ACPClient, sessionId: String, turnId: UInt64)
            case concurrentPrompt(client: ACPClient, sessionId: String)
            case queuedOnly
        }

        let action: SteerAction = try state.withLockedValue { state in
            if state.closed { throw RuntimeError.sessionClosed }
            if state.activeLoop {
                switch driverConfig.steerStrategy {
                case .concurrentPrompt:
                    if let client = state.activePromptClient,
                       client.isRunning,
                       state.promptInFlight {
                        return .concurrentPrompt(client: client, sessionId: state.acpSessionId)
                    }
                    state.takeoverQueue.append(text)
                    return .queuedOnly

                case .cancelThenPrompt:
                    state.takeoverQueue.append(text)
                    if let client = state.client,
                       let turnId = state.inFlightTurnId,
                       state.cancelledTurnId != turnId {
                        state.cancelledTurnId = turnId
                        return .cancelInFlight(client: client, sessionId: state.acpSessionId, turnId: turnId)
                    }
                    return .queuedOnly
                }
            }
            state.activeLoop = true
            return .startLoop
        }

        switch action {
        case .startLoop:
            try await executePromptLoop(initialText: text, options: RuntimePromptOptions())
        case .cancelInFlight(let client, let sessionId, let turnId):
            // Only cancel if that exact turn is still in flight; never cancel a
            // newly started takeover turn.
            let stillActive = state.withLockedValue { $0.inFlightTurnId == turnId }
            if stillActive {
                try? await client.cancel(sessionId: sessionId)
            }
        case .concurrentPrompt(let client, let sessionId):
            try await dispatchConcurrentSteer(client: client, sessionId: sessionId, text: text)
        case .queuedOnly:
            break
        }
    }

    private func dispatchConcurrentSteer(
        client: ACPClient,
        sessionId: String,
        text: String
    ) async throws {
        if let onTurnStart = sessionConfig.onTurnStart {
            await onTurnStart()
        }

        enum DispatchDecision {
            case dispatched(
                turnId: UInt64,
                dispatchBox: NIOLockedValueBox<(result: Result<Void, Error>?, continuation: CheckedContinuation<Void, Error>?)>
            )
            case queuedOnly
            case startFreshLoop
        }

        let decision: DispatchDecision = try state.withLockedValue { state in
            if state.closed { throw RuntimeError.sessionClosed }
            if state.activeLoop,
               state.promptInFlight,
               state.activePromptClient === client,
               client.isRunning
            {
                state.turnSequence &+= 1
                let newTurnId = state.turnSequence
                state.inFlightTurnId = newTurnId
                if state.stopHookEnabled {
                    state.stopHookIdle = false
                    state.stopHookSignal = .none
                    state.lastTurnEndedAt = nil
                }
                let promptText = RuntimeContextHandoff.prependInlineHandoff(state.pendingContextHandoff, to: text)
                let dispatchBox = NIOLockedValueBox<(result: Result<Void, Error>?, continuation: CheckedContinuation<Void, Error>?)>((nil, nil))
                let promptTask = Task<ACPPromptResult, Error> {
                    try await client.prompt(
                        sessionId: sessionId,
                        text: promptText,
                        images: [],
                        meta: nil,
                        timeoutMs: nil,
                        onDispatched: { result in
                            let cont = dispatchBox.withLockedValue { box -> CheckedContinuation<Void, Error>? in
                                if let c = box.continuation {
                                    box.continuation = nil
                                    return c
                                }
                                box.result = result
                                return nil
                            }
                            cont?.resume(with: result)
                        }
                    )
                }
                state.concurrentPrompts.append(InFlightConcurrentPrompt(
                    turnId: newTurnId,
                    text: text,
                    task: promptTask
                ))
                return .dispatched(turnId: newTurnId, dispatchBox: dispatchBox)
            }
            if state.activeLoop {
                state.takeoverQueue.append(text)
                return .queuedOnly
            }
            state.activeLoop = true
            return .startFreshLoop
        }

        switch decision {
        case .dispatched(let newTurnId, let dispatchBox):
            client.touchActivity()
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let ready = dispatchBox.withLockedValue { box -> Result<Void, Error>? in
                        if let r = box.result {
                            box.result = nil
                            return r
                        }
                        box.continuation = continuation
                        return nil
                    }
                    if let ready {
                        continuation.resume(with: ready)
                    }
                }
            } catch {
                let removed = state.withLockedValue { state -> InFlightConcurrentPrompt? in
                    guard let idx = state.concurrentPrompts.firstIndex(where: { $0.turnId == newTurnId }) else {
                        return nil
                    }
                    return state.concurrentPrompts.remove(at: idx)
                }
                removed?.task.cancel()
                throw error
            }
        case .queuedOnly:
            break
        case .startFreshLoop:
            try await executePromptLoop(
                initialText: text,
                options: RuntimePromptOptions(),
                skipInitialOnTurnStart: true
            )
        }
    }

    public func setModel(_ model: String) async throws {
        let (closed, hasConnected, client, sessionId) = state.withLockedValue {
            ($0.closed, $0.hasConnected, $0.client, $0.acpSessionId)
        }
        guard !closed else { throw RuntimeError.sessionClosed }
        guard hasConnected else { throw RuntimeError.notConnected }
        if let client, client.isRunning {
            _ = try await client.setModel(sessionId: sessionId, modelId: model)
        }
        state.withLockedValue { $0.currentModel = model }
    }

    public func abort() async {
        let (client, sessionId) = state.withLockedValue { state -> (ACPClient?, String) in
            state.activeToolCallIDs.removeAll()
            state.completedToolCallIDs.removeAll()
            if state.stopHookEnabled {
                state.stopHookIdle = true
                state.stopHookSignal = .idle
                state.lastTurnEndedAt = Date()
            }
            return (state.client, state.acpSessionId)
        }
        if let client {
            try? await client.cancel(sessionId: sessionId)
        }
    }

    public func close() async {
        let (client, updatesTask, pendingConcurrent) = state.withLockedValue {
            state -> (ACPClient?, Task<Void, Never>?, [InFlightConcurrentPrompt]) in
            state.closed = true
            state.activeLoop = false
            state.promptInFlight = false
            state.activePromptClient = nil
            state.inFlightTurnId = nil
            state.cancelledTurnId = nil
            state.activeToolCallIDs.removeAll()
            state.completedToolCallIDs.removeAll()
            if state.stopHookEnabled {
                state.stopHookIdle = true
                state.stopHookSignal = .idle
                state.lastTurnEndedAt = Date()
            }
            state.takeoverQueue.removeAll()
            let concurrent = state.concurrentPrompts
            state.concurrentPrompts.removeAll()
            let c = state.client
            let u = state.updatesTask
            state.client = nil
            state.updatesTask = nil
            return (c, u, concurrent)
        }
        for item in pendingConcurrent {
            item.task.cancel()
        }
        updatesTask?.cancel()
        await client?.close()
        await loopbackServer.stop()
        if let onCleanup {
            await onCleanup()
        }
        eventHub.finish()
    }

    public func idleCheck() async -> RuntimeIdleState {
        let graceSeconds = stopHookGraceSeconds
        return state.withLockedValue { state in
            let activeToolCount = state.activeToolCallIDs.count
            let hookAllowsIdle: Bool
            if !state.stopHookEnabled {
                hookAllowsIdle = true
            } else {
                switch state.stopHookSignal {
                case .idle:
                    hookAllowsIdle = true
                case .busy:
                    hookAllowsIdle = false
                case .none:
                    if !state.activeLoop
                        && !state.promptInFlight
                        && activeToolCount == 0
                        && state.takeoverQueue.isEmpty
                        && state.concurrentPrompts.isEmpty,
                       let endedAt = state.lastTurnEndedAt,
                       Date().timeIntervalSince(endedAt) >= graceSeconds
                    {
                        state.stopHookIdle = true
                        state.stopHookSignal = .idle
                        hookAllowsIdle = true
                    } else {
                        hookAllowsIdle = false
                    }
                }
            }
            let isIdle = !state.activeLoop
                && !state.promptInFlight
                && activeToolCount == 0
                && state.takeoverQueue.isEmpty
                && state.concurrentPrompts.isEmpty
                && hookAllowsIdle
            return RuntimeIdleState(
                isIdle: isIdle,
                isStreaming: state.promptInFlight || state.activeLoop,
                pendingToolCalls: activeToolCount,
                stopHookIdle: state.stopHookEnabled ? state.stopHookIdle : nil,
                detail: (!hookAllowsIdle ? "awaiting_stop_hook" : nil)
            )
        }
    }

    // MARK: - Prompt loop, takeover & stall recovery

    private func executePromptLoop(
        initialText: String,
        options: RuntimePromptOptions,
        skipInitialOnTurnStart: Bool = false
    ) async throws {
        var nextText: String? = initialText
        var nextOptions = options
        var skipFirstHook = skipInitialOnTurnStart

        do {
            while let promptText = nextText {
                nextText = nil
                try await runSingleTurnWithStallRecovery(
                    text: promptText,
                    options: nextOptions,
                    skipInitialOnTurnStart: skipFirstHook
                )
                skipFirstHook = false
                nextOptions = RuntimePromptOptions()

                // Atomically drain queued takeover steers or release `activeLoop`
                // so a concurrent `steer(_:)` can never fall between them.
                nextText = state.withLockedValue { state -> String? in
                    if state.closed || state.takeoverQueue.isEmpty {
                        state.activeLoop = false
                        return nil
                    }
                    let items = state.takeoverQueue
                    state.takeoverQueue.removeAll()
                    return items.joined(separator: "\n\n")
                }
            }
        } catch {
            let leftover = state.withLockedValue { state -> [InFlightConcurrentPrompt] in
                state.activeLoop = false
                state.promptInFlight = false
                state.activePromptClient = nil
                state.inFlightTurnId = nil
                state.activeToolCallIDs.removeAll()
                state.completedToolCallIDs.removeAll()
                let items = state.concurrentPrompts
                state.concurrentPrompts.removeAll()
                if state.stopHookEnabled {
                    state.stopHookIdle = true
                    state.stopHookSignal = .idle
                    state.lastTurnEndedAt = Date()
                }
                return items
            }
            for item in leftover {
                item.task.cancel()
            }
            throw error
        }
    }

    private func runSingleTurnWithStallRecovery(
        text: String,
        options: RuntimePromptOptions,
        skipInitialOnTurnStart: Bool = false
    ) async throws {
        let stallTimeoutMs = sessionConfig.stallTimeoutMs ?? driverConfig.defaultStallTimeoutMs
        var recoveriesRemaining = driverConfig.maxStallRecoveries
        var currentText = text
        var currentOptions = options
        var skipHookThisAttempt = skipInitialOnTurnStart

        while true {
            // Invoke host turn-start hook at the beginning of EVERY turn attempt
            // (initial turn, takeover turn, and stall-recovery retry).
            if !skipHookThisAttempt, let onTurnStart = sessionConfig.onTurnStart {
                await onTurnStart()
            }
            skipHookThisAttempt = false

            let existingClient: ACPClient? = try state.withLockedValue { state in
                if state.closed { throw RuntimeError.sessionClosed }
                if !state.hasConnected { throw RuntimeError.notConnected }
                return state.client
            }
            let client: ACPClient
            if let existingClient, existingClient.isRunning {
                client = existingClient
            } else {
                if let deadClient = existingClient {
                    let oldUpdates = state.withLockedValue { state -> Task<Void, Never>? in
                        let t = state.updatesTask
                        state.updatesTask = nil
                        if state.client === deadClient {
                            state.client = nil
                        }
                        state.activeToolCallIDs.removeAll()
                        state.completedToolCallIDs.removeAll()
                        return t
                    }
                    oldUpdates?.cancel()
                    await deadClient.close(graceMs: 300)
                }
                try await spawnAndOpenACP(preferResume: true)
                client = try state.withLockedValue { state in
                    if state.closed { throw RuntimeError.sessionClosed }
                    guard let respawned = state.client else {
                        throw RuntimeError.notConnected
                    }
                    return respawned
                }
            }

            let (sessionId, turnId): (String, UInt64) = state.withLockedValue { state in
                state.turnSequence &+= 1
                let tid = state.turnSequence
                state.inFlightTurnId = tid
                state.promptInFlight = true
                state.activePromptClient = client
                state.activeToolCallIDs.removeAll()
                state.completedToolCallIDs.removeAll()
                state.turnHadToolCalls = false
                state.accumulatedAssistantText = ""
                if state.stopHookEnabled {
                    state.stopHookIdle = false
                    state.stopHookSignal = .none
                    state.lastTurnEndedAt = nil
                }
                return (state.acpSessionId, tid)
            }
            await eventHub.emit(.turnStart)
            client.touchActivity()

            let turnGate = NIOLockedValueBox<(completed: Bool, stalled: Bool)>((false, false))
            let watchdog = Task { [weak self] in
                let pollNs: UInt64 = min(50_000_000, UInt64(max(10, stallTimeoutMs / 4)) * 1_000_000)
                let thresholdSeconds = Double(stallTimeoutMs) / 1000.0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: pollNs)
                    if Task.isCancelled { break }
                    guard let self else { break }
                    if turnGate.withLockedValue({ $0.completed }) { break }
                    let hasActiveACP = self.state.withLockedValue { !$0.activeToolCallIDs.isEmpty }
                    let hasActiveMCP = self.loopbackServer.activeToolCallCount > 0
                    if hasActiveACP || hasActiveMCP {
                        client.touchActivity()
                        continue
                    }
                    if Date().timeIntervalSince(client.lastActivityDate) >= thresholdSeconds {
                        let shouldClose = turnGate.withLockedValue { gate -> Bool in
                            guard !gate.completed else { return false }
                            gate.completed = true
                            gate.stalled = true
                            return true
                        }
                        if shouldClose {
                            await client.close(graceMs: 300)
                        }
                        break
                    }
                }
            }

            var activeTurnId = turnId
            let initialPendingHandoff = state.withLockedValue { $0.pendingContextHandoff }
            let initialPromptText = RuntimeContextHandoff.prependInlineHandoff(initialPendingHandoff, to: currentText)
            let initialOptions = currentOptions
            var activePromptTask = Task<ACPPromptResult, Error> {
                try await client.prompt(
                    sessionId: sessionId,
                    text: initialPromptText,
                    images: initialOptions.images,
                    meta: initialOptions.metadata.isEmpty ? nil : .object(initialOptions.metadata),
                    timeoutMs: initialOptions.timeoutMs
                )
            }
            var accumulatedUsage: Usage?

            defer {
                turnGate.withLockedValue { $0.completed = true }
                watchdog.cancel()
                activePromptTask.cancel()
                let leftover = state.withLockedValue { state -> [InFlightConcurrentPrompt] in
                    state.promptInFlight = false
                    state.activePromptClient = nil
                    if state.inFlightTurnId == activeTurnId {
                        state.inFlightTurnId = nil
                    }
                    state.activeToolCallIDs.removeAll()
                    state.completedToolCallIDs.removeAll()
                    state.lastTurnEndedAt = Date()
                    let items = state.concurrentPrompts
                    state.concurrentPrompts.removeAll()
                    return items
                }
                for item in leftover {
                    item.task.cancel()
                }
            }

            do {
                while true {
                    let result: ACPPromptResult
                    do {
                        result = try await activePromptTask.value
                    } catch {
                        let wasStalled = turnGate.withLockedValue { $0.stalled }
                        if !wasStalled, client.isRunning {
                            let nextConcurrent = state.withLockedValue { state -> InFlightConcurrentPrompt? in
                                guard !state.closed, !state.concurrentPrompts.isEmpty else { return nil }
                                return state.concurrentPrompts.removeFirst()
                            }
                            if let nextConcurrent {
                                activeTurnId = nextConcurrent.turnId
                                currentText = nextConcurrent.text
                                currentOptions = RuntimePromptOptions()
                                activePromptTask = nextConcurrent.task
                                client.touchActivity()
                                continue
                            }
                        }
                        throw error
                    }

                    state.withLockedValue { $0.pendingContextHandoff = nil }
                    accumulatedUsage = Self.mergeUsage(accumulatedUsage, result.usage)

                    // Atomically adopt the next in-flight concurrent steer RPC
                    // (preserving active background tool calls and avoiding a
                    // premature `.turnEnd`) or finish this turn's prompt slot.
                    let nextConcurrent = state.withLockedValue { state -> InFlightConcurrentPrompt? in
                        if !state.closed, !state.concurrentPrompts.isEmpty {
                            return state.concurrentPrompts.removeFirst()
                        }
                        state.promptInFlight = false
                        state.activePromptClient = nil
                        if state.inFlightTurnId == activeTurnId {
                            state.inFlightTurnId = nil
                        }
                        return nil
                    }
                    if let nextConcurrent {
                        activeTurnId = nextConcurrent.turnId
                        currentText = nextConcurrent.text
                        currentOptions = RuntimePromptOptions()
                        activePromptTask = nextConcurrent.task
                        client.touchActivity()
                        continue
                    }

                    turnGate.withLockedValue { $0.completed = true }
                    watchdog.cancel()

                    let finalText = state.withLockedValue { $0.accumulatedAssistantText }
                    let noticeFailure = RuntimeNoticeFailureClassifier.classify(finalText)
                    if let noticeFailure {
                        await eventHub.emit(.noticeFailure(noticeFailure))
                    }
                    let reachedMaxTurns = Self.isMaxTurnsStopReason(result.stopReason)
                    let stopReason = Self.mapStopReason(result.stopReason, hasFailure: noticeFailure != nil)
                    if stopReason == .aborted || stopReason == .error {
                        state.withLockedValue { state in
                            if state.stopHookEnabled, state.stopHookSignal == .none {
                                state.stopHookIdle = true
                                state.stopHookSignal = .idle
                            }
                        }
                    }
                    let model = state.withLockedValue { $0.currentModel }
                    await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
                        stopReason: stopReason,
                        usage: accumulatedUsage,
                        model: model,
                        finalText: finalText.isEmpty ? nil : finalText,
                        failure: noticeFailure,
                        reachedMaxTurns: reachedMaxTurns
                    )))
                    await eventHub.drainEvents()
                    return
                }
            } catch {
                let wasStalled = turnGate.withLockedValue { gate -> Bool in
                    gate.completed = true
                    return gate.stalled
                }

                if wasStalled {
                    // Let the watchdog's `client.close(graceMs: 300)` finish tearing
                    // down the child cleanly before reading `stderrTail` or respawning.
                    await watchdog.value
                    let stderrTail = Self.formatStderrTail(client.stderrTail)
                    let (hadToolCalls, isClosed, oldUpdates, droppedConcurrent) = state.withLockedValue {
                        state -> (Bool, Bool, Task<Void, Never>?, [InFlightConcurrentPrompt]) in
                        let hadTools = state.turnHadToolCalls
                        let closed = state.closed
                        let t = state.updatesTask
                        state.updatesTask = nil
                        if state.client === client {
                            state.client = nil
                        }
                        state.activePromptClient = nil
                        state.activeToolCallIDs.removeAll()
                        state.completedToolCallIDs.removeAll()
                        let concurrent = state.concurrentPrompts
                        state.concurrentPrompts.removeAll()
                        state.lastStderrTail = stderrTail
                        return (hadTools, closed, t, concurrent)
                    }
                    oldUpdates?.cancel()
                    for item in droppedConcurrent {
                        item.task.cancel()
                    }
                    if let latestConcurrent = droppedConcurrent.last {
                        currentText = latestConcurrent.text
                        currentOptions = RuntimePromptOptions()
                    }

                    let stderrDetail = stderrTail.map { " (stderr: \($0))" } ?? ""
                    if !hadToolCalls && recoveriesRemaining > 0 && !isClosed {
                        recoveriesRemaining -= 1
                        await eventHub.emit(.error("ACP stream stalled after \(stallTimeoutMs)ms; reopening session\(stderrDetail)"))
                        try await spawnAndOpenACP(preferResume: true)
                        continue
                    }
                    if hadToolCalls {
                        await eventHub.emit(.error("ACP stream stalled after \(stallTimeoutMs)ms after tool execution; skipping automatic replay\(stderrDetail)"))
                    } else {
                        await eventHub.emit(.error("ACP stream stalled after \(stallTimeoutMs)ms\(stderrDetail)"))
                    }
                    await eventHub.drainEvents()
                    throw RuntimeError.stalled(timeoutMs: stallTimeoutMs)
                }

                watchdog.cancel()

                // If steering triggered `session/cancel` for this turn and the agent
                // returned a cancel error, treat it as a clean abort so `executePromptLoop`
                // proceeds to the queued takeover prompt.
                let wasCancelledForTakeover = state.withLockedValue { state in
                    state.cancelledTurnId == activeTurnId || !state.takeoverQueue.isEmpty
                }
                if wasCancelledForTakeover {
                    let finalText = state.withLockedValue { $0.accumulatedAssistantText }
                    let model = state.withLockedValue { $0.currentModel }
                    await eventHub.emit(.turnEnd(RuntimeTurnEndInfo(
                        stopReason: .aborted,
                        model: model,
                        finalText: finalText.isEmpty ? nil : finalText
                    )))
                    await eventHub.drainEvents()
                    return
                }

                if !client.isRunning {
                    let stderrTail = Self.formatStderrTail(client.stderrTail)
                    let oldUpdates = state.withLockedValue { state -> Task<Void, Never>? in
                        let t = state.updatesTask
                        state.updatesTask = nil
                        if state.client === client {
                            state.client = nil
                        }
                        if let stderrTail {
                            state.lastStderrTail = stderrTail
                        }
                        return t
                    }
                    oldUpdates?.cancel()
                }

                await eventHub.emit(.error(error.localizedDescription))
                await eventHub.drainEvents()
                throw error
            }
        }
    }

    private func recordMCPToolActivity() {
        let hasActiveMCPTool = loopbackServer.activeToolCallCount > 0
        let client = state.withLockedValue { state -> ACPClient? in
            if state.promptInFlight && hasActiveMCPTool {
                state.turnHadToolCalls = true
            }
            return state.client
        }
        client?.touchActivity()
    }

    private static let stderrRedactionRules: [(regex: NSRegularExpression, template: String)] = [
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

    /// Redact common credential patterns from a raw stderr diagnostic string and
    /// return its bounded trailing suffix. Redaction runs BEFORE truncation so
    /// slicing at `maxChars` can never strip a secret's prefix and expose raw
    /// token bytes.
    public static func formatStderrTail(_ raw: String, maxChars: Int = 1_000) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let redacted = Self.stderrRedactionRules.reduce(trimmed) { current, rule in
            let range = NSRange(current.startIndex..<current.endIndex, in: current)
            return rule.regex.stringByReplacingMatches(
                in: current,
                range: range,
                withTemplate: rule.template
            )
        }
        guard maxChars > 0 else { return "…" }
        if redacted.count <= maxChars {
            return redacted
        }
        return "…" + String(redacted.suffix(maxChars))
    }

    private func handleACPUpdate(_ update: ACPSessionUpdate) {
        switch update {
        case .textDelta(let delta):
            state.withLockedValue { $0.accumulatedAssistantText += delta }
            eventHub.enqueue(.textDelta(delta))

        case .thinkingDelta(let delta):
            eventHub.enqueue(.thinkingDelta(delta))

        case .toolCallStart(let id, let name, let args):
            state.withLockedValue { state in
                state.turnHadToolCalls = true
                if !id.isEmpty,
                   !id.hasPrefix(ACPClient.syntheticToolCallIDPrefix),
                   !state.completedToolCallIDs.contains(id) {
                    state.activeToolCallIDs.insert(id)
                }
            }
            eventHub.enqueue(.toolCallStart(id: id, name: name, arguments: args))

        case .toolCallEnd(let id, let name, let output, let images, let isError):
            state.withLockedValue { state in
                state.turnHadToolCalls = true
                if !id.isEmpty,
                   !id.hasPrefix(ACPClient.syntheticToolCallIDPrefix) {
                    state.activeToolCallIDs.remove(id)
                    state.completedToolCallIDs.insert(id)
                }
            }
            var blocks: [ToolResultBlock] = []
            if !output.isEmpty {
                blocks.append(.text(TextContent(text: output)))
            }
            for image in images {
                blocks.append(.image(image))
                eventHub.enqueue(.imageOutput(image))
            }
            eventHub.enqueue(.toolCallEnd(id: id, name: name, result: blocks, isError: isError))

        case .imageOutput(let image):
            eventHub.enqueue(.imageOutput(image))

        case .raw:
            break
        }
    }

    private static func mergeUsage(_ lhs: Usage?, _ rhs: Usage?) -> Usage? {
        switch (lhs, rhs) {
        case (nil, nil):
            return nil
        case (let a?, nil):
            return a
        case (nil, let b?):
            return b
        case (let a?, let b?):
            return Usage(
                input: a.input + b.input,
                output: a.output + b.output,
                cacheRead: a.cacheRead + b.cacheRead,
                cacheWrite: a.cacheWrite + b.cacheWrite,
                cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h,
                reasoning: a.reasoning + b.reasoning,
                totalTokens: a.totalTokens + b.totalTokens,
                cost: Cost(
                    input: a.cost.input + b.cost.input,
                    output: a.cost.output + b.cost.output,
                    cacheRead: a.cost.cacheRead + b.cost.cacheRead,
                    cacheWrite: a.cost.cacheWrite + b.cost.cacheWrite,
                    total: a.cost.total + b.cost.total,
                    billed: b.cost.billed ?? a.cost.billed
                ),
                speed: b.speed ?? a.speed
            )
        }
    }

    private static func isMaxTurnsStopReason(_ raw: String) -> Bool {
        switch raw.lowercased() {
        case "max_turns", "max_turn_requests": return true
        default: return false
        }
    }

    private static func mapStopReason(_ raw: String, hasFailure: Bool) -> StopReason {
        if hasFailure { return .error }
        switch raw.lowercased() {
        case "end_turn", "stop": return .stop
        case "max_tokens", "length": return .length
        case "cancelled", "canceled", "aborted": return .aborted
        case "refusal", "error", "max_turns", "max_turn_requests": return .error
        default: return .stop
        }
    }
}

#endif
