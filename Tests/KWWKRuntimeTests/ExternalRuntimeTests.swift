import Dispatch
import Foundation
import KWWKAgent
import KWWKAI
import KWWKMCP
import KWWKRuntime
import NIOConcurrencyHelpers
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("RuntimeNoticeFailureClassifier")
struct RuntimeNoticeFailureClassifierTests {
    @Test("classifies all six known plain-text upstream failure notices")
    func classifiesAllKnownNotices() throws {
        let individual = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Individual quota reached. Try again later."))
        #expect(individual.category == .quota)
        #expect(individual.outcome == .quotaExhausted)
        #expect(individual.shouldRetry == false)

        let thirdParty = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Third-party quota reached for this model."))
        #expect(thirdParty.category == .quota)
        #expect(thirdParty.outcome == .quotaExhausted)

        let verify = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Verification required before continuing."))
        #expect(verify.category == .authentication)
        #expect(verify.outcome == .accessDenied)

        let unauth = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Unauthenticated (code 401): token expired"))
        #expect(unauth.category == .authentication)
        #expect(unauth.outcome == .signInRequired)

        let region = try #require(RuntimeNoticeFailureClassifier.classify("Error: FAILED_PRECONDITION: User location is not supported for the API use."))
        #expect(region.category == .invalidRequest)
        #expect(region.outcome == .requestRejected)

        let terminated = try #require(RuntimeNoticeFailureClassifier.classify("⚠ Agent execution terminated unexpectedly"))
        #expect(terminated.providerCode == "agent_execution_terminated")
        #expect(terminated.shouldRetry == false)

        // Normal prose and code-fenced examples MUST NOT trigger false positives!
        #expect(RuntimeNoticeFailureClassifier.classify("All tests passed cleanly!") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("No further verification required.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("Show 'Email verification required' on 403 responses.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("The docs note that individual quota reached errors return 429.") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify("```\n⚠ Verification required\n```") == nil)
        #expect(RuntimeNoticeFailureClassifier.classify(
            "When explaining Google errors, FAILED_PRECONDITION with user location is not supported means region restriction. "
                + String(repeating: "More prose explanation. ", count: 25)
        ) == nil)
    }
}

#if os(macOS) || os(Linux)

@Suite("External CLI, ACP, Agy, ClaudeCode, and Codex runtimes", .serialized)
struct ExternalRuntimeTests {
    private static var pythonPath: String? {
        for candidate in ["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]
        where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return StdioProcessSupervisor.findExecutable("python3")
    }

    /// Writes through an `O_CLOEXEC` descriptor rather than Foundation's
    /// atomic write, whose temp-file descriptor is inheritable on Linux: a
    /// child process another test spawns meanwhile keeps it open for writing,
    /// and exec'ing the script then fails with ETXTBSY ("Text file busy").
    private func writeExecutableScript(_ body: String, name: String, in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let fd = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o755)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let bytes = Array(body.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            offset += n
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    private func isProcessAliveAndNotZombie(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        // Inside Linux containers where PID 1 does not reap orphaned zombies,
        // `kill(pid, 0)` still succeeds for dead processes in `Z` (zombie) state.
        if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
           let closeParen = stat.lastIndex(of: ")") {
            let afterParen = stat[stat.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
            if afterParen.first == "Z" || afterParen.first == "X" {
                return false
            }
        }
        #endif
        return true
    }

    // MARK: - StdioProcessSupervisor process-group cleanup

    @Test("StdioProcessSupervisor terminates process group including grandchildren with no orphans")
    func stdioProcessSupervisorGroupTermination() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-proc-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let grandchildPidFile = tmp.appendingPathComponent("grandchild.pid")
        let script = """
        #!\(python)
        import os, subprocess, sys, time
        child = subprocess.Popen(["/bin/sleep", "60"])
        with open(\(String(reflecting: grandchildPidFile.path)), "w") as f:
            f.write(str(child.pid))
        sys.stdout.write("READY\\n")
        sys.stdout.flush()
        time.sleep(60)
        """
        let exe = try writeExecutableScript(script, name: "spawn_tree.py", in: tmp)
        let supervisor = StdioProcessSupervisor(config: StdioProcessConfig(command: exe.path, cwd: tmp.path))
        let lines = try supervisor.start()

        var sawReady = false
        for try await line in lines {
            if String(decoding: line, as: UTF8.self) == "READY" {
                sawReady = true
                break
            }
        }
        #expect(sawReady)
        let grandchildPid = try #require(Int32(try String(contentsOf: grandchildPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(isProcessAliveAndNotZombie(grandchildPid))

        await supervisor.terminate(graceMs: 300)
        #expect(!supervisor.isRunning)

        // Poll briefly for kernel signal teardown under heavy CI CPU load.
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while isProcessAliveAndNotZombie(grandchildPid) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!isProcessAliveAndNotZombie(grandchildPid))
    }

    // MARK: - AgyDriver + ACPClient full lifecycle

    @Test("AgyDriver + ACPClient: streaming, _meta append, MCP filtering, steer takeover, set_model, Stop hook, stall recovery, noticeFailure")
    func agyDriverEndToEnd() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-e2e-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateFile = tmp.appendingPathComponent("agy_state.json")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys, threading, time, urllib.request

        STATE_FILE = \(String(reflecting: stateFile.path))
        args = sys.argv[1:]
        lock = threading.Lock()
        cancelled = threading.Event()
        superseded = threading.Event()
        meta_recorded = {}
        mcp_info = {}
        current_model = "gemini-3.5-pro"

        def load_persisted():
            if os.path.exists(STATE_FILE):
                with open(STATE_FILE) as f:
                    return json.load(f)
            return {"spawns": 0, "stalled_once": False, "models": [], "meta": None, "mcp_tools": []}

        def save_persisted(d):
            with open(STATE_FILE, "w") as f:
                json.dump(d, f)

        persisted = load_persisted()
        persisted["spawns"] += 1
        save_persisted(persisted)

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def call_mcp(method, params=None):
            if not mcp_info:
                return None
            url = mcp_info["url"]
            headers = {"Content-Type": "application/json"}
            for h in mcp_info.get("headers", []):
                headers[h["name"]] = h["value"]
            payload = {"jsonrpc": "2.0", "id": 1, "method": method}
            if params is not None:
                payload["params"] = params
            req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
            with urllib.request.urlopen(req, timeout=5) as resp:
                return json.loads(resp.read().decode())

        def fire_stop_hook():
            cb_url = os.environ.get("KWWK_AGY_STOP_CALLBACK_URL")
            cb_tok = os.environ.get("KWWK_AGY_STOP_CALLBACK_TOKEN")
            if cb_url and cb_tok:
                req = urllib.request.Request(
                    cb_url,
                    data=b'{"event":"Stop"}',
                    headers={"Authorization": f"Bearer {cb_tok}", "Content-Type": "application/json"},
                    method="POST"
                )
                try:
                    urllib.request.urlopen(req, timeout=3).read()
                except Exception:
                    pass

        def handle_prompt(mid, params):
            cancelled.clear()
            prompt_blocks = params.get("prompt") or []
            text = " ".join(b.get("text", "") for b in prompt_blocks if b.get("type") == "text")

            if "TRIGGER_STALL" in text:
                p = load_persisted()
                if not p.get("stalled_once"):
                    p["stalled_once"] = True
                    save_persisted(p)
                    # Intentionally hang silently to exercise ACP_STALL_MS watchdog.
                    time.sleep(30)
                    return
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Recovered after stall!"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                fire_stop_hook()
                return

            if "TRIGGER_QUOTA" in text:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "⚠ Individual quota reached"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                fire_stop_hook()
                return

            if "SLOW_STEERABLE" in text:
                superseded.clear()
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Starting slow task..."}}
                }})
                for _ in range(100):
                    if cancelled.is_set():
                        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
                        return
                    if superseded.is_set():
                        send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                        return
                    time.sleep(0.02)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return

            # Call host MCP server to verify tools/list filtering and tool execution!
            if "CHECK_MCP" in text:
                listed = call_mcp("tools/list")
                names = [t["name"] for t in listed["result"]["tools"]]
                p = load_persisted()
                p["mcp_tools"] = names
                save_persisted(p)
                called = call_mcp("tools/call", {"name": "host_ping", "arguments": {"msg": "hello"}})
                tool_text = called["result"]["content"][0]["text"]
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "checking host tool"}}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"MCP={tool_text} MODEL={current_model}"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn", "usage": {"inputTokens": 12, "outputTokens": 7}}})
                fire_stop_hook()
                return

            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Echo: {text}"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
            fire_stop_hook()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentInfo": {"name": "fake-agy"}}})
            elif method in ("session/new", "session/load", "session/resume"):
                servers = params.get("mcpServers") or []
                if servers:
                    mcp_info = servers[0]
                p = load_persisted()
                p["meta"] = params.get("_meta")
                save_persisted(p)
                sid = params.get("sessionId") or "agy-sess-1"
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "modelId": current_model}})
            elif method == "session/set_model":
                current_model = params.get("modelId", current_model)
                p = load_persisted()
                p["models"].append(current_model)
                save_persisted(p)
                send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
            elif method == "session/cancel":
                cancelled.set()
            elif method == "session/prompt":
                superseded.set()
                threading.Thread(target=handle_prompt, args=(mid, params), daemon=True).start()
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy", in: tmp)

        let bashTool = AgentTool(name: "bash", label: "bash", description: "built-in bash", parameters: .object(["type": "object"])) { _, _, _, _ in
            AgentToolResult(content: [.text(TextContent(text: "should-not-export"))])
        }
        let hostPing = AgentTool(name: "host_ping", label: "Host Ping", description: "Ping host", parameters: .object(["type": "object"])) { _, args, _, _ in
            let msg: String = if case .string(let s)? = args["msg"] { s } else { "" }
            return AgentToolResult(content: [.text(TextContent(text: "pong:\(msg)"))])
        }

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            defaultStallTimeoutMs: 1_500,
            maxStallRecoveries: 2,
            wireStopHook: true,
            materializeSkills: false
        ))
        #expect(await driver.isAvailable())

        let turnStartCount = NIOLockedValueBox(0)
        let interceptedTools = NIOLockedValueBox<[String]>([])
        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-3.5-pro",
            systemPromptAppend: "Always be concise.",
            tools: [bashTool, hostPing],
            toolCallInterceptor: { toolName, _, next in
                interceptedTools.withLockedValue { $0.append(toolName) }
                return try await next()
            },
            onTurnStart: {
                turnStartCount.withLockedValue { $0 += 1 }
            }
        ))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let sawSlowStart = NIOLockedValueBox(false)
        let consumer = Task {
            do {
                for try await ev in session.events {
                    eventsBox.withLockedValue { $0.append(ev) }
                    if case .textDelta(let d) = ev, d.contains("Starting slow task") {
                        sawSlowStart.withLockedValue { $0 = true }
                    }
                }
            } catch {}
        }

        // 1. Verify MCP host tool bridge + built-in tool exclusion + _meta.antigravity.systemPrompt.append + Stop hook idle
        try await session.sendPrompt("CHECK_MCP")
        // Poll briefly for Stop hook HTTP callback to land under CI load
        let hookDeadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while !(await session.idleCheck().isIdle) && DispatchTime.now().uptimeNanoseconds < hookDeadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        let idleAfterCheck = await session.idleCheck()
        #expect(idleAfterCheck.isIdle)
        #expect(idleAfterCheck.stopHookIdle == true)

        let persisted1 = try JSONSerialization.jsonObject(with: try Data(contentsOf: stateFile)) as? [String: Any]
        let mcpTools = persisted1?["mcp_tools"] as? [String] ?? []
        #expect(mcpTools == ["host_ping"])
        #expect(!mcpTools.contains("bash"))
        let meta = persisted1?["meta"] as? [String: Any]
        let antigravity = meta?["antigravity"] as? [String: Any]
        let sysPrompt = antigravity?["systemPrompt"] as? [String: Any]
        #expect(sysPrompt?["append"] as? String == "Always be concise.")

        // 2. Same-engine setModel
        try await session.setModel("claude-sonnet-5")
        #expect(await session.currentModel == "claude-sonnet-5")

        // 3. Mid-turn steer (promptTakeover) — wait deterministically for slow task start
        let slowTurn = Task {
            try await session.sendPrompt("SLOW_STEERABLE")
        }
        let steerDeadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawSlowStart.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < steerDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // Overlapping sendPrompt during an active turn must be rejected.
        await #expect(throws: RuntimeError.self) {
            try await session.sendPrompt("OVERLAPPING_PROMPT")
        }
        try await session.steer("STEERED_NOW")
        try await slowTurn.value

        // 4. ACP_STALL_MS watchdog recovery
        try await session.sendPrompt("TRIGGER_STALL")

        // 5. Notice failure classification on end_turn
        try await session.sendPrompt("TRIGGER_QUOTA")

        await session.close()
        await consumer.value

        let events = eventsBox.withLockedValue { $0 }
        let fullText = events.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(fullText.contains("MCP=pong:hello"))
        #expect(fullText.contains("Echo: STEERED_NOW"))
        #expect(fullText.contains("Recovered after stall!"))
        #expect(events.contains(where: { if case .thinkingDelta("checking host tool") = $0 { return true }; return false }))
        #expect(events.contains(where: {
            if case .noticeFailure(let f) = $0 { return f.category == .quota }
            return false
        }))
        #expect(interceptedTools.withLockedValue({ $0 }) == ["host_ping"])
        // Initial CHECK_MCP (1) + SLOW_STEERABLE (2) + STEERED_NOW takeover (3)
        // + TRIGGER_STALL initial attempt (4) + stall-recovery retry (5) + TRIGGER_QUOTA (6)
        #expect(turnStartCount.withLockedValue({ $0 }) == 6)
    }

    // MARK: - AgySkillsMaterializer

    @Test("AgySkillsMaterializer resolves external symlinks, enforces 20_480 B budget, and prunes stale skills")
    func agySkillsMaterializer() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-skills-mat-\(UUID().uuidString.lowercased())", isDirectory: true)
        let externalStore = tmp.appendingPathComponent("external-skills", isDirectory: true)
        let symlinkRoot = tmp.appendingPathComponent("linked-skills", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: externalStore, withIntermediateDirectories: true)
        try fm.createDirectory(at: symlinkRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Skill A: 12 KB
        let skillASrc = externalStore.appendingPathComponent("alpha", isDirectory: true)
        try fm.createDirectory(at: skillASrc, withIntermediateDirectories: true)
        try String(repeating: "a", count: 12_000).write(to: skillASrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let skillALink = symlinkRoot.appendingPathComponent("alpha")
        try fm.createSymbolicLink(at: skillALink, withDestinationURL: skillASrc)

        // Skill B: 12 KB (exceeds 20_480 B combined with alpha)
        let skillBSrc = externalStore.appendingPathComponent("beta", isDirectory: true)
        try fm.createDirectory(at: skillBSrc, withIntermediateDirectories: true)
        try String(repeating: "b", count: 12_000).write(to: skillBSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        // Skill C: 4 KB (fits alongside alpha -> 16_000 <= 20_480)
        let skillCSrc = externalStore.appendingPathComponent("gamma", isDirectory: true)
        try fm.createDirectory(at: skillCSrc, withIntermediateDirectories: true)
        try String(repeating: "c", count: 4_000).write(to: skillCSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        // Unmanaged user skill already inside .agent/skills/
        let userSkill = workspace.appendingPathComponent(".agent/skills/user-custom", isDirectory: true)
        try fm.createDirectory(at: userSkill, withIntermediateDirectories: true)
        try "mine".write(to: userSkill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)

        let materializer = AgySkillsMaterializer()
        #expect(materializer.budgetBytes == 20_480)

        let report1 = try materializer.materialize(
            skills: [
                AgySkillSource(name: "alpha", sourceDirectory: skillALink),
                AgySkillSource(name: "beta", sourceDirectory: skillBSrc),
                AgySkillSource(name: "gamma", sourceDirectory: skillCSrc),
            ],
            cwd: workspace
        )
        #expect(report1.materialized == ["alpha", "gamma"])
        #expect(report1.skippedOverBudget == ["beta"])
        #expect(report1.totalBytes == 16_000)

        // Materialized alpha must be a real directory/file inside workspace, NOT a symlink!
        let materializedAlpha = workspace.appendingPathComponent(".agent/skills/alpha")
        let attrs = try fm.attributesOfItem(atPath: materializedAlpha.path)
        #expect((attrs[.type] as? FileAttributeType) == .typeDirectory)
        #expect(fm.fileExists(atPath: materializedAlpha.appendingPathComponent("SKILL.md").path))

        // Second pass drops `gamma`: stale `gamma` is removed, `user-custom` is untouched.
        let report2 = try materializer.materialize(
            skills: [AgySkillSource(name: "alpha", sourceDirectory: skillALink)],
            cwd: workspace
        )
        #expect(report2.removedStale == ["gamma"])
        #expect(!fm.fileExists(atPath: workspace.appendingPathComponent(".agent/skills/gamma").path))
        #expect(fm.fileExists(atPath: userSkill.appendingPathComponent("SKILL.md").path))

        // Hardening (B1): poisoned manifest entries cannot delete files outside `.agent/skills/`,
        // symlink cycles do not overflow the stack, and broken symlinks at targetDir are cleanly replaced.
        let outsideFile = workspace.appendingPathComponent(".agent/precious.txt")
        try "keep me".write(to: outsideFile, atomically: true, encoding: .utf8)
        let manifestURL = workspace.appendingPathComponent(".agent/skills/\(AgySkillsMaterializer.manifestFilename)")
        let poisoned = ["../precious.txt", ".", "..", AgySkillsMaterializer.manifestFilename, "sub/dir"]
        try JSONEncoder().encode(poisoned).write(to: manifestURL)

        // Create a symlink cycle inside a skill and a broken symlink at its target path.
        let cyclicSrc = externalStore.appendingPathComponent("cyclic", isDirectory: true)
        try fm.createDirectory(at: cyclicSrc, withIntermediateDirectories: true)
        try "cyclic skill".write(to: cyclicSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: cyclicSrc.appendingPathComponent("loop"), withDestinationURL: cyclicSrc)

        let brokenTarget = workspace.appendingPathComponent(".agent/skills/cyclic")
        try fm.createSymbolicLink(atPath: brokenTarget.path, withDestinationPath: "/nonexistent/dangling/path")

        let report3 = try materializer.materialize(
            skills: [
                AgySkillSource(name: "cyclic", sourceDirectory: cyclicSrc),
                AgySkillSource(name: AgySkillsMaterializer.manifestFilename, sourceDirectory: skillASrc),
            ],
            cwd: workspace
        )
        #expect(report3.materialized == ["cyclic"])
        #expect(fm.fileExists(atPath: outsideFile.path))
        #expect(fm.fileExists(atPath: manifestURL.path))
        #expect(fm.fileExists(atPath: brokenTarget.appendingPathComponent("SKILL.md").path))
    }

    @Test("StdioProcessSupervisor resets started on failure and rejects directories in findExecutable; ACPClient pre-cancelled request does not hang")
    func processStartResetAndACPCancellation() async throws {
        // Directory with +x must not be returned by findExecutable.
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-dir-exe-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        #expect(StdioProcessSupervisor.findExecutable(tmpDir.path) == nil)

        // Failed start() must reset started=false so isRunning is false and waitForExit() returns immediately.
        let badSup = StdioProcessSupervisor(config: StdioProcessConfig(command: "/nonexistent/binary/xyz"))
        #expect(throws: RuntimeError.self) {
            _ = try badSup.start()
        }
        #expect(!badSup.isRunning)
        let exitStatus = await badSup.waitForExit()
        #expect(exitStatus.code == 0)

        // Pre-cancelled ACPClient.request throws CancellationError immediately without hanging.
        let client = ACPClient(config: ACPClientConfig(process: StdioProcessConfig(command: "/bin/cat")))
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await client.request(method: "ping", params: nil, timeoutMs: 5_000)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await cancelledTask.value
        }
    }

    // MARK: - AgyBinaryManager (resolution + SHA-256 verification & tamper rejection)

    @Test("AgyBinaryManager resolves binary in strict precedence order and verifies SHA-256 before extraction")
    func agyBinaryManagerResolutionAndSHA256() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-bin-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // 1. Precedence resolution test.
        let fakeHome = tmp.appendingPathComponent("home", isDirectory: true)
        let pathDir = tmp.appendingPathComponent("path-bin", isDirectory: true)
        let agyHomeBinDir = fakeHome.appendingPathComponent(".antigravity-cli/bin", isDirectory: true)
        let localBinDir = fakeHome.appendingPathComponent(".local/bin", isDirectory: true)
        let kwwkBinDir = fakeHome.appendingPathComponent(".kwwk/bin", isDirectory: true)
        for dir in [pathDir, agyHomeBinDir, localBinDir, kwwkBinDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let explicitExe = try writeExecutableScript("#!/bin/sh\necho explicit\n", name: "custom-agy", in: tmp)
        let envExe = try writeExecutableScript("#!/bin/sh\necho env\n", name: "env-agy", in: tmp)
        let pathExe = try writeExecutableScript("#!/bin/sh\necho path\n", name: "agy", in: pathDir)
        let agyHomeExe = try writeExecutableScript("#!/bin/sh\necho agyhome\n", name: "agy", in: agyHomeBinDir)
        let kwwkExe = try writeExecutableScript("#!/bin/sh\necho kwwk\n", name: "agy", in: kwwkBinDir)

        #expect(
            AgyBinaryManager.resolveBinary(
                explicit: explicitExe.path,
                environment: ["HOME": fakeHome.path, "PATH": pathDir.path, "KWWK_AGY_BINARY": envExe.path]
            ) == explicitExe.path
        )
        #expect(
            AgyBinaryManager.resolveBinary(
                explicit: "agy",
                environment: ["HOME": fakeHome.path, "PATH": pathDir.path, "KWWK_AGY_BINARY": envExe.path]
            ) == envExe.path
        )
        #expect(
            AgyBinaryManager.resolveBinary(
                explicit: "agy",
                environment: ["HOME": fakeHome.path, "PATH": pathDir.path]
            ) == pathExe.path
        )
        #expect(
            AgyBinaryManager.resolveBinary(
                explicit: "agy",
                environment: ["HOME": fakeHome.path, "PATH": "/nonexistent"]
            ) == agyHomeExe.path
        )
        try fm.removeItem(at: agyHomeExe)
        #expect(
            AgyBinaryManager.resolveBinary(
                explicit: "agy",
                environment: ["HOME": fakeHome.path, "PATH": "/nonexistent"]
            ) == kwwkExe.path
        )

        // 2. Build a real .tar.gz archive containing `antigravity` executable.
        let payloadDir = tmp.appendingPathComponent("payload", isDirectory: true)
        try fm.createDirectory(at: payloadDir, withIntermediateDirectories: true)
        _ = try writeExecutableScript("#!/bin/sh\necho agy-mock-1.5.25\n", name: "antigravity", in: payloadDir)
        let archiveURL = tmp.appendingPathComponent("mock-agy.tar.gz")

        let tarPath = try #require(StdioProcessSupervisor.findExecutable("tar"))
        let pack = Process()
        pack.executableURL = URL(fileURLWithPath: tarPath)
        pack.arguments = ["-czf", archiveURL.path, "-C", payloadDir.path, "antigravity"]
        try pack.run()
        pack.waitUntilExit()
        #expect(pack.terminationStatus == 0)

        let digests = try AgyBinaryManager.computeDigests(of: archiveURL)
        #expect(digests.sha256.count == 64)
        #expect(digests.sha512.count == 128)

        let installDir = tmp.appendingPathComponent("installed-bin", isDirectory: true)
        let platform = AgyPlatform.current ?? .darwinArm64

        // 3. Tampered archive MUST fail SHA-256 verification BEFORE extraction (nothing written).
        let tamperedArtifact = AgyReleaseArtifact(
            version: "1.5.25",
            releaseTag: "1.5.25-test",
            platform: platform,
            url: URL(string: "https://example.invalid/mock-agy.tar.gz")!,
            sha256: String(repeating: "0", count: 64)
        )
        await #expect(throws: AgyBinaryInstallError.checksumMismatch(
            algorithm: "SHA-256",
            expected: String(repeating: "0", count: 64),
            actual: digests.sha256
        )) {
            _ = try await AgyBinaryManager.install(
                artifact: tamperedArtifact,
                installDir: installDir,
                downloader: { _, dest in
                    try FileManager.default.copyItem(at: archiveURL, to: dest)
                }
            )
        }
        #expect(!fm.fileExists(atPath: installDir.appendingPathComponent("agy").path))
        #expect(AgyBinaryManager.readStamp(installDir: installDir) == nil)

        // 4. Valid digest installs binary atomically and writes agy.stamp.json.
        let validArtifact = AgyReleaseArtifact(
            version: "1.5.25",
            releaseTag: "1.5.25-test",
            platform: platform,
            url: URL(string: "https://example.invalid/mock-agy.tar.gz")!,
            sha256: digests.sha256,
            sha512: digests.sha512
        )
        let installedBinary = try await AgyBinaryManager.install(
            artifact: validArtifact,
            installDir: installDir,
            downloader: { _, dest in
                try FileManager.default.copyItem(at: archiveURL, to: dest)
            }
        )
        #expect(fm.isExecutableFile(atPath: installedBinary.path))
        let stamp = try #require(AgyBinaryManager.readStamp(installDir: installDir))
        #expect(stamp.version == "1.5.25")
        #expect(stamp.sha256 == digests.sha256)
        #expect(stamp.binaryPath == installedBinary.path)

        // 5. All pinned official release artifacts carry real hex SHA-256 & SHA-512 digests.
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for candidatePlatform in AgyPlatform.allCases {
            let artifact = try #require(AgyBinaryManager.pinnedArtifacts[candidatePlatform])
            #expect(artifact.sha256.count == 64)
            #expect(artifact.sha256.unicodeScalars.allSatisfy { hexChars.contains($0) })
            let sha512 = try #require(artifact.sha512)
            #expect(sha512.count == 128)
            #expect(sha512.unicodeScalars.allSatisfy { hexChars.contains($0) })
        }
    }

    // MARK: - AgyAuthManager (standalone local CLI auth, OOB, models, usage, logout)

    @Test("AgyAuthManager runs standalone browser login, OOB login, model listing, usage query, and logout without extracting raw token bytes")
    func agyStandaloneAuthFlows() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-auth-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeAgyAuthScript = """
        #!\(python)
        import http.server, json, os, subprocess, sys, threading, urllib.parse

        args = sys.argv[1:]

        # Verify conflicting env vars are stripped by AgyAuthManager
        assert "GEMINI_API_KEY" not in os.environ, "GEMINI_API_KEY must be stripped"

        # Mode 1: `agy -p /usage --output-format json`
        if "-p" in args and "/usage" in args:
            print(json.dumps({"plan": "pro", "remainingPercent": 87}))
            sys.exit(0)

        # Mode 2: `agy models`
        if args and args[0] == "models":
            print("Fetching available models...")
            print("gemini-4-neon-high\\tGemini 4 Neon (High)")
            print("claude-opus-5-5-high\\tClaude Opus 5.5 (High)")
            sys.exit(0)

        # Mode 3: `SSH_CONNECTION=1 agy acp --login` (OOB flow)
        if "--login" in args:
            app_data_dir = args[args.index("--app-data-dir") + 1]
            print("Visit https://accounts.example.test/oob?flow=ssh and paste code:", flush=True)
            code = sys.stdin.readline().strip()
            assert code == "oob-code-999", f"unexpected code {code}"
            tok_path = os.path.join(app_data_dir, "antigravity-oauth-token")
            with open(tok_path, "wb") as f:
                f.write(b'{"oauth":"written-by-agy-oob"}')
            sys.exit(0)

        # Mode 4: `agy acp` (desktop browser authenticate flow)
        app_data_dir = args[args.index("--app-data-dir") + 1] if "--app-data-dir" in args else os.environ.get("AGY_APP_DATA_DIR", ".")

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "authenticate":
                done = threading.Event()

                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        self.send_response(200)
                        self.end_headers()
                        self.wfile.write(b"ok")
                        done.set()
                    def log_message(self, *a):
                        pass

                srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
                port = srv.server_address[1]
                t = threading.Thread(target=srv.handle_request, daemon=True)
                t.start()

                redirect_uri = f"http://127.0.0.1:{port}/auth/callback"
                auth_url = f"https://accounts.example.test/oauth?redirect_uri={urllib.parse.quote(redirect_uri, safe='')}&state=xyz"
                opener = "open" if sys.platform == "darwin" else "xdg-open"
                subprocess.run([opener, auth_url], check=True)

                done.wait(timeout=10)
                srv.server_close()

                tok_path = os.path.join(app_data_dir, "antigravity-oauth-token")
                with open(tok_path, "wb") as f:
                    f.write(b'{"oauth":"written-by-agy-browser"}')
                send({"jsonrpc": "2.0", "id": mid, "result": {"authenticated": True}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyAuthScript, name: "fake-agy-auth", in: tmp)
        let managedRoot = tmp.appendingPathComponent("managed-agy", isDirectory: true)
        let managedPaths = AgyAuthPaths(rootDir: managedRoot)
        let authManager = AgyAuthManager(binary: fakeAgy.path, managedPaths: managedPaths)

        // 1. Desktop browser login: onAuthorizeURL simulates the user's browser completing loopback callback.
        let capturedURLBox = NIOLockedValueBox<URL?>(nil)
        let browserResult = try await authManager.loginWithBrowser(
            authorizeURLTimeoutMs: 10_000,
            completionTimeoutMs: 15_000
        ) { url in
            capturedURLBox.withLockedValue { $0 = url }
            // Simulate browser finishing OAuth redirect to agy's own loopback listener.
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
               let cbURL = URL(string: redirectRaw + "?code=ok&state=xyz") {
                if let (_, stream) = try? await URLSessionHTTPClient().stream(
                    url: cbURL,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: nil,
                    timeoutSeconds: 10
                ) {
                    do {
                        for try await _ in stream {}
                    } catch {}
                }
            }
        }
        #expect(capturedURLBox.withLockedValue({ $0 })?.absoluteString.contains("accounts.example.test/oauth") == true)
        #expect(browserResult.method == "oauth-personal")
        #expect(managedPaths.hasStoredCredentials())
        #expect(await authManager.authStatus(environment: ["HOME": tmp.path]).isAuthenticated)

        // 2. listModels via `agy models`
        let models = await authManager.listModels(timeoutMs: 10_000)
        #expect(models.map(\.id) == ["gemini-4-neon-high", "claude-opus-5-5-high"])
        #expect(models.first?.displayName == "Gemini 4 Neon (High)")

        // 3. queryUsage via `agy -p /usage --output-format json`
        let usage = try await authManager.queryUsage(timeoutMs: 10_000)
        #expect(usage.rawJSON["plan"] == .string("pro"))
        #expect(usage.rawJSON["remainingPercent"] == .int(87))

        // 4. logout wipes managed directory cleanly
        let removed = try await authManager.logout()
        #expect(removed)
        #expect(!managedPaths.hasStoredCredentials())

        // 5. OOB login fallback (`SSH_CONNECTION=1 agy acp --login`)
        #expect(AgyAuthManager.shouldUseOOBLogin(environment: ["SSH_CONNECTION": "1.2.3.4 1234 5.6.7.8 22"]))
        let pendingOOB = try await authManager.startOOBLogin(timeoutMs: 10_000)
        #expect(pendingOOB.authorizeURL.absoluteString.contains("accounts.example.test/oob"))
        let oobResult = try await authManager.submitOOBCode(loginId: pendingOOB.loginId, code: "oob-code-999", timeoutMs: 10_000)
        #expect(oobResult.method == "oob")
        #expect(managedPaths.hasStoredCredentials())
    }

    // MARK: - ClaudeCodeDriver & CodexDriver

    @Test("ClaudeCodeDriver streams NDJSON events and injects MCP loopback config")
    func claudeCodeDriver() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-claude-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeClaudeScript = """
        #!\(python)
        import json, sys
        args = sys.argv[1:]
        mcp_path = args[args.index("--mcp-config") + 1]
        with open(mcp_path) as f:
            cfg = json.load(f)
        assert "host" in cfg["mcpServers"]
        assert "--" in args, "missing -- separator before prompt"
        prompt_text = args[args.index("--") + 1]
        model = args[args.index("--model") + 1] if "--model" in args else "default"
        print(json.dumps({"type": "system", "subtype": "init", "session_id": "cc-sess-99"}))
        print(json.dumps({"type": "stream_event", "event": {"type": "message_start"}}))
        print(json.dumps({"type": "stream_event", "event": {"delta": {"type": "text_delta", "text": f"Hello from {model} ({prompt_text}) "}}}))
        print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "duplicate-should-skip"}, {"type": "tool_use", "id": "t1", "name": "ping", "input": {}}]}}))
        print(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "pong"}]}}))
        print(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "Second-turn-reply"}]}}))
        print(json.dumps({"type": "result", "is_error": False, "usage": {"input_tokens": 5, "output_tokens": 4}, "total_cost_usd": 0.001}))
        """
        let fakeClaude = try writeExecutableScript(fakeClaudeScript, name: "fake-claude", in: tmp)

        let driver = ClaudeCodeDriver(config: ClaudeCodeDriverConfig(binary: fakeClaude.path))
        #expect(await driver.isAvailable())
        let session = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "claude-sonnet-5"))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await ev in session.events { eventsBox.withLockedValue { $0.append(ev) } }
            } catch {}
        }

        // Dash-prefixed prompt must pass through `--` cleanly without being parsed as a CLI flag.
        try await session.sendPrompt("-flag-like-prompt")
        #expect(await session.runtimeSessionId == "cc-sess-99")
        try await session.setModel("claude-opus-4-8")
        try await session.sendPrompt("Again")
        await session.close()
        await consumer.value

        let text = eventsBox.withLockedValue { $0 }.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(text.contains("Hello from claude-sonnet-5 (-flag-like-prompt)"))
        #expect(!text.contains("duplicate-should-skip"))
        #expect(text.contains("Second-turn-reply"))
        #expect(text.contains("Hello from claude-opus-4-8 (Again)"))
    }

    @Test("CodexDriver streams JSONL events and injects MCP loopback config")
    func codexDriver() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-codex-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeCodexScript = """
        #!\(python)
        import json, os, sys
        args = sys.argv[1:]
        assert "exec" in args and "--json" in args and "--" in args
        assert os.environ.get("KWWK_CODEX_MCP_BEARER_TOKEN"), "bearer token env missing"
        print(json.dumps({"type": "thread.started", "thread_id": "codex-thr-7"}))
        print(json.dumps({"type": "item.completed", "item": {"type": "reasoning", "text": "thinking"}}))
        print(json.dumps({"type": "item.completed", "item": {"type": "agent_message", "text": "Codex reply ok"}}))
        print(json.dumps({"type": "turn.completed", "usage": {"input_tokens": 9, "output_tokens": 3}}))
        """
        let fakeCodex = try writeExecutableScript(fakeCodexScript, name: "fake-codex", in: tmp)

        let driver = CodexDriver(config: CodexDriverConfig(binary: fakeCodex.path))
        #expect(await driver.isAvailable())
        let session = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "gpt-5.4"))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await ev in session.events { eventsBox.withLockedValue { $0.append(ev) } }
            } catch {}
        }

        try await session.sendPrompt("Run check")
        #expect(await session.runtimeSessionId == "codex-thr-7")
        await session.close()
        await consumer.value

        let events = eventsBox.withLockedValue { $0 }
        #expect(events.contains(where: { if case .thinkingDelta("thinking") = $0 { return true }; return false }))
        #expect(events.contains(where: { if case .textDelta("Codex reply ok") = $0 { return true }; return false }))
    }

    @Test("AgyDriver writes env-var Stop hook and skills into isolated temp geminiDir/config (zero workspace pollution, zero plaintext token), and explicit hooksConfigPath merges safely")
    func agyStopHookSchemaAndIsolatedWorkspace() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-hooks-\(UUID().uuidString.lowercased())", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let skillsSrc = tmp.appendingPathComponent("skills-src", isDirectory: true)
        let skillOne = skillsSrc.appendingPathComponent("my-skill", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: skillOne, withIntermediateDirectories: true)
        try "---\nname: my-skill\ndescription: demo\n---\nBody".write(
            to: skillOne.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        defer { try? fm.removeItem(at: tmp) }

        // Verify schema helper uses env vars with zero plaintext bearer token on disk.
        let built = AgyDriver.buildStopHooksJSON()
        guard case .object(let top) = built,
              case .object(let hookObj)? = top[AgyDriver.stopHookEntryKey],
              case .array(let stopHandlers)? = hookObj["Stop"],
              case .object(let firstHandler)? = stopHandlers.first,
              case .string(let cmd)? = firstHandler["command"] else {
            Issue.record("buildStopHooksJSON did not match Antigravity flat Stop schema: \(built)")
            return
        }
        #expect(top["hooks"] == nil)
        #expect(firstHandler["type"] == .string("command"))
        #expect(cmd.contains("$KWWK_AGY_STOP_CALLBACK_URL"))
        #expect(cmd.contains("$KWWK_AGY_STOP_CALLBACK_TOKEN"))
        #expect(cmd.contains("--data-binary @-"))
        #expect(cmd.contains("printf '{}'"))

        // Verify fullyIdle parser.
        #expect(AgyDriver.parseStopHookFullyIdle(from: Data(#"{"fullyIdle":false}"#.utf8)) == false)
        #expect(AgyDriver.parseStopHookFullyIdle(from: Data(#"{"fullyIdle":true}"#.utf8)) == true)
        #expect(AgyDriver.parseStopHookFullyIdle(from: Data(#"{"event":"Stop"}"#.utf8)) == true)
        #expect(AgyDriver.parseStopHookFullyIdle(from: Data()) == true)

        let envDump = tmp.appendingPathComponent("env.json")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys, urllib.request

        with open(\(String(reflecting: envDump.path)), "w") as f:
            json.dump({
                "gemini_dir": os.environ.get("GEMINI_CLI_HOME"),
                "hooks_file": os.environ.get("KWWK_AGY_HOOKS_FILE"),
                "token": os.environ.get("KWWK_AGY_STOP_CALLBACK_TOKEN"),
                "args": sys.argv[1:],
            }, f)

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        def post_stop(payload):
            url = os.environ["KWWK_AGY_STOP_CALLBACK_URL"]
            tok = os.environ["KWWK_AGY_STOP_CALLBACK_TOKEN"]
            req = urllib.request.Request(
                url,
                data=json.dumps(payload).encode("utf-8"),
                headers={"Authorization": f"Bearer {tok}", "Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                resp.read()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s1", "modelId": "gemini-4-neon-high"}})
            elif method == "session/prompt":
                text = " ".join(p.get("text", "") for p in params.get("prompt", []) if p.get("type") == "text")
                if "NO_HOOK" in text:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                elif "BUSY_THEN_IDLE" in text:
                    post_stop({"fullyIdle": False, "terminationReason": "NO_TOOL_CALL"})
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                elif "SEND_IDLE" in text:
                    post_stop({"fullyIdle": True, "terminationReason": "NO_TOOL_CALL"})
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-hooks", in: tmp)

        // Part A: Default ephemeral temp geminiDir (no hooksConfigPath, no geminiDir):
        // MUST NOT create `<workspace>/.agent/` at all, and MUST clean up temp dir on close!
        let defaultDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: true,
            materializeSkills: true,
            stopHookGraceSeconds: 0.15
        ))
        let defaultSession = try await defaultDriver.openSession(RuntimeSessionConfig(
            cwd: workspace.path,
            model: "gemini-4-neon-high",
            skillDirectories: [skillsSrc.path]
        ))

        // Workspace stays completely clean (zero `.agent/` directory).
        #expect(!fm.fileExists(atPath: workspace.appendingPathComponent(".agent").path))

        let dumped = try JSONSerialization.jsonObject(with: try Data(contentsOf: envDump)) as? [String: Any]
        let isolatedGemini = try #require(dumped?["gemini_dir"] as? String)
        let hooksFilePath = try #require(dumped?["hooks_file"] as? String)
        let liveToken = try #require(dumped?["token"] as? String)
        #expect(hooksFilePath == URL(fileURLWithPath: isolatedGemini).appendingPathComponent("config/hooks.json").path)
        // Skills were materialized inside `<isolatedGemini>/config/skills/my-skill/SKILL.md`.
        #expect(fm.fileExists(atPath: URL(fileURLWithPath: isolatedGemini).appendingPathComponent("config/skills/my-skill/SKILL.md").path))
        // `hooks.json` on disk MUST NOT contain the plaintext bearer token!
        let hooksRawText = try String(contentsOfFile: hooksFilePath, encoding: .utf8)
        #expect(!hooksRawText.contains(liveToken))
        #expect(hooksRawText.contains("$KWWK_AGY_STOP_CALLBACK_TOKEN"))

        // 1. Missing Stop hook fails open after grace window instead of deadlocking forever.
        try await defaultSession.sendPrompt("NO_HOOK")
        try? await Task.sleep(nanoseconds: 250_000_000)
        let idleAfterGrace = await defaultSession.idleCheck()
        #expect(idleAfterGrace.isIdle)
        #expect(idleAfterGrace.stopHookIdle == true)

        // 2. Explicit fullyIdle=false keeps session busy even past grace window until fullyIdle=true arrives.
        try await defaultSession.sendPrompt("BUSY_THEN_IDLE")
        try? await Task.sleep(nanoseconds: 250_000_000)
        let stillBusy = await defaultSession.idleCheck()
        #expect(!stillBusy.isIdle)
        #expect(stillBusy.stopHookIdle == false)
        #expect(stillBusy.detail == "awaiting_stop_hook")

        // 3. Subsequent fullyIdle=true releases idleCheck immediately.
        try await defaultSession.sendPrompt("SEND_IDLE")
        let idleNow = await defaultSession.idleCheck()
        #expect(idleNow.isIdle)
        #expect(idleNow.stopHookIdle == true)

        await defaultSession.close()
        // Ephemeral temp dir is removed cleanly on close.
        #expect(!fm.fileExists(atPath: isolatedGemini))

        // Part B: Explicit `hooksConfigPath` merges pre-existing user hooks and removes only kwwk-stop on close.
        let explicitHooksURL = tmp.appendingPathComponent("custom-hooks/hooks.json")
        try fm.createDirectory(at: explicitHooksURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let userHooks = """
        {
          "user-lint": {
            "PostToolUse": [
              {
                "matcher": "run_command",
                "hooks": [
                  { "type": "command", "command": "echo lint" }
                ]
              }
            ]
          }
        }
        """
        try userHooks.write(to: explicitHooksURL, atomically: true, encoding: .utf8)
        let explicitDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: true,
            hooksConfigPath: explicitHooksURL,
            materializeSkills: false
        ))
        let explicitSession = try await explicitDriver.openSession(RuntimeSessionConfig(
            cwd: workspace.path,
            model: "gemini-4-neon-high"
        ))
        let merged = try JSONSerialization.jsonObject(with: try Data(contentsOf: explicitHooksURL)) as? [String: Any]
        #expect(merged?["user-lint"] != nil)
        #expect(merged?[AgyDriver.stopHookEntryKey] != nil)
        await explicitSession.close()
        let cleaned = try JSONSerialization.jsonObject(with: try Data(contentsOf: explicitHooksURL)) as? [String: Any]
        #expect(cleaned?["user-lint"] != nil)
        #expect(cleaned?[AgyDriver.stopHookEntryKey] == nil)
    }

    @Test("AgySkillsMaterializer re-materializes nested subdirectories and safely unlinks symlinks")
    func agySkillsMaterializerNestedSubdirectories() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-skills-nested-\(UUID().uuidString.lowercased())", isDirectory: true)
        let fm = FileManager.default
        let externalStore = tmp.appendingPathComponent("external-skills", isDirectory: true)
        let skillSrc = externalStore.appendingPathComponent("airbuild-pocketjs-development", isDirectory: true)
        let previewDir = skillSrc.appendingPathComponent("assets/preview", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let outsideTarget = tmp.appendingPathComponent("outside-target", isDirectory: true)
        try fm.createDirectory(at: previewDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideTarget, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        try "# PocketJS".write(to: skillSrc.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        try "version: 1".write(to: skillSrc.appendingPathComponent("assets/airbuild.yaml"), atomically: true, encoding: .utf8)
        try "<html></html>".write(to: previewDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try "keep-me".write(to: outsideTarget.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)

        let materializer = AgySkillsMaterializer()
        let source = AgySkillSource(name: "airbuild-pocketjs-development", sourceDirectory: skillSrc)

        // First materialization creates nested assets/preview tree.
        let r1 = try materializer.materialize(skills: [source], cwd: workspace)
        #expect(r1.materialized == ["airbuild-pocketjs-development"])

        // Second materialization must cleanly remove and rebuild nested subdirectories.
        let r2 = try materializer.materialize(skills: [source], cwd: workspace)
        #expect(r2.materialized == ["airbuild-pocketjs-development"])
        #expect(fm.fileExists(atPath: workspace.appendingPathComponent(".agent/skills/airbuild-pocketjs-development/assets/preview/index.html").path))

        // removeEntryRecursively on a symlink to a directory must unlink the symlink without deleting the target.
        let linkURL = workspace.appendingPathComponent("symlink-to-outside")
        try fm.createSymbolicLink(at: linkURL, withDestinationURL: outsideTarget)
        try AgySkillsMaterializer.removeEntryRecursively(at: linkURL)
        #expect(!fm.fileExists(atPath: linkURL.path))
        #expect(fm.fileExists(atPath: outsideTarget.appendingPathComponent("secret.txt").path))
    }

    // MARK: - ACP Stall Timeout, Zombie Eviction, No-Replay, Stderr Tail, Tool Accounting & Canonical Names

    @Test("ACPDriverConfig defaults stall timeout to 300s and honors ACP_STALL_MS override")
    func acpDefaultStallTimeoutAndEnvOverride() {
        #expect(ACPDriverConfig.resolveDefaultStallMs(environment: [:]) == 300_000)
        #expect(ACPDriverConfig.resolveDefaultStallMs(environment: ["ACP_STALL_MS": "45000"]) == 45_000)
        #expect(ACPDriverConfig.resolveDefaultStallMs(environment: ["ACP_STALL_MS": "0"]) == 300_000)
        #expect(ACPDriverConfig.resolveDefaultStallMs(environment: ["ACP_STALL_MS": "-50"]) == 300_000)
        #expect(ACPDriverConfig.resolveDefaultStallMs(environment: ["ACP_STALL_MS": "not-a-number"]) == 300_000)
    }

    @Test("ACPClient.parseSessionUpdates canonicalizes tool names, handles terminal tool_call, and treats cancelled/canceled as terminal")
    func acpSessionUpdateParsingAndCanonicalToolNames() {
        // 1. Prefer `name` before `title`.
        let preferName = ACPClient.parseSessionUpdates(.object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-1"),
                "name": .string("host_send_message"),
                "title": .string("MCP Tool ignored_title"),
                "rawInput": .object(["text": .string("hi")]),
            ]),
        ]))
        #expect(preferName == [
            .toolCallStart(id: "tc-1", name: "host_send_message", arguments: .object(["text": .string("hi")])),
        ])

        // 2. Strip `"MCP Tool "` prefix when only `title` (or empty `name`) is supplied.
        let stripPrefixStart = ACPClient.parseSessionUpdates(.object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-2"),
                "name": .string(""),
                "title": .string("MCP Tool host_read_message"),
            ]),
        ]))
        #expect(stripPrefixStart == [
            .toolCallStart(id: "tc-2", name: "host_read_message", arguments: .object([:])),
        ])

        let stripPrefixEnd = ACPClient.parseSessionUpdates(.object([
            "update": .object([
                "sessionUpdate": .string("tool_call_update"),
                "toolCallId": .string("tc-2"),
                "title": .string("MCP Tool host_read_message"),
                "status": .string("completed"),
                "rawOutput": .string("ok"),
            ]),
        ]))
        #expect(stripPrefixEnd == [
            .toolCallEnd(id: "tc-2", name: "host_read_message", output: "ok", images: [], isError: false),
        ])

        // 3. Initial terminal `tool_call` emits paired start + end so it never leaks as active.
        let terminalStart = ACPClient.parseSessionUpdates(.object([
            "update": .object([
                "sessionUpdate": .string("tool_call"),
                "toolCallId": .string("tc-3"),
                "title": .string("MCP Tool quick_tool"),
                "status": .string("completed"),
                "rawOutput": .string("instant"),
            ]),
        ]))
        #expect(terminalStart == [
            .toolCallStart(id: "tc-3", name: "quick_tool", arguments: .object([:])),
            .toolCallEnd(id: "tc-3", name: "quick_tool", output: "instant", images: [], isError: false),
        ])

        // 4. `cancelled` and `canceled` in `tool_call_update` are treated as terminal end events.
        for status in ["cancelled", "canceled"] {
            let cancelled = ACPClient.parseSessionUpdates(.object([
                "update": .object([
                    "sessionUpdate": .string("tool_call_update"),
                    "toolCallId": .string("tc-\(status)"),
                    "title": .string("MCP Tool slow_op"),
                    "status": .string(status),
                ]),
            ]))
            #expect(cancelled == [
                .toolCallEnd(id: "tc-\(status)", name: "slow_op", output: "", images: [], isError: true),
            ])
        }

        // 5. Missing or empty `toolCallId` on `tool_call` gets the synthetic prefix.
        for missingIdUpdate: [String: JSONValue] in [
            ["sessionUpdate": .string("tool_call"), "name": .string("anon_tool")],
            ["sessionUpdate": .string("tool_call"), "toolCallId": .string(""), "name": .string("anon_tool")],
            ["sessionUpdate": .string("tool_call"), "toolCallId": .string("   "), "name": .string("anon_tool")],
        ] {
            let parsed = ACPClient.parseSessionUpdates(.object(["update": .object(missingIdUpdate)]))
            #expect(parsed.count == 1)
            if case .toolCallStart(let id, let name, _) = parsed.first {
                #expect(id.hasPrefix(ACPClient.syntheticToolCallIDPrefix))
                #expect(name == "anon_tool")
            } else {
                Issue.record("Expected synthetic .toolCallStart, got \(parsed)")
            }
        }
    }

    @Test("ACPRuntimeSession.formatStderrTail redacts credentials BEFORE truncating at maxChars boundary")
    func acpFormatStderrTailRedactsBeforeTruncating() throws {
        // 1. All supported credential shapes are redacted while normal diagnostics remain intact.
        let sample = """
        ERR_DIAG: MODEL_CAPACITY_EXHAUSTED retry=3
        Authorization: Bearer tok_loopback_secret_alpha_12345
        Authorization: Bearer tok_url%2Fencoded%2Bsecret%3D%3D
        Authorization: Basic dXNlcjpzdXBlcl9zZWNyZXQ=
        authorization: basic dXNlcjp1cmxfZW5jb2RlZCUzRA==
        x-api-key: hdr_x_api_key_secret_90001
        X-Goog-Api-Key: hdr_x_goog_key_secret_90002
        {"authorization":"Bearer json_auth_secret_67890","api_key":"sk_json_key_11111","access_token":"ya29.a0AfSecretAccessToken22222","refresh_token":"1//0gSecretRefreshToken33333"}
        {"body":"{\\"api_key\\":\\"esc_api_key_11\\",\\"access_token\\":\\"esc_access_22\\",\\"refresh_token\\":\\"esc_refresh_33\\",\\"client_secret\\":\\"esc_client_44\\",\\"token\\":\\"esc_tok_55\\",\\"secret\\":\\"esc_sec_66\\",\\"password\\":\\"esc_pw_77\\"}"}
        GET https://example.test/v1?key=AIzaSyQueryKeySecret44444&token=query_tok_secret_55555&alt=json
        GEMINI_API_KEY=env_secret_66666 raw_oauth=ya29.StandaloneOAuth77777 raw_refresh=1//0gStandaloneRefresh88888
        bare_google AIzaSyD1234567890abcdefghijklmnopqrstuv
        bare_sk sk-proj-1234567890abcdefghijklmnop
        bare_ghp ghp_1234567890abcdefghij1234567890
        bare_pat github_pat_11ABCDEFG0123456789_abcdefg123
        bare_jwt eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c
        benign_slug=disk-something-very-long-identifier-1234567890 {"input_tokens": 42}
        """
        let redacted = try #require(ACPRuntimeSession.formatStderrTail(sample, maxChars: 4_000))
        #expect(redacted.contains("MODEL_CAPACITY_EXHAUSTED retry=3"))
        #expect(redacted.contains("&alt=json"))
        #expect(redacted.contains("disk-something-very-long-identifier-1234567890"))
        #expect(redacted.contains("{\"input_tokens\": 42}"))
        for secret in [
            "tok_loopback_secret_alpha_12345",
            "tok_url%2Fencoded%2Bsecret%3D%3D",
            "encoded%2Bsecret",
            "dXNlcjpzdXBlcl9zZWNyZXQ",
            "dXNlcjp1cmxfZW5jb2RlZCUzRA",
            "hdr_x_api_key_secret_90001",
            "hdr_x_goog_key_secret_90002",
            "json_auth_secret_67890",
            "sk_json_key_11111",
            "ya29.a0AfSecretAccessToken22222",
            "a0AfSecretAccessToken22222",
            "1//0gSecretRefreshToken33333",
            "0gSecretRefreshToken33333",
            "esc_api_key_11",
            "esc_access_22",
            "esc_refresh_33",
            "esc_client_44",
            "esc_tok_55",
            "esc_sec_66",
            "esc_pw_77",
            "AIzaSyQueryKeySecret44444",
            "query_tok_secret_55555",
            "env_secret_66666",
            "ya29.StandaloneOAuth77777",
            "StandaloneOAuth77777",
            "1//0gStandaloneRefresh88888",
            "0gStandaloneRefresh88888",
            "AIzaSyD1234567890abcdefghijklmnopqrstuv",
            "sk-proj-1234567890abcdefghijklmnop",
            "ghp_1234567890abcdefghij1234567890",
            "github_pat_11ABCDEFG0123456789_abcdefg123",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9",
            "SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
        ] {
            #expect(!redacted.contains(secret), "Secret leaked into stderr tail: \(secret)")
        }

        // 2. Boundary cases: place each credential right across the 1000-char suffix cut
        // so truncating BEFORE redacting would slice off the prefix ("Bearer ", "ya29.",
        // "\"access_token\":\"", "x-api-key: ", etc.) and leak raw secret bytes.
        let boundaryCases: [(label: String, secretPrefix: String, secretBody: String)] = [
            ("bearer", "Authorization: Bearer ", "BOUNDARY_BEARER_SECRET_XYZ987654321"),
            ("url_encoded_bearer", "Authorization: Bearer ", "BOUNDARY_URL%2FBEARER%2BSECRET%3D%3D"),
            ("basic_auth", "Authorization: Basic ", "Qk9VTkRBUllfQkFTSUNfU0VDUkVU"),
            ("x_api_key", "x-api-key: ", "BOUNDARY_X_API_KEY_SECRET_123456"),
            ("escaped_json", "{\\\"api_key\\\":\\\"", "BOUNDARY_ESCAPED_JSON_SECRET_789\\\"}"),
            ("ya29", "ya29.", "BOUNDARY_YA29_SECRET_ABC123456789"),
            ("json_access_token", "{\"access_token\":\"", "BOUNDARY_JSON_ACCESS_SECRET_LMN456789\"}"),
            ("refresh_token", "1//", "BOUNDARY_REFRESH_SECRET_QRS654321"),
        ]
        for item in boundaryCases {
            let maxChars = 1_000
            // Place the secret so `raw.suffix(maxChars)` cuts right through `secretPrefix`
            // (keeping only its final 1 character plus all of `secretBody`).
            let trailingPadding = String(repeating: "z", count: maxChars - item.secretBody.count - 2)
            let leadingPadding = String(repeating: "a", count: 300) + "\n"
            let raw = leadingPadding + item.secretPrefix + item.secretBody + "\n" + trailingPadding
            #expect(!String(raw.suffix(maxChars)).contains(item.secretPrefix), "\(item.label): test setup must straddle the suffix boundary")
            let formatted = try #require(ACPRuntimeSession.formatStderrTail(raw, maxChars: maxChars))
            #expect(formatted.hasPrefix("…"), "\(item.label): expected truncation ellipsis")
            #expect(formatted.count <= maxChars + 1, "\(item.label): exceeded maxChars + ellipsis")
            let rawSecretCore = item.secretBody
                .replacingOccurrences(of: "\\\"}", with: "")
                .replacingOccurrences(of: "\"}", with: "")
            #expect(!formatted.contains(rawSecretCore), "\(item.label): secret leaked across truncation boundary!")
            #expect(formatted.contains("[redacted]"), "\(item.label): expected redaction marker")
        }
    }

    @Test("ACPRuntimeSession evicts zombie client on exhausted stall, preserves stderrTail, skips replay after tool calls, and reconnects on next turn")
    func acpStallZombieEvictionNoReplayAfterToolAndStderrTail() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-acp-stall-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let stateFile = tmp.appendingPathComponent("state.json")
        let fakeACPScript = """
        #!\(python)
        import json, os, sys, threading, time

        STATE_FILE = \(String(reflecting: stateFile.path))
        lock = threading.Lock()

        def update_state(fn):
            data = {"spawns": 0, "prompts": {}}
            if os.path.exists(STATE_FILE):
                with open(STATE_FILE) as f:
                    data = json.load(f)
            fn(data)
            with open(STATE_FILE, "w") as f:
                json.dump(data, f)
            return data

        update_state(lambda d: d.__setitem__("spawns", d["spawns"] + 1))

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def handle_prompt(mid, params):
            blocks = params.get("prompt") or []
            text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
            def bump(d):
                d["prompts"][text] = d["prompts"].get(text, 0) + 1
            update_state(bump)

            if text == "STALL_WITH_STDERR":
                sys.stderr.write("ERR_DIAG: MODEL_CAPACITY_EXHAUSTED retry=3\\n")
                sys.stderr.flush()
                time.sleep(30)
                return

            if text == "TOOL_THEN_STALL":
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {
                        "sessionUpdate": "tool_call",
                        "toolCallId": "tc-side-effect",
                        "title": "MCP Tool write_record",
                        "status": "in_progress",
                        "rawInput": {"id": 1}
                    }
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {
                        "sessionUpdate": "tool_call_update",
                        "toolCallId": "tc-side-effect",
                        "title": "MCP Tool write_record",
                        "status": "completed",
                        "rawOutput": "wrote"
                    }
                }})
                sys.stderr.write("ERR_AFTER_TOOL: upstream stream dropped\\n")
                sys.stderr.flush()
                time.sleep(30)
                return

            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Echo: {text}"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method in ("session/new", "session/resume", "session/load"):
                sid = params.get("sessionId") or "acp-sess-1"
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "modelId": "test-model"}})
            elif method == "session/prompt":
                threading.Thread(target=handle_prompt, args=(mid, params), daemon=True).start()
        """
        let fakeACP = try writeExecutableScript(fakeACPScript, name: "fake-acp-stall", in: tmp)

        // Part 1: Exhausted stall recovery preserves stderrTail, evicts zombie client, and lazily reconnects next turn.
        let driver0 = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeACP.path,
            defaultStallTimeoutMs: 400,
            maxStallRecoveries: 0
        ))
        let session0 = try await driver0.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "test-model"))
        let events0 = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer0 = Task {
            do {
                for try await ev in session0.events {
                    events0.withLockedValue { $0.append(ev) }
                }
            } catch {}
        }

        await #expect(throws: RuntimeError.stalled(timeoutMs: 400)) {
            try await session0.sendPrompt("STALL_WITH_STDERR")
        }

        let acpSession0 = try #require(session0 as? ACPRuntimeSession)
        #expect(acpSession0.lastStderrTail?.contains("MODEL_CAPACITY_EXHAUSTED retry=3") == true)

        // Next turn MUST lazily respawn and succeed (NOT fail with RuntimeError.sessionClosed!).
        try await session0.sendPrompt("RECOVERED_NEXT_TURN")
        await session0.close()
        await consumer0.value

        let recorded0 = events0.withLockedValue { $0 }
        let errors0 = recorded0.compactMap { if case .error(let msg) = $0 { return msg }; return nil }
        #expect(errors0.contains(where: { $0.contains("ACP stream stalled after 400ms") && $0.contains("MODEL_CAPACITY_EXHAUSTED retry=3") }))
        let text0 = recorded0.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(text0.contains("Echo: RECOVERED_NEXT_TURN"))

        // Part 2: Stall AFTER tool calls MUST NOT replay the prompt even when maxStallRecoveries > 0.
        try? fm.removeItem(at: stateFile)
        let driver2 = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeACP.path,
            defaultStallTimeoutMs: 400,
            maxStallRecoveries: 2
        ))
        let session2 = try await driver2.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "test-model"))
        let events2 = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer2 = Task {
            do {
                for try await ev in session2.events {
                    events2.withLockedValue { $0.append(ev) }
                }
            } catch {}
        }

        await #expect(throws: RuntimeError.stalled(timeoutMs: 400)) {
            try await session2.sendPrompt("TOOL_THEN_STALL")
        }

        // Verify prompt was sent strictly once (no side-effect replay).
        let state2 = try JSONSerialization.jsonObject(with: try Data(contentsOf: stateFile)) as? [String: Any]
        let prompts2 = state2?["prompts"] as? [String: Int] ?? [:]
        #expect(prompts2["TOOL_THEN_STALL"] == 1)

        // Subsequent prompt still recovers cleanly via lazy reconnect.
        try await session2.sendPrompt("AFTER_TOOL_STALL")
        await session2.close()
        await consumer2.value

        let recorded2 = events2.withLockedValue { $0 }
        #expect(recorded2.contains(where: {
            if case .toolCallStart(let id, let name, _) = $0 { return id == "tc-side-effect" && name == "write_record" }
            return false
        }))
        #expect(recorded2.contains(where: {
            if case .toolCallEnd(let id, let name, _, false) = $0 { return id == "tc-side-effect" && name == "write_record" }
            return false
        }))
        let errors2 = recorded2.compactMap { if case .error(let msg) = $0 { return msg }; return nil }
        #expect(errors2.contains(where: { $0.contains("skipping automatic replay") && $0.contains("ERR_AFTER_TOOL: upstream stream dropped") }))
        let text2 = recorded2.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(text2.contains("Echo: AFTER_TOOL_STALL"))
    }

    @Test("ACPRuntimeSession tracks activeToolCallIDs as a Set (duplicate updates, cancelled tools, terminal tool_call) and keeps watchdog alive during long host MCP calls")
    func acpActiveToolAccountingAndMCPActivityHeartbeat() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-acp-tools-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeACPScript = """
        #!\(python)
        import json, sys, threading, time, urllib.request

        lock = threading.Lock()
        mcp_info = {}

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def call_mcp(method, params=None):
            url = mcp_info["url"]
            headers = {"Content-Type": "application/json"}
            for h in mcp_info.get("headers", []):
                headers[h["name"]] = h["value"]
            payload = {"jsonrpc": "2.0", "id": 1, "method": method}
            if params is not None:
                payload["params"] = params
            req = urllib.request.Request(url, data=json.dumps(payload).encode(), headers=headers, method="POST")
            with urllib.request.urlopen(req, timeout=5) as resp:
                return json.loads(resp.read().decode())

        def handle_prompt(mid, params):
            blocks = params.get("prompt") or []
            text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")

            if text == "DUPLICATE_TERMINAL_CONCURRENT":
                # Start tcA and tcB; emit duplicate terminal updates for tcA; keep tcB running past stall timeout!
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tcA", "name": "fast_tool"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tcB", "name": "slow_tool"}
                }})
                for _ in range(2):
                    send({"jsonrpc": "2.0", "method": "session/update", "params": {
                        "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tcA", "name": "fast_tool", "status": "completed", "rawOutput": "okA"}
                    }})
                time.sleep(0.65)
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tcB", "name": "slow_tool", "status": "completed", "rawOutput": "okB"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "CONCURRENT_OK"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return

            if text == "CANCELLED_AND_TERMINAL_THEN_HANG":
                # Terminal tool_call + cancelled tool_call_update must leave zero active tool IDs so watchdog fires!
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tcTerm", "name": "instant_tool", "status": "completed", "rawOutput": "done"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tcCancel", "name": "cancel_tool", "status": "in_progress"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tcCancel", "name": "cancel_tool", "status": "cancelled"}
                }})
                time.sleep(30)
                return

            if text == "MISSING_ID_TOOL_THEN_HANG":
                # Non-terminal tool_call with omitted toolCallId gets synthetic ID and MUST NOT disarm watchdog.
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "name": "missing_id_tool", "status": "in_progress"}
                }})
                time.sleep(30)
                return

            if text == "OUT_OF_ORDER_TERMINAL_THEN_START_HANG":
                # Out-of-order terminal tool_call_update arrives before late non-terminal tool_call;
                # late start MUST NOT re-insert tcOOO into activeToolCallIDs so watchdog stays armed.
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call_update", "toolCallId": "tcOOO", "name": "ooo_tool", "status": "completed", "rawOutput": "done"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "tcOOO", "name": "ooo_tool", "status": "in_progress"}
                }})
                time.sleep(30)
                return

            if text == "LONG_MCP_WITHOUT_ACP_TOOL_CALL":
                # Invoke slow host MCP tool (> stallTimeoutMs) WITHOUT emitting any ACP tool_call notification.
                called = call_mcp("tools/call", {"name": "slow_host_op", "arguments": {}})
                tool_text = called["result"]["content"][0]["text"]
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"MCP_HEARTBEAT:{tool_text}"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method in ("session/new", "session/resume", "session/load"):
                servers = params.get("mcpServers") or []
                if servers:
                    mcp_info = servers[0]
                sid = params.get("sessionId") or "acp-tools-1"
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": sid, "modelId": "test-model"}})
            elif method == "session/prompt":
                threading.Thread(target=handle_prompt, args=(mid, params), daemon=True).start()
        """
        let fakeACP = try writeExecutableScript(fakeACPScript, name: "fake-acp-tools", in: tmp)

        let slowHostTool = AgentTool(
            name: "slow_host_op",
            label: "Slow Host Op",
            description: "Sleeps past ACP stall timeout",
            parameters: .object(["type": "object"])
        ) { _, _, _, _ in
            try? await Task.sleep(nanoseconds: 650_000_000)
            return AgentToolResult(content: [.text(TextContent(text: "slow-mcp-done"))])
        }

        let driver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeACP.path,
            defaultStallTimeoutMs: 350,
            maxStallRecoveries: 0
        ))
        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "test-model",
            tools: [slowHostTool]
        ))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let consumer = Task {
            do {
                for try await ev in session.events {
                    eventsBox.withLockedValue { $0.append(ev) }
                }
            } catch {}
        }

        // Case A: Duplicate terminal updates for tcA MUST NOT clear tcB from activeToolCallIDs.
        try await session.sendPrompt("DUPLICATE_TERMINAL_CONCURRENT")

        // Case C: Long host MCP tool keeps watchdog alive even without ACP tool_call notifications.
        try await session.sendPrompt("LONG_MCP_WITHOUT_ACP_TOOL_CALL")

        // Case B: Terminal initial tool_call + cancelled tool_call_update MUST NOT leak activeToolCallIDs.
        await #expect(throws: RuntimeError.stalled(timeoutMs: 350)) {
            try await session.sendPrompt("CANCELLED_AND_TERMINAL_THEN_HANG")
        }

        // Case D: Missing-id non-terminal tool_call MUST NOT leak a synthetic ID into activeToolCallIDs.
        await #expect(throws: RuntimeError.stalled(timeoutMs: 350)) {
            try await session.sendPrompt("MISSING_ID_TOOL_THEN_HANG")
        }

        // Case E: Out-of-order terminal update before late start MUST NOT re-insert into activeToolCallIDs.
        await #expect(throws: RuntimeError.stalled(timeoutMs: 350)) {
            try await session.sendPrompt("OUT_OF_ORDER_TERMINAL_THEN_START_HANG")
        }

        await session.close()
        await consumer.value

        let events = eventsBox.withLockedValue { $0 }
        let fullText = events.compactMap { if case .textDelta(let d) = $0 { return d }; return nil }.joined()
        #expect(fullText.contains("CONCURRENT_OK"))
        #expect(fullText.contains("MCP_HEARTBEAT:slow-mcp-done"))
    }

    @Test("AgyDriver omits --dangerously-skip-permissions by default and supports opting in plus --log-file")
    func agyDriverLaunchFlags() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-flags-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let argsDump = tmp.appendingPathComponent("args.json")
        let fakeAgyScript = """
        #!\(python)
        import json, sys

        with open(\(String(reflecting: argsDump.path)), "w") as f:
            json.dump(sys.argv[1:], f)

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "flags-1", "modelId": "gemini-4-neon-high"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-flags", in: tmp)

        // 1. Default AgyDriverConfig() conservatively defaults dangerouslySkipPermissions to false
        // and omits both --dangerously-skip-permissions and --log-file.
        #expect(AgyDriverConfig().dangerouslySkipPermissions == false)
        let defaultConfig = AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false
        )
        #expect(defaultConfig.dangerouslySkipPermissions == false)
        let defaultDriver = AgyDriver(config: defaultConfig)
        let defaultSession = try await defaultDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let defaultArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(defaultArgs.first == "acp")
        #expect(!defaultArgs.contains("--dangerously-skip-permissions"))
        #expect(!defaultArgs.contains("--log-file"))
        await defaultSession.close()

        // 2. Explicit dangerouslySkipPermissions: true + logFilePath passes both flags.
        let customLog = tmp.appendingPathComponent("agy-acp.log").path
        let optInConfig = AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            dangerouslySkipPermissions: true,
            logFilePath: customLog
        )
        #expect(optInConfig.dangerouslySkipPermissions == true)
        let optInSession = try await AgyDriver(config: optInConfig).openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let optInArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(optInArgs.first == "acp")
        #expect(optInArgs.contains("--dangerously-skip-permissions"))
        let logIdx = try #require(optInArgs.firstIndex(of: "--log-file"))
        #expect(optInArgs.indices.contains(logIdx + 1))
        #expect(optInArgs[logIdx + 1] == customLog)
        await optInSession.close()

        // 3. Explicit dangerouslySkipPermissions: false omits --dangerously-skip-permissions.
        let optOutConfig = AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            dangerouslySkipPermissions: false
        )
        #expect(optOutConfig.dangerouslySkipPermissions == false)
        let optOutSession = try await AgyDriver(config: optOutConfig).openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let optOutArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(!optOutArgs.contains("--dangerously-skip-permissions"))
        await optOutSession.close()

        // 4. Explicit permissionHandler also defaults dangerouslySkipPermissions to false, while
        // explicit permissionHandler + dangerouslySkipPermissions: true opts in.
        let handler: @Sendable (ACPRequestPermissionParams) async -> ACPPermissionOutcome = { _ in .cancelled }
        let noHandlerConfig = AgyDriverConfig(binary: fakeAgy.path)
        #expect(noHandlerConfig.dangerouslySkipPermissions == false)

        let withHandlerConfig = AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            permissionHandler: handler
        )
        #expect(withHandlerConfig.dangerouslySkipPermissions == false)
        let withHandlerSession = try await AgyDriver(config: withHandlerConfig).openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let withHandlerArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(!withHandlerArgs.contains("--dangerously-skip-permissions"))
        await withHandlerSession.close()

        let withHandlerAndOverrideConfig = AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            permissionHandler: handler,
            dangerouslySkipPermissions: true
        )
        #expect(withHandlerAndOverrideConfig.dangerouslySkipPermissions == true)
        let withOverrideSession = try await AgyDriver(config: withHandlerAndOverrideConfig).openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let withOverrideArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(withOverrideArgs.contains("--dangerously-skip-permissions"))
        await withOverrideSession.close()

        // 5. `--log-file=<path>` in driverConfig.extraArgs or sessionConfig.extraArgs is NOT duplicated.
        let equalsLogArg = "--log-file=\(tmp.appendingPathComponent("override.log").path)"
        let equalsDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            extraArgs: [equalsLogArg],
            wireStopHook: false,
            materializeSkills: false,
            logFilePath: customLog
        ))
        let equalsSession = try await equalsDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        let equalsArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(equalsArgs.filter { $0 == "--log-file" || $0.hasPrefix("--log-file=") } == [equalsLogArg])
        await equalsSession.close()

        let sessionEqualsDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            logFilePath: customLog
        ))
        let sessionEqualsSession = try await sessionEqualsDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            extraArgs: [equalsLogArg]
        ))
        let sessionEqualsArgs = try JSONDecoder().decode([String].self, from: try Data(contentsOf: argsDump))
        #expect(sessionEqualsArgs.filter { $0 == "--log-file" || $0.hasPrefix("--log-file=") } == [equalsLogArg])
        await sessionEqualsSession.close()
    }

    @Test("ACPDriver strips driverConfig.envRemovals even when passed in sessionConfig.environment, including GOOGLE_CLOUD_PROJECT")
    func acpDriverEnforcesEnvRemovalsOverSessionEnvironment() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-env-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import json, os, sys

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "env-check-1", "modelId": "gemini-4-neon-high"}})
            elif method == "session/prompt":
                leaked = [k for k in ("GEMINI_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_CLOUD_PROJECT", "AGY_ADC_AUTH") if k in os.environ]
                kept = os.environ.get("CUSTOM_SAFE_ENV", "")
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": json.dumps({"leaked": leaked, "kept": kept})}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-env", in: tmp)

        #expect(AgyAuthManager.conflictingAuthEnvKeys.contains("GOOGLE_CLOUD_PROJECT"))
        #expect(AgyAuthManager.conflictingAuthEnvKeys.contains("GEMINI_API_KEY"))
        #expect(AgyAuthManager.conflictingAuthEnvKeys.contains("GOOGLE_APPLICATION_CREDENTIALS"))
        #expect(AgyAuthManager.conflictingAuthEnvKeys.contains("AGY_ADC_AUTH"))

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false
        ))
        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            environment: [
                "GEMINI_API_KEY": "should-be-stripped",
                "GOOGLE_APPLICATION_CREDENTIALS": "/tmp/should-be-stripped.json",
                "GOOGLE_CLOUD_PROJECT": "should-be-stripped-project",
                "AGY_ADC_AUTH": "1",
                "CUSTOM_SAFE_ENV": "preserved-value",
            ]
        ))

        let outputBox = NIOLockedValueBox<String>("")
        let consumer = Task {
            do {
                for try await ev in session.events {
                    if case .textDelta(let d) = ev {
                        outputBox.withLockedValue { $0 += d }
                    }
                }
            } catch {}
        }

        try await session.sendPrompt("check env")
        await session.close()
        await consumer.value

        let parsed = try JSONDecoder().decode(JSONValue.self, from: Data(outputBox.withLockedValue({ $0 }).utf8))
        #expect(parsed["leaked"] == .array([]))
        #expect(parsed["kept"] == .string("preserved-value"))
    }

    @Test("AgyAuthManager browser shim captures URL past flags and queryUsage surfaces CancellationError when cancelled")
    func agyBrowserShimFlagsAndQueryUsageCancellation() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-polish-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeAgyScript = """
        #!\(python)
        import http.server, json, os, subprocess, sys, threading, time

        args = sys.argv[1:]
        if "-p" in args and "/usage" in args:
            time.sleep(30)
            sys.exit(0)

        app_data_dir = args[args.index("--app-data-dir") + 1]

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "authenticate":
                done = threading.Event()
                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        self.send_response(200)
                        self.end_headers()
                        self.wfile.write(b"ok")
                        done.set()
                    def log_message(self, *a): pass
                srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
                port = srv.server_address[1]
                t = threading.Thread(target=srv.handle_request, daemon=True)
                t.start()
                auth_url = f"https://accounts.example.test/flags-oauth?redirect_uri=http://127.0.0.1:{port}/cb"
                # Pass leading flags before URL to verify shim scans "$@" for http(s)://
                subprocess.Popen(["open", "-g", "--background", auth_url])
                done.wait(timeout=10)
                srv.server_close()
                with open(os.path.join(app_data_dir, "antigravity-oauth-token"), "wb") as f:
                    f.write(b'{"oauth":"ok"}')
                send({"jsonrpc": "2.0", "id": mid, "result": {"authenticated": True}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-polish", in: tmp)
        let managedPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("managed", isDirectory: true))
        let authManager = AgyAuthManager(binary: fakeAgy.path, managedPaths: managedPaths)

        let capturedURLBox = NIOLockedValueBox<URL?>(nil)
        _ = try await authManager.loginWithBrowser(
            authorizeURLTimeoutMs: 10_000,
            completionTimeoutMs: 15_000
        ) { url in
            capturedURLBox.withLockedValue { $0 = url }
            if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let redirectRaw = comps.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
               let cbURL = URL(string: redirectRaw + "?code=ok") {
                if let (_, stream) = try? await URLSessionHTTPClient().stream(
                    url: cbURL,
                    method: "GET",
                    headers: [:],
                    body: nil,
                    cancellation: nil,
                    timeoutSeconds: 10
                ) {
                    do { for try await _ in stream {} } catch {}
                }
            }
        }
        #expect(capturedURLBox.withLockedValue({ $0 })?.absoluteString.contains("accounts.example.test/flags-oauth") == true)

        // Cancelling queryUsage must throw CancellationError, not RuntimeError.timeout.
        let usageTask = Task {
            try await authManager.queryUsage(timeoutMs: 10_000)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        usageTask.cancel()
        do {
            _ = try await usageTask.value
            Issue.record("expected CancellationError from cancelled queryUsage")
        } catch is CancellationError {
            // Expected!
        } catch {
            Issue.record("expected CancellationError, got \(error)")
        }
    }

    // MARK: - Headless AgyDriver SSH_CONNECTION suppression, connect timeouts, and ACP auth error classification

    @Test("AgyDriver injects SSH_CONNECTION=1 by default for headless auth and allows explicit opt-in interactive browser auth")
    func agyHeadlessAuthSuppressionAndOptIn() async throws {
        guard let python = Self.pythonPath else { return }

        // 1. Default config & deterministic environment resolution helper.
        #expect(AgyDriverConfig().allowInteractiveBrowserAuth == false)
        #expect(
            AgyDriver.resolveHeadlessAuthEnvironment(
                allowInteractiveBrowserAuth: false,
                sessionEnvironment: [:],
                processEnvironment: [:]
            ) == ["SSH_CONNECTION": "1"]
        )
        #expect(
            AgyDriver.resolveHeadlessAuthEnvironment(
                allowInteractiveBrowserAuth: false,
                sessionEnvironment: ["SSH_CONNECTION": "   "],
                processEnvironment: [:]
            ) == ["SSH_CONNECTION": "1"]
        )
        #expect(
            AgyDriver.resolveHeadlessAuthEnvironment(
                allowInteractiveBrowserAuth: false,
                sessionEnvironment: ["SSH_CONNECTION": "10.0.0.1 1234 10.0.0.2 22"],
                processEnvironment: [:]
            ).isEmpty
        )
        #expect(
            AgyDriver.resolveHeadlessAuthEnvironment(
                allowInteractiveBrowserAuth: false,
                sessionEnvironment: [:],
                processEnvironment: ["SSH_CONNECTION": "10.0.0.1 1234 10.0.0.2 22"]
            ).isEmpty
        )
        #expect(
            AgyDriver.resolveHeadlessAuthEnvironment(
                allowInteractiveBrowserAuth: true,
                sessionEnvironment: [:],
                processEnvironment: [:]
            ).isEmpty
        )

        // 2. End-to-end subprocess environment verification.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-ssh-env-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let envDump = tmp.appendingPathComponent("ssh_env.json")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys

        with open(\(String(reflecting: envDump.path)), "w") as f:
            json.dump({"ssh_connection": os.environ.get("SSH_CONNECTION")}, f)

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "protocolVersion": 1,
                        "authMethods": [{"id": "oauth-personal"}],
                    },
                })
            elif method == "authenticate":
                send({"jsonrpc": "2.0", "id": mid, "result": {"ok": True}})
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-ssh", "modelId": "gemini-4-neon-high"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-ssh", in: tmp)

        // Default (allowInteractiveBrowserAuth == false): injects SSH_CONNECTION=1 when unset.
        let defaultDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false
        ))
        let defaultSession = try await defaultDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        await defaultSession.close()
        let dumpedDefault = try JSONSerialization.jsonObject(with: try Data(contentsOf: envDump)) as? [String: Any]
        let expectedDefault = ProcessInfo.processInfo.environment["SSH_CONNECTION"].flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        } ?? "1"
        #expect(dumpedDefault?["ssh_connection"] as? String == expectedDefault)

        // Explicit session SSH_CONNECTION is preserved rather than overwritten by "1".
        let preservedSession = try await defaultDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            environment: ["SSH_CONNECTION": "custom-ssh-session"]
        ))
        await preservedSession.close()
        let dumpedPreserved = try JSONSerialization.jsonObject(with: try Data(contentsOf: envDump)) as? [String: Any]
        #expect(dumpedPreserved?["ssh_connection"] as? String == "custom-ssh-session")

        // Opt-in allowInteractiveBrowserAuth == true: omits injecting SSH_CONNECTION=1.
        let interactiveDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false,
            allowInteractiveBrowserAuth: true
        ))
        let interactiveSession = try await interactiveDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high"
        ))
        await interactiveSession.close()
        let dumpedInteractive = try JSONSerialization.jsonObject(with: try Data(contentsOf: envDump)) as? [String: Any]
        let inheritedSSH = ProcessInfo.processInfo.environment["SSH_CONNECTION"]
        #expect(dumpedInteractive?["ssh_connection"] as? String == inheritedSSH)
    }

    @Test("ACPDriver and ACPClient time out cleanly when authenticate hangs and terminate the subprocess")
    func acpAuthenticateTimeoutTerminatesSubprocess() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-auth-timeout-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let pidFile = tmp.appendingPathComponent("hanging.pid")
        let hangingScript = """
        #!\(python)
        import json, os, sys, time

        with open(\(String(reflecting: pidFile.path)), "w") as f:
            f.write(str(os.getpid()))

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            if method == "initialize":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "protocolVersion": 1,
                        "authMethods": [{"id": "oauth-personal"}],
                    },
                })
            elif method == "authenticate":
                # Simulate an interactive loopback browser flow that never finishes.
                time.sleep(60)
        """
        let fakeHanging = try writeExecutableScript(hangingScript, name: "fake-acp-hang", in: tmp)

        // 1. ACPDriver bounds authenticate with connectTimeoutMs and kills the subprocess on timeout.
        let driver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeHanging.path,
            requestTimeoutMs: 5_000,
            connectTimeoutMs: 1_200,
            authMethodId: "oauth-personal"
        ))

        let start = Date()
        do {
            _ = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "gemini-4-neon-high"))
            Issue.record("Expected openSession to time out during hanging authenticate")
        } catch let error as RuntimeError {
            if case .timeout(let msg) = error {
                #expect(msg.contains("authenticate"))
            } else {
                Issue.record("Expected RuntimeError.timeout, got \(error)")
            }
        }
        #expect(Date().timeIntervalSince(start) < 10.0)

        let childPid = try #require(
            Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))
        )
        let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
        while isProcessAliveAndNotZombie(childPid) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!isProcessAliveAndNotZombie(childPid))

        // 2. Direct ACPClient.authenticate(methodId:) without explicit timeoutMs still uses requestTimeoutMs.
        let client = ACPClient(config: ACPClientConfig(
            process: StdioProcessConfig(command: fakeHanging.path, cwd: tmp.path),
            requestTimeoutMs: 500,
            runtimeId: .agy
        ))
        try client.start()
        defer { Task { await client.close(graceMs: 300) } }

        _ = try await client.initialize(timeoutMs: 5_000)
        let directStart = Date()
        do {
            _ = try await client.authenticate(methodId: "oauth-personal")
            Issue.record("Expected direct ACPClient.authenticate to time out instead of hanging")
        } catch let error as RuntimeError {
            if case .timeout(let msg) = error {
                #expect(msg.contains("authenticate"))
            } else {
                Issue.record("Expected RuntimeError.timeout, got \(error)")
            }
        }
        #expect(Date().timeIntervalSince(directStart) < 10.0)
        await client.close(graceMs: 300)
        #expect(!client.isRunning)
    }

    @Test("ACP auth JSON-RPC errors (-32000 and -32603) map to RuntimeError.authFailed while non-auth errors remain protocolError")
    func acpAuthErrorClassification() async throws {
        // 1. Direct classifier assertions across codes, methods, and non-auth controls.
        let err32000 = ACPClient.mapRPCError(
            JSONRPCErrorObject(code: -32000, message: "Authentication required"),
            method: "session/new",
            runtimeId: .agy
        )
        if case .authFailed(let msg) = err32000 {
            #expect(msg.contains("agy"))
            #expect(msg.contains("Authentication required"))
        } else {
            Issue.record("Expected .authFailed for -32000, got \(err32000)")
        }

        let err32603NoBrowser = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: -32603,
                message: #"authenticate("oauth-personal") failed: No browser is available here"#
            ),
            method: "authenticate",
            runtimeId: .agy
        )
        if case .authFailed(let msg) = err32603NoBrowser {
            #expect(msg.contains("agy"))
            #expect(msg.contains("No browser is available here"))
        } else {
            Issue.record("Expected .authFailed for -32603 no-browser error, got \(err32603NoBrowser)")
        }

        for (method, message) in [
            ("session/resume", "oauth2: invalid_grant: Token has been expired or revoked."),
            ("session/load", "User is not authenticated"),
            ("session/prompt", "Please sign in before continuing"),
        ] {
            let mapped = ACPClient.mapRPCError(
                JSONRPCErrorObject(code: -32603, message: message),
                method: method,
                runtimeId: .agy
            )
            if case .authFailed(let detail) = mapped {
                #expect(detail.contains("agy"))
                #expect(detail.contains(message))
            } else {
                Issue.record("Expected .authFailed for \(method) (\(message)), got \(mapped)")
            }
        }

        // Non-auth errors must remain `.protocolError` (e.g. so resume/load fallback still works).
        let notFound = ACPClient.mapRPCError(
            JSONRPCErrorObject(code: -32601, message: "Method not found"),
            method: "session/resume",
            runtimeId: .agy
        )
        if case .protocolError = notFound {} else {
            Issue.record("Expected .protocolError for -32601, got \(notFound)")
        }
        let internalNonAuth = ACPClient.mapRPCError(
            JSONRPCErrorObject(code: -32603, message: "Session not found"),
            method: "session/resume",
            runtimeId: .agy
        )
        if case .protocolError = internalNonAuth {} else {
            Issue.record("Expected .protocolError for non-auth -32603, got \(internalNonAuth)")
        }

        // 2. End-to-end subprocess checks via AgyDriver / ACPDriver.
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-auth-err-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let rpcLogFile = tmp.appendingPathComponent("rpc_log.txt")
        let fakeAuthErrorScript = """
        #!\(python)
        import json, os, sys

        mode = os.environ.get("TEST_AUTH_ERROR_MODE", "auth_32603")
        log_path = \(String(reflecting: rpcLogFile.path))

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            with open(log_path, "a") as f:
                f.write(str(method) + "\\n")

            if method == "initialize":
                auth_methods = [{"id": "oauth-personal"}] if mode == "auth_32603" else []
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {"protocolVersion": 1, "authMethods": auth_methods},
                })
            elif method == "authenticate":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {
                        "code": -32603,
                        "message": 'authenticate("oauth-personal") failed: No browser is available here',
                    },
                })
            elif method == "session/new":
                if mode == "new_32000":
                    send({
                        "jsonrpc": "2.0",
                        "id": mid,
                        "error": {"code": -32000, "message": "Authentication required"},
                    })
                else:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-auth", "modelId": "gemini-4-neon-high"}})
            elif method == "session/resume":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": -32000, "message": "Authentication required"},
                })
            elif method == "session/prompt":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": -32603, "message": "oauth2: invalid_grant"},
                })
        """
        let fakeBin = try writeExecutableScript(fakeAuthErrorScript, name: "fake-acp-auth-err", in: tmp)

        let agyDriver = AgyDriver(config: AgyDriverConfig(
            binary: fakeBin.path,
            wireStopHook: false,
            materializeSkills: false,
            connectTimeoutMs: 5_000
        ))

        // Case A: -32603 on `authenticate` -> RuntimeError.authFailed
        do {
            _ = try await agyDriver.openSession(RuntimeSessionConfig(
                cwd: tmp.path,
                model: "gemini-4-neon-high",
                environment: ["TEST_AUTH_ERROR_MODE": "auth_32603"]
            ))
            Issue.record("Expected RuntimeError.authFailed for authenticate -32603")
        } catch let error as RuntimeError {
            if case .authFailed(let msg) = error {
                #expect(msg.contains("agy"))
                #expect(msg.contains("No browser is available here"))
            } else {
                Issue.record("Expected RuntimeError.authFailed, got \(error)")
            }
        }

        // Case B: -32000 on `session/new` -> RuntimeError.authFailed
        do {
            _ = try await agyDriver.openSession(RuntimeSessionConfig(
                cwd: tmp.path,
                model: "gemini-4-neon-high",
                environment: ["TEST_AUTH_ERROR_MODE": "new_32000"]
            ))
            Issue.record("Expected RuntimeError.authFailed for session/new -32000")
        } catch let error as RuntimeError {
            if case .authFailed(let msg) = error {
                #expect(msg.contains("agy"))
                #expect(msg.contains("Authentication required"))
            } else {
                Issue.record("Expected RuntimeError.authFailed, got \(error)")
            }
        }

        // Case C: -32000 on `session/resume` fails fast without falling through to session/load or session/new.
        try? FileManager.default.removeItem(at: rpcLogFile)
        do {
            _ = try await agyDriver.resumeSession(RuntimeResumeConfig(
                runtimeSessionId: "prev-sess",
                config: RuntimeSessionConfig(
                    cwd: tmp.path,
                    model: "gemini-4-neon-high",
                    environment: ["TEST_AUTH_ERROR_MODE": "resume_32000"]
                )
            ))
            Issue.record("Expected RuntimeError.authFailed for session/resume -32000")
        } catch let error as RuntimeError {
            if case .authFailed(let msg) = error {
                #expect(msg.contains("Authentication required"))
            } else {
                Issue.record("Expected RuntimeError.authFailed, got \(error)")
            }
        }
        let loggedMethods = (try? String(contentsOf: rpcLogFile, encoding: .utf8))?
            .split(separator: "\n")
            .map(String.init) ?? []
        #expect(loggedMethods == ["initialize", "session/resume"])

        // Case D: -32603 `invalid_grant` on `session/prompt` -> RuntimeError.authFailed
        let promptSession = try await agyDriver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            environment: ["TEST_AUTH_ERROR_MODE": "prompt_invalid_grant"]
        ))
        defer { Task { await promptSession.close() } }
        do {
            try await promptSession.sendPrompt("hello")
            Issue.record("Expected RuntimeError.authFailed for session/prompt invalid_grant")
        } catch let error as RuntimeError {
            if case .authFailed(let msg) = error {
                #expect(msg.contains("agy"))
                #expect(msg.contains("invalid_grant"))
            } else {
                Issue.record("Expected RuntimeError.authFailed, got \(error)")
            }
        }
        await promptSession.close()
    }

    @Test("AgyDriver defaults to concurrentPrompt steer: never sends session/cancel, preserves active background tools across rapid steers, and emits one merged turnEnd")
    func agyConcurrentPromptSteerPreservesBackgroundToolsAndNeverSendsCancel() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-concurrent-steer-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateFile = tmp.appendingPathComponent("steer_state.json")
        let fakeAgyScript = """
        #!\(python)
        import json, os, sys, threading, time

        STATE_FILE = \(String(reflecting: stateFile.path))
        lock = threading.Lock()
        state = {"cancel_count": 0, "prompts": []}
        active_prompt = {"id": None, "superseded": None}

        def save():
            with open(STATE_FILE, "w") as f:
                json.dump(state, f)

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def supersede_current():
            with lock:
                ev = active_prompt.get("superseded")
                if ev is not None:
                    ev.set()

        def handle_prompt(mid, text, superseded_ev):
            if text == "START_BG":
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call", "toolCallId": "bg_1", "status": "in_progress", "title": "background build"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "BG_STARTED;"}}
                }})
                # Wait until superseded by a concurrent session/prompt (never cancelled).
                superseded_ev.wait(timeout=5.0)
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "stopReason": "end_turn",
                    "usage": {"inputTokens": 100, "outputTokens": 20}
                }})
                return

            if text == "STEER_1":
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACK_1;"}}
                }})
                superseded_ev.wait(timeout=5.0)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return

            if text == "STEER_2":
                # Sleep longer than the 500ms stall watchdog while bg_1 is still active
                # to prove concurrent steer did not wipe activeToolCallIDs.
                time.sleep(0.75)
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "tool_call_update", "toolCallId": "bg_1", "status": "completed", "title": "background build"}
                }})
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "ACK_2_BG_DONE"}}
                }})
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "stopReason": "end_turn",
                    "usage": {"inputTokens": 50, "outputTokens": 10}
                }})
                return

            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})

        save()
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1, "agentInfo": {"name": "fake-agy"}}})
            elif method in ("session/new", "session/load", "session/resume"):
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "agy-concurrent-1", "modelId": "gemini-4-neon-high"}})
            elif method == "session/cancel":
                with lock:
                    state["cancel_count"] += 1
                    save()
                supersede_current()
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                with lock:
                    state["prompts"].append(text)
                    save()
                    prev_ev = active_prompt.get("superseded")
                    new_ev = threading.Event()
                    active_prompt["id"] = mid
                    active_prompt["superseded"] = new_ev
                if prev_ev is not None:
                    prev_ev.set()
                threading.Thread(target=handle_prompt, args=(mid, text, new_ev), daemon=True).start()
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-concurrent-steer", in: tmp)

        let config = AgyDriverConfig(
            binary: fakeAgy.path,
            defaultStallTimeoutMs: 500,
            maxStallRecoveries: 0,
            wireStopHook: false,
            materializeSkills: false
        )
        #expect(config.steerStrategy == .concurrentPrompt)

        let turnStarts = NIOLockedValueBox(0)
        let driver = AgyDriver(config: config)
        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            onTurnStart: {
                turnStarts.withLockedValue { $0 += 1 }
            }
        ))

        let eventsBox = NIOLockedValueBox<[RuntimeEvent]>([])
        let sawBgTool = NIOLockedValueBox(false)
        let consumer = Task {
            do {
                for try await ev in session.events {
                    eventsBox.withLockedValue { $0.append(ev) }
                    if case .toolCallStart(let id, _, _) = ev, id == "bg_1" {
                        sawBgTool.withLockedValue { $0 = true }
                    }
                }
            } catch {}
        }

        let runTask = Task {
            try await session.sendPrompt("START_BG")
        }

        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawBgTool.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let didSeeBgTool = sawBgTool.withLockedValue { $0 }
        #expect(didSeeBgTool)

        // Rapid double steer while bg_1 is running
        try await session.steer("STEER_1")
        try await session.steer("STEER_2")

        // Background tool must still be tracked as active right after steering
        let midIdle = await session.idleCheck()
        #expect(!midIdle.isIdle)
        #expect(midIdle.pendingToolCalls == 1)

        try await runTask.value
        await session.close()
        await consumer.value

        let persisted = try JSONSerialization.jsonObject(with: try Data(contentsOf: stateFile)) as? [String: Any]
        #expect(persisted?["cancel_count"] as? Int == 0)
        #expect(persisted?["prompts"] as? [String] == ["START_BG", "STEER_1", "STEER_2"])

        let events = eventsBox.withLockedValue { $0 }
        let turnStartEvents = events.filter { if case .turnStart = $0 { return true }; return false }
        let turnEndInfos = events.compactMap { if case .turnEnd(let info) = $0 { return info }; return nil }
        #expect(turnStartEvents.count == 1)
        #expect(turnEndInfos.count == 1)
        #expect(turnEndInfos.first?.stopReason == .stop)
        #expect(turnEndInfos.first?.usage?.input == 150)
        #expect(turnEndInfos.first?.usage?.output == 30)
        #expect(turnEndInfos.first?.finalText == "BG_STARTED;ACK_1;ACK_2_BG_DONE")
        #expect(turnStarts.withLockedValue({ $0 }) == 3)
    }

    @Test("AgyDriver explicit abort still sends session/cancel and generic ACPDriver defaults to cancelThenPrompt")
    func agyAbortStillSendsCancelAndGenericACPDefaultsToCancelThenPrompt() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-steer-strategy-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cancelFile = tmp.appendingPathComponent("cancels.txt")
        let fakeScript = """
        #!\(python)
        import json, sys, threading, time

        CANCEL_FILE = \(String(reflecting: cancelFile.path))
        lock = threading.Lock()
        cancelled = threading.Event()

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def handle_prompt(mid, text):
            cancelled.clear()
            if text == "WAIT_FOREVER":
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "WORKING"}}
                }})
                if cancelled.wait(timeout=5.0):
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
                else:
                    send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"DONE:{text}"}}
            }})
            send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})

        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            msg = json.loads(line)
            method = msg.get("method")
            mid = msg.get("id")
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method in ("session/new", "session/load", "session/resume"):
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-1", "modelId": "m-1"}})
            elif method == "session/cancel":
                with open(CANCEL_FILE, "a") as f:
                    f.write("cancel\\n")
                cancelled.set()
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                threading.Thread(target=handle_prompt, args=(mid, text), daemon=True).start()
        """
        let fakeBin = try writeExecutableScript(fakeScript, name: "fake-acp-cancel", in: tmp)

        // 1. Generic ACPDriverConfig defaults to `.cancelThenPrompt` and sends `session/cancel` on steer.
        let genericConfig = ACPDriverConfig(runtimeId: .agy, command: fakeBin.path)
        #expect(genericConfig.steerStrategy == .cancelThenPrompt)
        let genericSession = try await ACPDriver(config: genericConfig).openSession(RuntimeSessionConfig(cwd: tmp.path, model: "m-1"))
        let sawWorking1 = NIOLockedValueBox(false)
        let unsub1 = genericSession.subscribe { ev in
            if case .textDelta("WORKING") = ev { sawWorking1.withLockedValue { $0 = true } }
        }
        let t1 = Task { try await genericSession.sendPrompt("WAIT_FOREVER") }
        let d1 = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawWorking1.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < d1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try await genericSession.steer("TAKEOVER")
        try await t1.value
        unsub1()
        await genericSession.close()

        let cancelsAfterGeneric = (try? String(contentsOf: cancelFile, encoding: .utf8))?.split(separator: "\n").count ?? 0
        #expect(cancelsAfterGeneric == 1)

        // 2. AgyDriver explicit abort() still sends `session/cancel`.
        try? FileManager.default.removeItem(at: cancelFile)
        let agySession = try await AgyDriver(config: AgyDriverConfig(
            binary: fakeBin.path,
            wireStopHook: false,
            materializeSkills: false
        )).openSession(RuntimeSessionConfig(cwd: tmp.path, model: "m-1"))
        let sawWorking2 = NIOLockedValueBox(false)
        let endReason = NIOLockedValueBox<StopReason?>(nil)
        let unsub2 = agySession.subscribe { ev in
            switch ev {
            case .textDelta("WORKING"): sawWorking2.withLockedValue { $0 = true }
            case .turnEnd(let info): endReason.withLockedValue { $0 = info.stopReason }
            default: break
            }
        }
        let t2 = Task { try await agySession.sendPrompt("WAIT_FOREVER") }
        let d2 = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawWorking2.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < d2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        await agySession.abort()
        try await t2.value
        unsub2()
        await agySession.close()

        let cancelsAfterAbort = (try? String(contentsOf: cancelFile, encoding: .utf8))?.split(separator: "\n").count ?? 0
        #expect(cancelsAfterAbort == 1)
        #expect(endReason.withLockedValue({ $0 }) == .aborted)
    }
}

#endif
