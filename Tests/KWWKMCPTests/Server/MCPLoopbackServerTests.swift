import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import KWWKAI
import KWWKMCP
import NIOConcurrencyHelpers
import Testing

/// Host-local approval gate actor demonstrating how a caller can build
/// turn-scoped interception and in-lane short-circuiting on top of
/// `MCPLoopbackServer`'s generic `MCPToolCallInterceptor` + FIFO serial lanes.
private actor HostApprovalGate {
    private var paused = false
    private var pauseReason: String?
    private var generation: UInt64 = 0

    var isPaused: Bool { paused }

    func beginNewTurn() {
        generation &+= 1
        paused = false
        pauseReason = nil
    }

    func intercept(
        toolName: String,
        arguments: JSONValue,
        next: @Sendable () async throws -> MCPCallToolResult
    ) async throws -> MCPCallToolResult {
        if paused, toolName != "confirm_item" {
            let reasonSuffix = pauseReason.map { " (\($0))" } ?? ""
            return MCPCallToolResult(
                content: [.text("deferred:\(toolName)\(reasonSuffix)")],
                isError: false
            )
        }

        let startGeneration = generation
        let result = try await next()

        // Ignore state transitions from calls started before a turn boundary.
        guard generation == startGeneration else {
            return result
        }

        if toolName == "confirm_item" && !result.isError {
            paused = false
            pauseReason = nil
            return result
        }

        if case .object(let details)? = result.structuredContent,
           case .bool(true)? = details["requiresConfirmation"] {
            paused = true
            if case .string(let reason)? = details["reason"] {
                pauseReason = reason
            }
        }
        return result
    }
}

@Suite("MCPLoopbackServer")
struct MCPLoopbackServerTests {
    private func postJSON(
        url: URL,
        body: Data,
        authHeader: String? = nil,
        method: String = "POST",
        extraHeaders: [String: String] = [:]
    ) async throws -> (status: Int, headers: [String: String], body: Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authHeader {
            request.setValue(authHeader, forHTTPHeaderField: "Authorization")
        }
        for (k, v) in extraHeaders {
            request.setValue(v, forHTTPHeaderField: k)
        }
        if method == "POST" {
            request.httpBody = body
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        var headers: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String {
                headers[key.lowercased()] = String(describing: v)
            }
        }
        return (http.statusCode, headers, data)
    }

    @Test("bearer auth rejects missing/wrong tokens and accepts valid token")
    func bearerAuth() async throws {
        let server = MCPLoopbackServer()
        let port = try await server.start()
        defer { Task { await server.stop() } }

        #expect(port > 0)
        #expect(server.bearerToken.count == 64)
        let url = try #require(server.url)

        let pingBody = try JSONRPCMessage.request(id: .int(1), method: "ping", params: nil).encoded()

        let missing = try await postJSON(url: url, body: pingBody, authHeader: nil)
        #expect(missing.status == 401)

        let wrong = try await postJSON(url: url, body: pingBody, authHeader: "Bearer deadbeef")
        #expect(wrong.status == 401)

        let wrongScheme = try await postJSON(url: url, body: pingBody, authHeader: "Basic \(server.bearerToken)")
        #expect(wrongScheme.status == 401)

        let valid = try await postJSON(url: url, body: pingBody, authHeader: "Bearer \(server.bearerToken)")
        #expect(valid.status == 200)
        let decoded = try JSONRPCMessage.decodeAll(valid.body)
        #expect(decoded == [.response(id: .int(1), result: .object([:]))])
    }

    @Test("initialize, notifications/initialized, GET/DELETE, tools/list, and multimodal image tools/call")
    func protocolAndMultimodalTools() async throws {
        let echoTool = MCPRegisteredTool(
            descriptor: MCPTool(
                name: "echo_image",
                description: "Returns text and a base64 PNG image.",
                inputSchema: .object([
                    "type": "object",
                    "properties": .object(["label": .object(["type": "string"])]),
                    "required": .array([.string("label")]),
                ])
            )
        ) { args in
            let label: String = if case .string(let s)? = args["label"] { s } else { "none" }
            return MCPCallToolResult(content: [
                .text("label=\(label)"),
                .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
            ])
        }

        let server = MCPLoopbackServer(tools: [echoTool])
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let url = try #require(server.url)
        let auth = "Bearer \(server.bearerToken)"

        // initialize
        let initReq = try JSONRPCMessage.request(
            id: .int(1),
            method: "initialize",
            params: .object(["protocolVersion": "2025-03-26"])
        ).encoded()
        let initResp = try await postJSON(url: url, body: initReq, authHeader: auth)
        #expect(initResp.status == 200)
        let sessionId = try #require(initResp.headers["mcp-session-id"])
        #expect(!sessionId.isEmpty)

        // notifications/initialized
        let notifReq = try JSONRPCMessage.notification(method: "notifications/initialized", params: nil).encoded()
        let notifResp = try await postJSON(url: url, body: notifReq, authHeader: auth)
        #expect(notifResp.status == 202)

        // tools/list
        let listReq = try JSONRPCMessage.request(id: .int(2), method: "tools/list", params: nil).encoded()
        let listResp = try await postJSON(url: url, body: listReq, authHeader: auth)
        #expect(listResp.status == 200)
        let listMessages = try JSONRPCMessage.decodeAll(listResp.body)
        guard case .response(.int(2), let listResult)? = listMessages.first,
              case .array(let listedTools)? = listResult["tools"] else {
            Issue.record("expected tools/list response")
            return
        }
        #expect(listedTools.count == 1)
        #expect(listedTools[0]["name"] == .string("echo_image"))

        // tools/call with multimodal image output
        let callReq = try JSONRPCMessage.request(
            id: .int(3),
            method: "tools/call",
            params: .object([
                "name": "echo_image",
                "arguments": .object(["label": "cat"]),
            ])
        ).encoded()
        let callResp = try await postJSON(url: url, body: callReq, authHeader: auth)
        #expect(callResp.status == 200)
        let callMessages = try JSONRPCMessage.decodeAll(callResp.body)
        guard case .response(.int(3), let callResult)? = callMessages.first else {
            Issue.record("expected tools/call response")
            return
        }
        let parsedResult = MCPCallToolResult(json: callResult)
        #expect(!parsedResult.isError)
        #expect(parsedResult.content == [
            .text("label=cat"),
            .image(data: "iVBORw0KGgo=", mimeType: "image/png"),
        ])

        // GET /mcp -> 405, DELETE /mcp -> 204
        let getResp = try await postJSON(url: url, body: Data(), authHeader: auth, method: "GET")
        #expect(getResp.status == 405)
        let delResp = try await postJSON(
            url: url,
            body: Data(),
            authHeader: auth,
            method: "DELETE",
            extraHeaders: ["Mcp-Session-Id": sessionId]
        )
        #expect(delResp.status == 204)
    }

    @Test("serial lanes execute strictly FIFO and MCPToolCallInterceptor runs inside the lane after wakeup")
    func serialLanesAndInLaneInterceptorWakeup() async throws {
        let log = NIOLockedValueBox<[String]>([])
        let gate = HostApprovalGate()

        let sendItem = MCPRegisteredTool(
            descriptor: MCPTool(name: "send_item", description: "Serialized outbound action"),
            lane: .serial(laneKey: "items")
        ) { args in
            let id: String = if case .string(let s)? = args["id"] { s } else { "?" }
            let pause: Bool = args["pause"] == .bool(true)
            let delayMs: Int = if case .int(let n)? = args["delayMs"] { n } else { 0 }
            log.withLockedValue { $0.append("start:\(id)") }
            if delayMs > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            log.withLockedValue { $0.append("end:\(id)") }
            if pause {
                return MCPCallToolResult(
                    content: [.text("paused:\(id)")],
                    structuredContent: .object([
                        "requiresConfirmation": .bool(true),
                        "reason": .string("awaiting_confirmation"),
                    ])
                )
            }
            return MCPCallToolResult(content: [.text("ok:\(id)")])
        }

        let confirmItem = MCPRegisteredTool(
            descriptor: MCPTool(name: "confirm_item", description: "Confirms a paused action"),
            lane: .serial(laneKey: "items")
        ) { args in
            let shouldFail = args["fail"] == .bool(true)
            if shouldFail {
                return MCPCallToolResult(content: [.text("invalid confirmation")], isError: true)
            }
            return MCPCallToolResult(content: [.text("confirmed")])
        }

        let server = MCPLoopbackServer(
            interceptor: { toolName, arguments, next in
                try await gate.intercept(toolName: toolName, arguments: arguments, next: next)
            },
            tools: [sendItem, confirmItem]
        )
        // Concurrent start() calls must coalesce onto the same bound port.
        let ports = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask { try await server.start() }
            }
            var results: [Int] = []
            for try await p in group { results.append(p) }
            return results
        }
        #expect(Set(ports).count == 1)
        defer { Task { await server.stop() } }

        let url = try #require(server.url)
        let auth = "Bearer \(server.bearerToken)"

        func callTool(_ name: String, arguments: JSONValue = .object([:])) async throws -> MCPCallToolResult {
            let req = try JSONRPCMessage.request(
                id: .string(UUID().uuidString),
                method: "tools/call",
                params: .object([
                    "name": .string(name),
                    "arguments": arguments,
                ])
            ).encoded()
            let resp = try await postJSON(url: url, body: req, authHeader: auth)
            let decoded = try JSONRPCMessage.decodeAll(resp.body)
            guard case .response(_, let result)? = decoded.first else {
                Issue.record("expected JSON-RPC response")
                return MCPCallToolResult(content: [], isError: true)
            }
            return MCPCallToolResult(json: result)
        }

        func firstText(_ result: MCPCallToolResult) -> String {
            if case .text(let text)? = result.content.first { return text }
            return ""
        }

        func waitForLogEntry(_ entry: String) async {
            let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
            while !log.withLockedValue({ $0.contains(entry) }) && DispatchTime.now().uptimeNanoseconds < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }

        // 1. FIFO serial ordering: wait until #1 enters the lane before dispatching #2.
        async let firstOut = callTool("send_item", arguments: .object(["id": "1", "delayMs": 120]))
        await waitForLogEntry("start:1")
        async let secondOut = callTool("send_item", arguments: .object(["id": "2", "delayMs": 10]))
        let (r1, r2) = try await (firstOut, secondOut)
        #expect(firstText(r1) == "ok:1")
        #expect(firstText(r2) == "ok:2")
        #expect(log.withLockedValue({ $0 }) == ["start:1", "end:1", "start:2", "end:2"])

        // 2. In-lane wakeup interception: #3 mutates host gate state while #4 is queued
        //    on the same serial lane; #4 MUST run the interceptor after waking and
        //    short-circuit without invoking its handler.
        log.withLockedValue { $0.removeAll() }
        async let thirdOut = callTool("send_item", arguments: .object(["id": "3", "delayMs": 80, "pause": true]))
        await waitForLogEntry("start:3")
        async let fourthOut = callTool("send_item", arguments: .object(["id": "4", "delayMs": 0]))
        let (r3, r4) = try await (thirdOut, fourthOut)
        #expect(firstText(r3) == "paused:3")
        #expect(firstText(r4) == "deferred:send_item (awaiting_confirmation)")
        #expect(log.withLockedValue({ $0 }) == ["start:3", "end:3"])

        // 3. Failing confirmation keeps gate paused; succeeding confirmation clears it in-turn.
        let rBadConfirm = try await callTool("confirm_item", arguments: .object(["fail": true]))
        #expect(rBadConfirm.isError)
        #expect(await gate.isPaused)

        let rConfirm = try await callTool("confirm_item")
        #expect(!rConfirm.isError)
        #expect(firstText(rConfirm) == "confirmed")
        #expect(!(await gate.isPaused))

        let rAfter = try await callTool("send_item", arguments: .object(["id": "5"]))
        #expect(firstText(rAfter) == "ok:5")

        // 4. Turn-boundary isolation: a late concurrent call started before beginNewTurn()
        //    cannot latch the next turn's gate state.
        let concurrentTool = MCPRegisteredTool(
            descriptor: MCPTool(name: "slow_concurrent", description: "Late concurrent call"),
            lane: .concurrent
        ) { _ in
            try? await Task.sleep(nanoseconds: 80_000_000)
            return MCPCallToolResult(
                content: [.text("stale")],
                structuredContent: .object([
                    "requiresConfirmation": .bool(true),
                    "reason": .string("stale_turn"),
                ])
            )
        }
        server.registerTool(concurrentTool)

        let lateCall = Task {
            try await callTool("slow_concurrent")
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        await gate.beginNewTurn()
        _ = try await lateCall.value
        #expect(!(await gate.isPaused))
    }

    @Test("host_tool overflow proxy also runs inside the target tool's serial lane and interceptor")
    func hostToolProxyHonorsLaneAndInterceptor() async throws {
        let intercepted = NIOLockedValueBox<[String]>([])
        let bigSchema = JSONValue.object([
            "type": "object",
            "properties": .object([
                "payload": .object([
                    "type": "string",
                    "description": .string(String(repeating: "x", count: 500)),
                ]),
            ]),
        ])
        var tools: [MCPRegisteredTool] = []
        for idx in 0..<6 {
            let name = "overflow_tool_\(idx)"
            tools.append(MCPRegisteredTool(
                descriptor: MCPTool(name: name, description: "Tool \(idx)", inputSchema: bigSchema),
                priority: idx == 0 ? 10 : 0,
                lane: .serial(laneKey: "proxy-lane")
            ) { _ in
                MCPCallToolResult(content: [.text("ran:\(name)")])
            })
        }

        // Tight budget forces overflow into `host_tool` + `tool_search`.
        let budget = MCPToolBudgetConfig(rawLimit: 1_200, wrappedLimit: 2_000)
        let server = MCPLoopbackServer(budgetConfig: budget, tools: tools)
        server.setInterceptor { toolName, _, next in
            intercepted.withLockedValue { $0.append(toolName) }
            return try await next()
        }
        _ = try await server.start()
        defer { Task { await server.stop() } }

        #expect(server.currentFitResult.usedOverflowMetaTools)
        let overflowName = try #require(server.currentFitResult.overflowTools.first?.name)

        let url = try #require(server.url)
        let req = try JSONRPCMessage.request(
            id: .int(7),
            method: "tools/call",
            params: .object([
                "name": "host_tool",
                "arguments": .object([
                    "name": .string(overflowName),
                    "arguments": .object([:]),
                ]),
            ])
        ).encoded()
        let resp = try await postJSON(url: url, body: req, authHeader: "Bearer \(server.bearerToken)")
        #expect(resp.status == 200)
        let decoded = try JSONRPCMessage.decodeAll(resp.body)
        guard case .response(.int(7), let result)? = decoded.first else {
            Issue.record("expected host_tool response")
            return
        }
        let parsed = MCPCallToolResult(json: result)
        #expect(parsed.content == [.text("ran:\(overflowName)")])
        #expect(intercepted.withLockedValue({ $0 }) == [overflowName])
    }

    @Test("auxiliary routes enforce bearer auth")
    func auxiliaryRoutes() async throws {
        let server = MCPLoopbackServer()
        let received = NIOLockedValueBox<String>("")
        server.registerRoute(path: "/hooks/stop") { req in
            received.withLockedValue { $0 = String(decoding: req.body, as: UTF8.self) }
            return .json(.object(["stopped": .bool(true)]))
        }
        _ = try await server.start()
        defer { Task { await server.stop() } }

        let hookURL = try #require(server.baseURL?.appendingPathComponent("hooks/stop"))
        let unauth = try await postJSON(url: hookURL, body: Data("{}".utf8), authHeader: nil)
        #expect(unauth.status == 401)

        let authed = try await postJSON(
            url: hookURL,
            body: Data(#"{"event":"Stop"}"#.utf8),
            authHeader: "Bearer \(server.bearerToken)"
        )
        #expect(authed.status == 200)
        #expect(received.withLockedValue({ $0 }) == #"{"event":"Stop"}"#)
    }

    @Test("activity handler fires on tool calls and activeToolCallCount tracks in-flight execution")
    func activityHandlerAndActiveToolCount() async throws {
        let activityTicks = NIOLockedValueBox(0)
        let observedActiveDuringTool = NIOLockedValueBox(0)
        let serverBox = NIOLockedValueBox<MCPLoopbackServer?>(nil)

        let slowTool = MCPRegisteredTool(
            descriptor: MCPTool(name: "slow_op", description: "Sleeps briefly", inputSchema: .object(["type": "object"]))
        ) { _ in
            if let srv = serverBox.withLockedValue({ $0 }) {
                observedActiveDuringTool.withLockedValue { $0 = srv.activeToolCallCount }
            }
            try? await Task.sleep(nanoseconds: 80_000_000)
            return MCPCallToolResult(content: [.text("slow-ok")])
        }

        let server = MCPLoopbackServer(
            tools: [slowTool],
            onActivity: {
                activityTicks.withLockedValue { $0 += 1 }
            }
        )
        serverBox.withLockedValue { $0 = server }
        _ = try await server.start()
        defer {
            serverBox.withLockedValue { $0 = nil }
            Task { await server.stop() }
        }

        #expect(server.activeToolCallCount == 0)
        let url = try #require(server.url)
        let req = try JSONRPCMessage.request(
            id: .int(11),
            method: "tools/call",
            params: .object([
                "name": "slow_op",
                "arguments": .object([:]),
            ])
        ).encoded()
        let resp = try await postJSON(url: url, body: req, authHeader: "Bearer \(server.bearerToken)")
        #expect(resp.status == 200)
        #expect(observedActiveDuringTool.withLockedValue({ $0 }) == 1)
        #expect(server.activeToolCallCount == 0)
        #expect(activityTicks.withLockedValue({ $0 }) >= 2)

        // Replacing handler via setActivityHandler takes effect for subsequent calls.
        let replacedTicks = NIOLockedValueBox(0)
        server.setActivityHandler {
            replacedTicks.withLockedValue { $0 += 1 }
        }
        let resp2 = try await postJSON(url: url, body: req, authHeader: "Bearer \(server.bearerToken)")
        #expect(resp2.status == 200)
        #expect(replacedTicks.withLockedValue({ $0 }) >= 2)
    }
}
