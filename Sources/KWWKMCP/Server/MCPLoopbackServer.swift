import Crypto
import Foundation
import KWWKAgent
import KWWKAI
import NIO
import NIOConcurrencyHelpers
import NIOHTTP1

/// Handler invoked when a loopback MCP client calls a registered tool.
public typealias MCPServerToolHandler = @Sendable (_ arguments: JSONValue) async throws -> MCPCallToolResult

/// Middleware hook invoked around every loopback MCP tool call (both direct
/// `tools/call` invocations and calls proxied through `host_tool`).
///
/// The interceptor always runs **inside** the target tool's execution lane
/// (`MCPToolExecutionGuard.withLane`), so queued calls on a `.serial(laneKey:)`
/// lane run the interceptor only after waking from the FIFO queue and immediately
/// observe state updated by earlier calls in the same lane.
public typealias MCPToolCallInterceptor = @Sendable (
    _ toolName: String,
    _ arguments: JSONValue,
    _ next: @Sendable () async throws -> MCPCallToolResult
) async throws -> MCPCallToolResult

/// Neutral tool registration for `MCPLoopbackServer`.
public struct MCPRegisteredTool: Sendable {
    public var descriptor: MCPTool
    public var priority: Int
    public var pinDirect: Bool
    public var lane: MCPToolExecutionLane
    public var handler: MCPServerToolHandler

    public init(
        descriptor: MCPTool,
        priority: Int = 0,
        pinDirect: Bool = false,
        lane: MCPToolExecutionLane = .concurrent,
        handler: @escaping MCPServerToolHandler
    ) {
        self.descriptor = descriptor
        self.priority = priority
        self.pinDirect = pinDirect
        self.lane = lane
        self.handler = handler
    }
}

/// Minimal HTTP request snapshot handed to auxiliary loopback route handlers.
public struct MCPLoopbackHTTPRequest: Sendable, Hashable {
    public var method: String
    public var path: String
    public var query: String?
    public var headers: [String: String]
    public var body: Data

    public init(
        method: String,
        path: String,
        query: String? = nil,
        headers: [String: String] = [:],
        body: Data = Data()
    ) {
        self.method = method
        self.path = path
        self.query = query
        self.headers = headers
        self.body = body
    }
}

/// Minimal HTTP response returned by auxiliary loopback route handlers.
public struct MCPLoopbackHTTPResponse: Sendable, Hashable {
    public var status: Int
    public var contentType: String
    public var body: Data
    public var headers: [String: String]

    public init(
        status: Int = 200,
        contentType: String = "application/json",
        body: Data = Data("{\"ok\":true}".utf8),
        headers: [String: String] = [:]
    ) {
        self.status = status
        self.contentType = contentType
        self.body = body
        self.headers = headers
    }

    public static func json(_ value: JSONValue, status: Int = 200) -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return Self(status: status, contentType: "application/json", body: data)
    }
}

/// Callback handler for an authenticated auxiliary HTTP route on `MCPLoopbackServer`.
public typealias MCPLoopbackRouteHandler = @Sendable (MCPLoopbackHTTPRequest) async -> MCPLoopbackHTTPResponse

/// Embedded Streamable HTTP MCP loopback server bound to `127.0.0.1`.
///
/// Backed by SwiftNIO (`NIO` + `NIOHTTP1`) so the exact same implementation
/// runs on macOS, iOS, Mac Catalyst, and Linux (including static musl).
///
/// Features:
/// - Cryptographically random 32-byte bearer token verified with constant-time
///   comparison on every request (`Authorization: Bearer <token>`).
/// - MCP Streamable HTTP JSON-RPC 2.0 on `POST /mcp` (`initialize`,
///   `notifications/initialized`, `ping`, `tools/list`, `tools/call`) plus
///   standard `GET /mcp` and `DELETE /mcp` handling.
/// - Automatic budget fitting via `MCPToolBudgetFitter` (`host_tool` and
///   `tool_search` meta-tools when the tool set exceeds the configured limits).
/// - Serial execution lanes via `MCPToolExecutionGuard` and generic
///   in-lane `MCPToolCallInterceptor` middleware.
/// - Authenticated auxiliary HTTP routes (e.g. for external CLI Stop hooks).
public final class MCPLoopbackServer: Sendable {
    /// Maximum accepted HTTP request body size (16 MiB).
    public static let maxRequestBodyBytes = 16 * 1024 * 1024
    /// Default MCP protocol version advertised when a client omits one.
    public static let defaultProtocolVersion = "2025-03-26"

    public let serverInfo: MCPServerInfo
    public let bearerToken: String
    public let budgetConfig: MCPToolBudgetConfig?
    public let executionGuard: MCPToolExecutionGuard

    private let requestedPort: Int
    private let group: MultiThreadedEventLoopGroup
    private let state: NIOLockedValueBox<State>

    private struct State {
        var channel: Channel?
        var boundPort: Int?
        var startTask: Task<Int, Error>?
        var closed = false
        var tools: [MCPRegisteredTool] = []
        var toolsByName: [String: MCPRegisteredTool] = [:]
        var fitResult: MCPToolBudgetFitResult = MCPToolBudgetFitResult(
            exposedTools: [],
            overflowTools: [],
            totalRawBytes: 0,
            totalWrappedBytes: 0,
            usedOverflowMetaTools: false
        )
        var auxiliaryRoutes: [String: MCPLoopbackRouteHandler] = [:]
        var activeSessions: Set<String> = []
        var interceptor: MCPToolCallInterceptor?
        var onActivity: (@Sendable () -> Void)?
        var activeToolCalls: Int = 0
    }

    public init(
        port: Int = 0,
        serverInfo: MCPServerInfo = MCPServerInfo(name: "kwwk-mcp-loopback", version: "1.0.0"),
        bearerToken: String? = nil,
        budgetConfig: MCPToolBudgetConfig? = MCPToolBudgetConfig(),
        executionGuard: MCPToolExecutionGuard = MCPToolExecutionGuard(),
        interceptor: MCPToolCallInterceptor? = nil,
        tools: [MCPRegisteredTool] = [],
        onActivity: (@Sendable () -> Void)? = nil
    ) {
        self.requestedPort = port
        self.serverInfo = serverInfo
        self.bearerToken = bearerToken ?? Self.generateBearerToken()
        self.budgetConfig = budgetConfig
        self.executionGuard = executionGuard
        self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        var initialState = State()
        initialState.interceptor = interceptor
        initialState.onActivity = onActivity
        self.state = NIOLockedValueBox(initialState)
        if !tools.isEmpty {
            setTools(tools)
        }
    }

    deinit {
        let shouldShutdown = state.withLockedValue { state -> Bool in
            if state.closed { return false }
            state.closed = true
            return true
        }
        if shouldShutdown {
            group.shutdownGracefully { _ in }
        }
    }

    // MARK: - Connection details

    /// Bound loopback port, or `nil` before `start()` completes.
    public var port: Int? {
        state.withLockedValue { $0.boundPort }
    }

    /// Base loopback URL (`http://127.0.0.1:<port>`), or `nil` before `start()`.
    public var baseURL: URL? {
        guard let port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)")
    }

    /// MCP Streamable HTTP endpoint URL (`http://127.0.0.1:<port>/mcp`).
    public var url: URL? {
        guard let port else { return nil }
        return URL(string: "http://127.0.0.1:\(port)/mcp")
    }

    /// HTTP headers required by MCP clients connecting to this loopback server.
    public var mcpConfigHeaders: [String: String] {
        ["Authorization": "Bearer \(bearerToken)"]
    }

    /// Current budget fit snapshot (exposed vs overflow tools and byte totals).
    public var currentFitResult: MCPToolBudgetFitResult {
        state.withLockedValue { $0.fitResult }
    }

    /// Number of host tool invocations currently executing (or waiting in a
    /// serial execution lane) on this loopback server.
    public var activeToolCallCount: Int {
        state.withLockedValue { $0.activeToolCalls }
    }

    // MARK: - Lifecycle

    /// Bind `127.0.0.1` and begin serving MCP requests. Idempotent and safe
    /// under concurrent callers.
    @discardableResult
    public func start() async throws -> Int {
        enum StartAction {
            case alreadyBound(Int)
            case closed
            case join(Task<Int, Error>)
            case startNew(Task<Int, Error>)
        }

        let action: StartAction = state.withLockedValue { state in
            if let existingPort = state.boundPort {
                return .alreadyBound(existingPort)
            }
            if state.closed {
                return .closed
            }
            if let inFlight = state.startTask {
                return .join(inFlight)
            }
            let task = Task<Int, Error> { [self] in
                try await self.performBind()
            }
            state.startTask = task
            return .startNew(task)
        }

        switch action {
        case .alreadyBound(let port):
            return port
        case .closed:
            throw MCPError.connectionClosed(details: "loopback server is already stopped")
        case .join(let task):
            return try await task.value
        case .startNew(let task):
            do {
                let port = try await task.value
                state.withLockedValue { $0.startTask = nil }
                return port
            } catch {
                state.withLockedValue { $0.startTask = nil }
                throw error
            }
        }
    }

    private func performBind() async throws -> Int {
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.backlog, value: 64)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelInitializer { [weak self] child in
                let server = self
                return child.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMap {
                    child.pipeline.addHandler(LoopbackHTTPHandler(server: server))
                }
            }
            .childChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)

        let channel = try await bootstrap.bind(host: "127.0.0.1", port: requestedPort).get()
        guard let boundPort = channel.localAddress?.port else {
            try? await channel.close().get()
            throw MCPError.protocolError("loopback server failed to determine bound port")
        }
        let wasClosed = state.withLockedValue { state -> Bool in
            if state.closed { return true }
            state.channel = channel
            state.boundPort = boundPort
            return false
        }
        if wasClosed {
            try? await channel.close().get()
            throw MCPError.connectionClosed(details: "loopback server stopped during startup")
        }
        return boundPort
    }

    /// Stop accepting connections and shut down the underlying NIO event loop.
    public func stop() async {
        let (channel, startTask, shouldShutdown) = state.withLockedValue { state -> (Channel?, Task<Int, Error>?, Bool) in
            let ch = state.channel
            let st = state.startTask
            state.channel = nil
            state.boundPort = nil
            state.startTask = nil
            let shutdown = !state.closed
            state.closed = true
            return (ch, st, shutdown)
        }
        startTask?.cancel()
        if let channel {
            try? await channel.close().get()
        }
        if shouldShutdown {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                group.shutdownGracefully { _ in
                    continuation.resume()
                }
            }
        }
    }

    // MARK: - Tool & route registration

    /// Replace all registered tools and recompute budget fitting atomically.
    public func setTools(_ tools: [MCPRegisteredTool]) {
        state.withLockedValue { state in
            applyToolsLocked(tools, to: &state)
        }
    }

    /// Register or replace a single tool and recompute budget fitting atomically.
    public func registerTool(_ tool: MCPRegisteredTool) {
        state.withLockedValue { state in
            var next = state.tools.filter { $0.descriptor.name != tool.descriptor.name }
            next.append(tool)
            applyToolsLocked(next, to: &state)
        }
    }

    /// Remove a tool by exact name and recompute budget fitting atomically.
    public func removeTool(named name: String) {
        state.withLockedValue { state in
            let next = state.tools.filter { $0.descriptor.name != name }
            applyToolsLocked(next, to: &state)
        }
    }

    private func applyToolsLocked(_ tools: [MCPRegisteredTool], to state: inout State) {
        let fitResult = computeFit(for: tools)
        state.tools = tools
        state.toolsByName = Dictionary(tools.map { ($0.descriptor.name, $0) }, uniquingKeysWith: { _, latest in latest })
        state.fitResult = fitResult
    }

    /// Register an authenticated auxiliary HTTP route (for example `/hooks/stop`).
    ///
    /// Every auxiliary route still enforces strict bearer token verification.
    public func registerRoute(path: String, handler: @escaping MCPLoopbackRouteHandler) {
        let normalized = path.hasPrefix("/") ? path : "/" + path
        state.withLockedValue { state in
            state.auxiliaryRoutes[normalized] = handler
        }
    }

    /// Remove a previously registered auxiliary HTTP route.
    public func removeRoute(path: String) {
        let normalized = path.hasPrefix("/") ? path : "/" + path
        _ = state.withLockedValue { state in
            state.auxiliaryRoutes.removeValue(forKey: normalized)
        }
    }

    /// Install or clear the generic middleware interceptor invoked inside the
    /// target tool's execution lane for every `tools/call` (direct or proxied
    /// through `host_tool`).
    public func setInterceptor(_ interceptor: MCPToolCallInterceptor?) {
        state.withLockedValue { $0.interceptor = interceptor }
    }

    /// Install or clear an activity callback invoked whenever a host MCP tool
    /// invocation starts or completes (e.g. to refresh an external driver's
    /// inactivity watchdog).
    public func setActivityHandler(_ handler: (@Sendable () -> Void)?) {
        state.withLockedValue { $0.onActivity = handler }
    }

    private func notifyActivity() {
        let handler = state.withLockedValue { $0.onActivity }
        handler?()
    }

    // MARK: - Auth & security helpers

    /// Generate a cryptographically random 32-byte (64 hex character) token.
    public static func generateBearerToken() -> String {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { bytes in
            bytes.map { String(format: "%02x", $0) }.joined()
        }
    }

    /// Constant-time string comparison over UTF-8 bytes.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let maxLen = max(a.count, b.count)
        for index in 0..<maxLen {
            let lhsByte: UInt8 = index < a.count ? a[index] : 0
            let rhsByte: UInt8 = index < b.count ? b[index] : 0
            diff |= (lhsByte ^ rhsByte)
        }
        return diff == 0
    }

    fileprivate func isAuthorized(authorizationHeader: String?) -> Bool {
        guard let header = authorizationHeader else { return false }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.count > 7 else { return false }
        let prefix = trimmed.prefix(7)
        guard prefix.lowercased() == "bearer " else { return false }
        let token = String(trimmed.dropFirst(7)).trimmingCharacters(in: .whitespaces)
        return Self.constantTimeEquals(token, bearerToken)
    }

    // MARK: - HTTP dispatch

    fileprivate func handleHTTPRequest(_ request: MCPLoopbackHTTPRequest) async -> MCPLoopbackHTTPResponse {
        let authHeader = request.headers.first(where: { $0.key.lowercased() == "authorization" })?.value
        guard isAuthorized(authorizationHeader: authHeader) else {
            return MCPLoopbackHTTPResponse(
                status: 401,
                contentType: "application/json",
                body: Data(#"{"error":"unauthorized"}"#.utf8),
                headers: ["WWW-Authenticate": "Bearer"]
            )
        }

        if request.path == "/mcp" {
            return await handleMCPRequest(request)
        }

        let auxiliary = state.withLockedValue { $0.auxiliaryRoutes[request.path] }
        if let auxiliary {
            return await auxiliary(request)
        }

        return MCPLoopbackHTTPResponse(
            status: 404,
            contentType: "application/json",
            body: Data(#"{"error":"not_found"}"#.utf8)
        )
    }

    private func handleMCPRequest(_ request: MCPLoopbackHTTPRequest) async -> MCPLoopbackHTTPResponse {
        switch request.method.uppercased() {
        case "GET":
            // Per MCP Streamable HTTP spec, servers that do not expose a
            // standalone SSE listener on GET return 405 Method Not Allowed.
            return MCPLoopbackHTTPResponse(
                status: 405,
                contentType: "application/json",
                body: Data(#"{"error":"method_not_allowed"}"#.utf8),
                headers: ["Allow": "POST, DELETE"]
            )

        case "DELETE":
            if let sessionID = request.headers.first(where: { $0.key.lowercased() == "mcp-session-id" })?.value {
                state.withLockedValue { _ = $0.activeSessions.remove(sessionID) }
            }
            return MCPLoopbackHTTPResponse(status: 204, contentType: "application/json", body: Data())

        case "POST":
            return await handleMCPPost(request)

        default:
            return MCPLoopbackHTTPResponse(
                status: 405,
                contentType: "application/json",
                body: Data(#"{"error":"method_not_allowed"}"#.utf8),
                headers: ["Allow": "POST, DELETE"]
            )
        }
    }

    private func handleMCPPost(_ request: MCPLoopbackHTTPRequest) async -> MCPLoopbackHTTPResponse {
        let incoming: [JSONRPCMessage]
        let isBatch: Bool
        do {
            let root = try JSONDecoder().decode(JSONValue.self, from: request.body)
            if case .array(let items) = root {
                isBatch = true
                incoming = try items.map { try JSONRPCMessage(json: $0) }
            } else {
                isBatch = false
                incoming = [try JSONRPCMessage(json: root)]
            }
        } catch {
            let errorMessage = JSONRPCMessage.error(
                id: nil,
                error: JSONRPCErrorObject(code: JSONRPCErrorObject.parseError, message: "Parse error")
            )
            let data = (try? errorMessage.encoded()) ?? Data()
            return MCPLoopbackHTTPResponse(status: 400, contentType: "application/json", body: data)
        }

        var responses: [JSONRPCMessage] = []
        var responseHeaders: [String: String] = [:]

        for message in incoming {
            switch message {
            case .notification(let method, _):
                if method == "notifications/initialized" || method == "notifications/cancelled" {
                    continue
                }
            case .request(let id, let method, let params):
                let (reply, sessionID) = await handleJSONRPCRequest(id: id, method: method, params: params)
                if let sessionID {
                    responseHeaders["Mcp-Session-Id"] = sessionID
                }
                responses.append(reply)
            case .response, .error:
                continue
            }
        }

        if responses.isEmpty {
            return MCPLoopbackHTTPResponse(status: 202, contentType: "application/json", body: Data(), headers: responseHeaders)
        }

        let payload: Data
        if isBatch {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
            payload = (try? encoder.encode(JSONValue.array(responses.map(\.json)))) ?? Data("[]".utf8)
        } else {
            payload = (try? responses[0].encoded()) ?? Data("{}".utf8)
        }
        return MCPLoopbackHTTPResponse(
            status: 200,
            contentType: "application/json",
            body: payload,
            headers: responseHeaders
        )
    }

    private func handleJSONRPCRequest(
        id: JSONRPCID,
        method: String,
        params: JSONValue?
    ) async -> (JSONRPCMessage, String?) {
        switch method {
        case "initialize":
            let requestedVersion = params?["protocolVersion"]?.mcpString ?? Self.defaultProtocolVersion
            let sessionID = UUID().uuidString.lowercased()
            state.withLockedValue { _ = $0.activeSessions.insert(sessionID) }
            var info: [String: JSONValue] = ["name": .string(serverInfo.name)]
            if let version = serverInfo.version { info["version"] = .string(version) }
            if let title = serverInfo.title { info["title"] = .string(title) }
            let result: JSONValue = .object([
                "protocolVersion": .string(requestedVersion),
                "capabilities": .object([
                    "tools": .object(["listChanged": .bool(false)]),
                ]),
                "serverInfo": .object(info),
            ])
            return (.response(id: id, result: result), sessionID)

        case "ping":
            return (.response(id: id, result: .object([:])), nil)

        case "tools/list":
            let exposed = state.withLockedValue { $0.fitResult.exposedTools }
            let result: JSONValue = .object([
                "tools": .array(exposed.map(\.json)),
            ])
            return (.response(id: id, result: result), nil)

        case "tools/call":
            guard case .object(let callParams)? = params,
                  case .string(let toolName)? = callParams["name"] else {
                return (
                    .error(
                        id: id,
                        error: JSONRPCErrorObject(
                            code: JSONRPCErrorObject.invalidParams,
                            message: "tools/call requires string 'name'"
                        )
                    ),
                    nil
                )
            }
            let arguments = callParams["arguments"] ?? .object([:])
            let response = await executeToolCall(id: id, name: toolName, arguments: arguments)
            return (response, nil)

        default:
            return (
                .error(
                    id: id,
                    error: JSONRPCErrorObject(
                        code: JSONRPCErrorObject.methodNotFound,
                        message: "Method not found: \(method)"
                    )
                ),
                nil
            )
        }
    }

    private func executeToolCall(id: JSONRPCID, name: String, arguments: JSONValue) async -> JSONRPCMessage {
        notifyActivity()
        let snapshot = state.withLockedValue { state in
            (toolsByName: state.toolsByName, fitResult: state.fitResult)
        }

        // Meta-tool dispatch when overflow is active and the name is not shadowed by a user tool.
        if let budgetConfig, snapshot.fitResult.usedOverflowMetaTools, snapshot.toolsByName[name] == nil {
            if name == budgetConfig.toolSearchName {
                return handleToolSearch(id: id, arguments: arguments, fitResult: snapshot.fitResult, config: budgetConfig)
            }
            if name == budgetConfig.hostToolName {
                return await handleHostToolProxy(id: id, arguments: arguments, toolsByName: snapshot.toolsByName)
            }
        }

        guard let registered = snapshot.toolsByName[name] else {
            return .error(
                id: id,
                error: JSONRPCErrorObject(
                    code: JSONRPCErrorObject.invalidParams,
                    message: "Unknown tool: \(name)"
                )
            )
        }

        return await invokeRegisteredTool(id: id, tool: registered, arguments: arguments)
    }

    private func handleToolSearch(
        id: JSONRPCID,
        arguments: JSONValue,
        fitResult: MCPToolBudgetFitResult,
        config: MCPToolBudgetConfig
    ) -> JSONRPCMessage {
        let query = arguments["query"]?.mcpString ?? ""
        let limit: Int
        if case .int(let n)? = arguments["limit"], n > 0 {
            limit = min(n, 50)
        } else {
            limit = defaultToolSearchLimit
        }
        let fitter = MCPToolBudgetFitter(config: config)
        let matches = fitter.searchOverflow(query: query, in: fitResult.overflowTools, limit: limit)
        let payload: JSONValue = .object([
            "query": .string(query),
            "totalOverflowTools": .int(fitResult.overflowTools.count),
            "matches": .array(matches.map(\.json)),
        ])
        let result = MCPCallToolResult(
            content: [.text(payload.mcpJSONText(pretty: false))],
            structuredContent: payload,
            isError: false
        )
        return .response(id: id, result: result.json)
    }

    private func handleHostToolProxy(
        id: JSONRPCID,
        arguments: JSONValue,
        toolsByName: [String: MCPRegisteredTool]
    ) async -> JSONRPCMessage {
        guard case .string(let targetName)? = arguments["name"], !targetName.isEmpty else {
            return .error(
                id: id,
                error: JSONRPCErrorObject(
                    code: JSONRPCErrorObject.invalidParams,
                    message: "host_tool requires string 'name'"
                )
            )
        }
        guard let target = toolsByName[targetName] else {
            return .error(
                id: id,
                error: JSONRPCErrorObject(
                    code: JSONRPCErrorObject.invalidParams,
                    message: "Unknown target tool: \(targetName)"
                )
            )
        }
        let forwardedArgs = arguments["arguments"] ?? .object([:])
        return await invokeRegisteredTool(id: id, tool: target, arguments: forwardedArgs)
    }

    private func invokeRegisteredTool(
        id: JSONRPCID,
        tool: MCPRegisteredTool,
        arguments: JSONValue
    ) async -> JSONRPCMessage {
        state.withLockedValue { $0.activeToolCalls += 1 }
        notifyActivity()
        defer {
            state.withLockedValue { $0.activeToolCalls = max(0, $0.activeToolCalls - 1) }
            notifyActivity()
        }
        do {
            // Acquire the execution lane FIRST, then read and invoke the
            // interceptor inside the lane so queued serial waiters observe any
            // host state mutated by earlier calls in the same lane.
            let result = try await executionGuard.withLane(tool.lane) { [self] in
                let interceptor = self.state.withLockedValue { $0.interceptor }
                if let interceptor {
                    return try await interceptor(tool.descriptor.name, arguments) {
                        try await tool.handler(arguments)
                    }
                }
                return try await tool.handler(arguments)
            }
            return .response(id: id, result: result.json)
        } catch {
            let errResult = MCPCallToolResult(
                content: [.text(error.localizedDescription)],
                isError: true
            )
            return .response(id: id, result: errResult.json)
        }
    }

    private func computeFit(for tools: [MCPRegisteredTool]) -> MCPToolBudgetFitResult {
        guard let budgetConfig else {
            let descriptors = tools.map(\.descriptor)
            let fitter = MCPToolBudgetFitter()
            let raw = descriptors.reduce(0) { $0 + fitter.encodedByteCount(of: $1) }
            return MCPToolBudgetFitResult(
                exposedTools: descriptors,
                overflowTools: [],
                totalRawBytes: raw,
                totalWrappedBytes: raw,
                usedOverflowMetaTools: false
            )
        }
        let fitter = MCPToolBudgetFitter(config: budgetConfig)
        let candidates = tools.map {
            MCPToolBudgetCandidate(tool: $0.descriptor, priority: $0.priority, pinDirect: $0.pinDirect)
        }
        return fitter.fit(candidates)
    }
}

// MARK: - NIO HTTP Handler

private final class LoopbackHTTPHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart

    private weak var server: MCPLoopbackServer?
    private var head: HTTPRequestHead?
    private var body = Data()
    private var bodyTooLarge = false

    init(server: MCPLoopbackServer?) {
        self.server = server
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
        case .head(let requestHead):
            head = requestHead
            body.removeAll(keepingCapacity: true)
            bodyTooLarge = false

        case .body(var buffer):
            guard !bodyTooLarge else { return }
            if body.count + buffer.readableBytes > MCPLoopbackServer.maxRequestBodyBytes {
                bodyTooLarge = true
                body.removeAll(keepingCapacity: false)
                return
            }
            if let bytes = buffer.readBytes(length: buffer.readableBytes) {
                body.append(contentsOf: bytes)
            }

        case .end:
            guard let requestHead = head else {
                writeResponse(
                    channel: context.channel,
                    response: MCPLoopbackHTTPResponse(
                        status: 400,
                        contentType: "application/json",
                        body: Data(#"{"error":"bad_request"}"#.utf8)
                    )
                )
                return
            }
            let payload = body
            let tooLarge = bodyTooLarge
            head = nil
            body.removeAll(keepingCapacity: false)
            bodyTooLarge = false

            if tooLarge {
                writeResponse(
                    channel: context.channel,
                    response: MCPLoopbackHTTPResponse(
                        status: 413,
                        contentType: "application/json",
                        body: Data(#"{"error":"payload_too_large"}"#.utf8)
                    )
                )
                return
            }

            guard let server else {
                writeResponse(
                    channel: context.channel,
                    response: MCPLoopbackHTTPResponse(
                        status: 503,
                        contentType: "application/json",
                        body: Data(#"{"error":"server_stopped"}"#.utf8)
                    )
                )
                return
            }

            let parsed = Self.splitURI(requestHead.uri)
            var headers: [String: String] = [:]
            for (name, value) in requestHead.headers {
                headers[name.lowercased()] = value
            }
            let httpRequest = MCPLoopbackHTTPRequest(
                method: requestHead.method.rawValue,
                path: parsed.path,
                query: parsed.query,
                headers: headers,
                body: payload
            )
            let channel = context.channel
            Task {
                let response = await server.handleHTTPRequest(httpRequest)
                Self.writeResponse(channel: channel, response: response)
            }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    private static func splitURI(_ uri: String) -> (path: String, query: String?) {
        if let qIndex = uri.firstIndex(of: "?") {
            let path = String(uri[..<qIndex])
            let query = String(uri[uri.index(after: qIndex)...])
            return (path.isEmpty ? "/" : path, query)
        }
        return (uri.isEmpty ? "/" : uri, nil)
    }

    private func writeResponse(channel: Channel, response: MCPLoopbackHTTPResponse) {
        Self.writeResponse(channel: channel, response: response)
    }

    private static func writeResponse(channel: Channel, response: MCPLoopbackHTTPResponse) {
        channel.eventLoop.execute {
            guard channel.isActive else { return }
            var headers = HTTPHeaders()
            headers.add(name: "content-type", value: response.contentType)
            headers.add(name: "content-length", value: String(response.body.count))
            headers.add(name: "cache-control", value: "no-store")
            headers.add(name: "connection", value: "close")
            for (key, value) in response.headers {
                headers.replaceOrAdd(name: key, value: value)
            }

            let status = HTTPResponseStatus(statusCode: response.status)
            let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
            channel.write(HTTPServerResponsePart.head(head), promise: nil)
            if !response.body.isEmpty {
                var buffer = channel.allocator.buffer(capacity: response.body.count)
                buffer.writeBytes(response.body)
                channel.write(HTTPServerResponsePart.body(.byteBuffer(buffer)), promise: nil)
            }
            channel.writeAndFlush(HTTPServerResponsePart.end(nil)).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }
}
