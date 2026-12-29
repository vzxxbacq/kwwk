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

    @Test("AgySkillsMaterializer budgets by SKILL.md declaration size, not companion assets")
    func agySkillsMaterializerBudgetsBySkillDocNotCompanionAssets() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-skills-assets-\(UUID().uuidString.lowercased())", isDirectory: true)
        let externalStore = tmp.appendingPathComponent("external-skills", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        try fm.createDirectory(at: externalStore, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        // Skill with a compact 2 KB SKILL.md plus 50 KB of companion assets/scripts.
        let richSkill = externalStore.appendingPathComponent("rich-skill", isDirectory: true)
        let assetsDir = richSkill.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try String(repeating: "s", count: 2_000).write(
            to: richSkill.appendingPathComponent("SKILL.md"),
            atomically: true,
            encoding: .utf8
        )
        try Data(repeating: 0x42, count: 50_000).write(
            to: assetsDir.appendingPathComponent("bundle.bin")
        )

        #expect(AgySkillsMaterializer.directoryFileBytes(at: richSkill) == 52_000)
        #expect(AgySkillsMaterializer.skillDeclarationBytes(at: richSkill) == 2_000)

        let materializer = AgySkillsMaterializer()
        let report = try materializer.materialize(
            skills: [AgySkillSource(name: "rich-skill", sourceDirectory: richSkill)],
            cwd: workspace
        )
        #expect(report.materialized == ["rich-skill"])
        #expect(report.skippedOverBudget.isEmpty)
        #expect(report.totalBytes == 2_000)
        #expect(fm.fileExists(atPath: workspace.appendingPathComponent(".agent/skills/rich-skill/SKILL.md").path))
        #expect(fm.fileExists(atPath: workspace.appendingPathComponent(".agent/skills/rich-skill/assets/bundle.bin").path))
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
        #expect(AgyBinaryManager.pinnedVersion == "1.6.1")
        #expect(AgyBinaryManager.pinnedReleaseTag == "1.6.1-5833254750781440")
        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        for candidatePlatform in AgyPlatform.allCases {
            let artifact = try #require(AgyBinaryManager.pinnedArtifacts[candidatePlatform])
            #expect(artifact.version == AgyBinaryManager.pinnedVersion)
            #expect(artifact.releaseTag == AgyBinaryManager.pinnedReleaseTag)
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

    @Test("AgyAuthPaths supports legacy antigravity-oauth-token and agy 1.5.30+ unified token + session marker")
    func agyUnifiedAndLegacyTokenDetection() async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-unified-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let emptyHome = tmp.appendingPathComponent("empty-home", isDirectory: true)
        try fm.createDirectory(at: emptyHome, withIntermediateDirectories: true)

        func posixMode(_ url: URL) throws -> Int {
            let attrs = try fm.attributesOfItem(atPath: url.path)
            return ((attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        }

        // 1. Search paths expose both unified and legacy token candidates.
        let searchPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("check-paths", isDirectory: true))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified")))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.appDataDir.appendingPathComponent("antigravity-oauth-token")))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.geminiDir.appendingPathComponent("antigravity-oauth-token-unified")))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.geminiDir.appendingPathComponent("antigravity-oauth-token")))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.geminiDir.appendingPathComponent(".gemini/antigravity-oauth-token-unified")))
        #expect(searchPaths.credentialSearchPaths.contains(searchPaths.geminiDir.appendingPathComponent(".gemini/antigravity-oauth-token")))

        // 2. Legacy-only token (`antigravity-oauth-token`).
        let legacyPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("legacy-only", isDirectory: true))
        try legacyPaths.ensureDirectories()
        let legacyToken = legacyPaths.appDataDir.appendingPathComponent("antigravity-oauth-token")
        try Data("legacy-token-bytes".utf8).write(to: legacyToken)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: legacyToken.path)

        #expect(legacyPaths.hasStoredCredentials())
        #expect(!legacyPaths.hasUnifiedSessionMarker())
        #expect(legacyPaths.resolvedCredentialFile() == legacyToken)
        #expect(AgyAuthManager.resolveEffectiveStatePaths(
            configuredAppDataDir: nil,
            configuredGeminiDir: nil,
            managedPaths: legacyPaths
        ).appDataDir == legacyPaths.appDataDir.path)
        let legacyStatus = await AgyAuthManager(managedPaths: legacyPaths)
            .authStatus(environment: ["HOME": emptyHome.path])
        #expect(legacyStatus.source == .kwwkManaged(legacyPaths))
        legacyPaths.tightenCredentialPermissions()
        #expect(try posixMode(legacyToken) == 0o600)

        // 3. Unified-only token (`antigravity-oauth-token-unified`), without session marker.
        let unifiedOnlyPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("unified-only", isDirectory: true))
        try unifiedOnlyPaths.ensureDirectories()
        let unifiedOnlyToken = unifiedOnlyPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified")
        try Data("unified-token-bytes".utf8).write(to: unifiedOnlyToken)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unifiedOnlyToken.path)

        #expect(unifiedOnlyPaths.hasStoredCredentials())
        #expect(!unifiedOnlyPaths.hasUnifiedSessionMarker())
        #expect(unifiedOnlyPaths.resolvedCredentialFile() == unifiedOnlyToken)
        #expect(AgyAuthManager.resolveEffectiveStatePaths(
            configuredAppDataDir: nil,
            configuredGeminiDir: nil,
            managedPaths: unifiedOnlyPaths
        ).appDataDir == unifiedOnlyPaths.appDataDir.path)
        let unifiedOnlyStatus = await AgyAuthManager(managedPaths: unifiedOnlyPaths)
            .authStatus(environment: ["HOME": emptyHome.path])
        #expect(unifiedOnlyStatus.source == .kwwkManaged(unifiedOnlyPaths))
        unifiedOnlyPaths.tightenCredentialPermissions()
        #expect(try posixMode(unifiedOnlyToken) == 0o600)

        // 4. Both legacy + unified tokens: session marker selects unified; absence keeps legacy precedence.
        let dualPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("dual-tokens", isDirectory: true))
        try dualPaths.ensureDirectories()
        let dualLegacy = dualPaths.appDataDir.appendingPathComponent("antigravity-oauth-token")
        let dualUnified = dualPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified")
        let dualMarker = dualPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified-session")
        try Data("legacy-token".utf8).write(to: dualLegacy)
        try Data("unified-token".utf8).write(to: dualUnified)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dualLegacy.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dualUnified.path)

        #expect(!dualPaths.hasUnifiedSessionMarker())
        #expect(dualPaths.resolvedCredentialFile() == dualLegacy)

        try Data("1".utf8).write(to: dualMarker)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: dualMarker.path)
        #expect(dualPaths.hasUnifiedSessionMarker())
        #expect(dualPaths.resolvedCredentialFile() == dualUnified)

        dualPaths.tightenCredentialPermissions()
        #expect(try posixMode(dualLegacy) == 0o600)
        #expect(try posixMode(dualUnified) == 0o600)
        #expect(try posixMode(dualMarker) == 0o600)

        // 5. Session marker alone or 0-byte token file does NOT count as stored credentials.
        let markerOnlyPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("marker-only", isDirectory: true))
        try markerOnlyPaths.ensureDirectories()
        try Data("1".utf8).write(to: markerOnlyPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified-session"))
        try Data().write(to: markerOnlyPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified"))
        #expect(markerOnlyPaths.hasUnifiedSessionMarker())
        #expect(markerOnlyPaths.resolvedCredentialFile() == nil)
        #expect(!markerOnlyPaths.hasStoredCredentials())

        // 6. Host default credentials detect unified tokens in `~/.gemini/` and `~/.gemini/antigravity-cli/`.
        let hostUnifiedHome = tmp.appendingPathComponent("host-unified-home", isDirectory: true)
        let hostAgyCliDir = hostUnifiedHome.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        try fm.createDirectory(at: hostAgyCliDir, withIntermediateDirectories: true)

        // Marker alone in host dir is not enough.
        try Data("1".utf8).write(to: hostAgyCliDir.appendingPathComponent("antigravity-oauth-token-unified-session"))
        #expect(!AgyAuthManager.hasHostDefaultCredentials(environment: ["HOME": hostUnifiedHome.path]))
        let unauthManager = AgyAuthManager(managedPaths: markerOnlyPaths)
        #expect(await unauthManager.authStatus(environment: ["HOME": hostUnifiedHome.path]).source == .unauthenticated)

        // Writing non-empty unified token activates `.hostDefault`.
        try Data("host-unified-token".utf8).write(to: hostAgyCliDir.appendingPathComponent("antigravity-oauth-token-unified"))
        #expect(AgyAuthManager.hasHostDefaultCredentials(environment: ["HOME": hostUnifiedHome.path]))
        #expect(await unauthManager.authStatus(environment: ["HOME": hostUnifiedHome.path]).source == .hostDefault)

        // Also check `~/.gemini/antigravity-oauth-token-unified`.
        let hostGeminiHome = tmp.appendingPathComponent("host-gemini-home", isDirectory: true)
        let hostGeminiDir = hostGeminiHome.appendingPathComponent(".gemini", isDirectory: true)
        try fm.createDirectory(at: hostGeminiDir, withIntermediateDirectories: true)
        try Data("gemini-unified-token".utf8).write(to: hostGeminiDir.appendingPathComponent("antigravity-oauth-token-unified"))
        #expect(AgyAuthManager.hasHostDefaultCredentials(environment: ["HOME": hostGeminiHome.path]))
    }

    @Test("AgyAuthManager OOB login with agy 1.6.1 unified token files tightens permissions and cleans up on logout")
    func agyUnifiedOOBLoginFlow() async throws {
        guard let python = Self.pythonPath else { return }
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("kwwk-agy-unified-oob-\(UUID().uuidString.lowercased())", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let fakeAgyUnifiedScript = """
        #!\(python)
        import os, sys

        args = sys.argv[1:]
        assert "--login" in args
        app_data_dir = args[args.index("--app-data-dir") + 1]
        print("Visit https://accounts.example.test/oob?unified=1 and paste code:", flush=True)
        code = sys.stdin.readline().strip()
        assert code == "unified-code-161", f"unexpected code {code}"
        tok_path = os.path.join(app_data_dir, "antigravity-oauth-token-unified")
        marker_path = os.path.join(app_data_dir, "antigravity-oauth-token-unified-session")
        with open(tok_path, "wb") as f:
            f.write(b'{"oauth":"written-by-agy-1.6.1-unified"}')
        with open(marker_path, "wb") as f:
            f.write(b'1')
        os.chmod(tok_path, 0o644)
        os.chmod(marker_path, 0o644)
        sys.exit(0)
        """
        let fakeAgy = try writeExecutableScript(fakeAgyUnifiedScript, name: "fake-agy-161", in: tmp)
        let managedPaths = AgyAuthPaths(rootDir: tmp.appendingPathComponent("managed-agy-161", isDirectory: true))
        let authManager = AgyAuthManager(binary: fakeAgy.path, managedPaths: managedPaths)

        let pending = try await authManager.startOOBLogin(timeoutMs: 10_000)
        #expect(pending.authorizeURL.absoluteString.contains("unified=1"))
        let result = try await authManager.submitOOBCode(
            loginId: pending.loginId,
            code: "unified-code-161",
            timeoutMs: 10_000
        )
        #expect(result.method == "oob")
        #expect(managedPaths.hasStoredCredentials())
        #expect(managedPaths.hasUnifiedSessionMarker())

        let expectedToken = managedPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified")
        let expectedMarker = managedPaths.appDataDir.appendingPathComponent("antigravity-oauth-token-unified-session")
        #expect(managedPaths.resolvedCredentialFile() == expectedToken)

        let tokenMode = ((try fm.attributesOfItem(atPath: expectedToken.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        let markerMode = ((try fm.attributesOfItem(atPath: expectedMarker.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        #expect(tokenMode == 0o600)
        #expect(markerMode == 0o600)

        // Even if kwwk's own auth.json marker is absent, the unified token file still counts as stored credentials.
        try fm.removeItem(at: managedPaths.markerFile)
        #expect(managedPaths.hasStoredCredentials())
        #expect(await authManager.authStatus(environment: ["HOME": tmp.path]).source == .kwwkManaged(managedPaths))

        let removed = try await authManager.logout()
        #expect(removed)
        #expect(!managedPaths.hasStoredCredentials())
        #expect(!managedPaths.hasUnifiedSessionMarker())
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

    @Test("agy's token usage keeps its cached and thinking tokens, on finished and cancelled prompts", arguments: [
        // As `agy acp` 1.6.2 sends it: cached tokens beside the input.
        ("end_turn", 2303, 17903),
        ("cancelled", 2303, 17903),
        // As ACP's draft schema has it: cached tokens within the input.
        ("end_turn", 17878, 17903),
    ])
    func agyUsageFieldNames(stopReason: String, inputTokens: Int, totalTokens: Int) async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-usage-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeAgy = try writeExecutableScript("""
        #!\(python)
        import json, sys

        for line in sys.stdin:
            msg = json.loads(line)
            method, result = msg.get("method"), {}
            if method == "initialize":
                result = {"protocolVersion": 1}
            elif method == "session/new":
                result = {"sessionId": "agy-usage-1"}
            elif method == "session/prompt":
                result = {"stopReason": "\(stopReason)", "usage": {
                    "inputTokens": \(inputTokens), "outputTokens": 25, "cachedReadTokens": 15535,
                    "cachedWriteTokens": 40, "thoughtTokens": 23, "totalTokens": \(totalTokens)}}
            if "id" in msg:
                print(json.dumps({"jsonrpc": "2.0", "id": msg["id"], "result": result}), flush=True)
        """, name: "fake-agy-usage", in: tmp)

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            wireStopHook: false,
            materializeSkills: false
        ))
        let session = try await driver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "gemini-4-neon-high"))
        let turnEnds = NIOLockedValueBox<[RuntimeTurnEndInfo]>([])
        let unsubscribe = session.subscribe { event in
            if case .turnEnd(let info) = event { turnEnds.withLockedValue { $0.append(info) } }
        }
        defer { unsubscribe() }
        try await session.sendPrompt("hello")
        await session.drainEvents()
        await session.close()

        let ends = turnEnds.withLockedValue { $0 }
        #expect(ends.count == 1)
        let usage = try #require(ends.first?.usage)
        #expect(usage.input == 2303)
        #expect(usage.cacheRead == 15535)
        #expect(usage.cacheWrite == 40)
        // Thinking is part of the output, not on top of it.
        #expect(usage.output == 25)
        #expect(usage.reasoning == 23)
        #expect(usage.totalTokens == 17903)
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

    @Test("shared geminiDir keeps hooks.json across sibling worker close and busy stop hook fails open after timeout")
    func sharedGeminiDirPreservesHooksAndBusyStopHookTimesOut() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-shared-hooks-busy-\(UUID().uuidString.lowercased())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sharedGemini = tmp.appendingPathComponent("shared-gemini", isDirectory: true)
        let workspace = tmp.appendingPathComponent("workspace", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: sharedGemini, withIntermediateDirectories: true)
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)

        let fakeAgyScript = """
        #!/usr/bin/env python3
        import json, os, sys, urllib.request

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        def post_stop(payload):
            url = os.environ.get("KWWK_AGY_STOP_CALLBACK_URL")
            tok = os.environ.get("KWWK_AGY_STOP_CALLBACK_TOKEN")
            if not url:
                return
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
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-shared", "modelId": "gemini-4-neon-high"}})
            elif method == "session/prompt":
                text = " ".join(p.get("text", "") for p in params.get("prompt", []) if p.get("type") == "text")
                if "STUCK_BUSY" in text:
                    post_stop({"fullyIdle": False, "terminationReason": "BACKGROUND_RUNNING"})
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeAgy = try writeExecutableScript(fakeAgyScript, name: "fake-agy-shared", in: tmp)

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            geminiDir: sharedGemini.path,
            wireStopHook: true,
            materializeSkills: false,
            stopHookGraceSeconds: 0.10,
            stopHookBusyTimeoutSeconds: 0.35
        ))

        let sessionA = try await driver.openSession(RuntimeSessionConfig(cwd: workspace.path, model: "gemini-4-neon-high"))
        let sessionB = try await driver.openSession(RuntimeSessionConfig(cwd: workspace.path, model: "gemini-4-neon-high"))

        let hooksPath = sharedGemini.appendingPathComponent("config/hooks.json")
        #expect(fm.fileExists(atPath: hooksPath.path))

        // Closing sibling worker A MUST NOT delete shared `hooks.json` out from under live worker B.
        await sessionA.close()
        #expect(fm.fileExists(atPath: hooksPath.path))
        let hooksAfterAClose = try JSONSerialization.jsonObject(with: try Data(contentsOf: hooksPath)) as? [String: Any]
        #expect(hooksAfterAClose?[AgyDriver.stopHookEntryKey] != nil)

        // Worker B receives `fullyIdle: false` (`stopHookSignal == .busy`) and never gets a follow-up `fullyIdle: true`.
        try await sessionB.sendPrompt("STUCK_BUSY")
        try? await Task.sleep(nanoseconds: 100_000_000)
        let busyBeforeTimeout = await sessionB.idleCheck()
        #expect(!busyBeforeTimeout.isIdle)
        #expect(busyBeforeTimeout.stopHookIdle == false)

        // Past `stopHookBusyTimeoutSeconds`, `idleCheck()` MUST fail open so idle eviction is never permanently wedged.
        try? await Task.sleep(nanoseconds: 350_000_000)
        let idleAfterBusyTimeout = await sessionB.idleCheck()
        #expect(idleAfterBusyTimeout.isIdle)
        #expect(idleAfterBusyTimeout.stopHookIdle == true)

        await sessionB.close()
        // Shared `hooks.json` remains idempotently installed for persistent `geminiDir`.
        #expect(fm.fileExists(atPath: hooksPath.path))
    }

    /// `agy` keeps the prompt open while a background subagent works, and says
    /// nothing over ACP until it is done. Its Stop hook tells the two apart:
    /// `fullyIdle: false` when only background work is left, `true` when that
    /// has ended and the conversation goes on.
    @Test("A turn that waits for background work is not a stalled one")
    func backgroundWorkIsNotAStall() async throws {
        try await withBackgroundWork { session, text in
            try await session.sendPrompt("WORKS_FOR_2500_MS")
            #expect(text() == "RESULT")
            // Once the background work has ended, silence is a stall again.
            await #expect(throws: RuntimeError.stalled(timeoutMs: 1_000)) {
                try await session.sendPrompt("SILENT_AFTERWARDS")
            }
        }
    }

    @Test("Background work that never ends is given up on at its own limit")
    func backgroundWorkThatHangs() async throws {
        try await withBackgroundWork(limitMs: 2_500) { session, _ in
            await #expect(throws: RuntimeError.stalled(timeoutMs: 2_500)) {
                try await session.sendPrompt("WORKS_FOR_60000_MS")
            }
        }
    }

    @Test("An agy that dies while background work runs ends the turn at once")
    func backgroundWorkDies() async throws {
        try await withBackgroundWork { session, _ in
            let began = ContinuousClock.now
            await #expect(throws: (any Error).self) {
                try await session.sendPrompt("DIES_AFTER_2500_MS")
            }
            #expect(ContinuousClock.now - began < .seconds(20))
        }
    }

    /// Both come after more silence than the short limit allows.
    @Test("During background work a stop ends the turn as cancelled, and a new message is answered")
    func backgroundWorkIsInterrupted() async throws {
        try await withBackgroundWork { session, _ in
            let ends = NIOLockedValueBox<[StopReason]>([])
            let unsubscribe = session.subscribe { event in
                if case .turnEnd(let info) = event { ends.withLockedValue { $0.append(info.stopReason) } }
            }
            defer { unsubscribe() }
            let turn = Task { try await session.sendPrompt("WORKS_FOR_60000_MS") }
            try await Task.sleep(for: .milliseconds(2_500))
            await session.abort()
            try await turn.value
            #expect(ends.withLockedValue { $0 } == [.aborted])
        }
        try await withBackgroundWork { session, text in
            let turn = Task { try await session.sendPrompt("WORKS_FOR_60000_MS") }
            try await Task.sleep(for: .milliseconds(2_500))
            try await session.steer("MESSAGE")
            try await turn.value
            #expect(text() == "ANSWER")
        }
    }

    /// Runs `body` on a fake agy whose every prompt starts background work,
    /// with a stall limit of one second.
    private func withBackgroundWork(
        limitMs: Int = 60_000,
        _ body: (any RuntimeSession, _ text: @Sendable () -> String) async throws -> Void
    ) async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("agy-background-work-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let fakeAgy = try writeExecutableScript(Self.backgroundWorkScript, name: "fake-agy-background", in: tmp)
        let session = try await AgyDriver(config: AgyDriverConfig(
            binary: fakeAgy.path,
            defaultStallTimeoutMs: 1_000,
            maxStallRecoveries: 0,
            wireStopHook: true,
            materializeSkills: false,
            backgroundStallTimeoutMs: limitMs
        )).openSession(RuntimeSessionConfig(cwd: tmp.path, model: "gemini-4-neon-high"))
        let text = NIOLockedValueBox("")
        let unsubscribe = session.subscribe { event in
            if case .textDelta(let delta) = event { text.withLockedValue { $0 += delta } }
        }
        defer { unsubscribe() }
        do {
            try await body(session) { text.withLockedValue { $0 } }
        } catch {
            await session.close()
            throw error
        }
        await session.close()
    }

    private static let backgroundWorkScript = """
    #!/usr/bin/env python3
    import json, os, re, sys, threading, time, urllib.request

    def send(obj):
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", **obj}) + "\\n")
        sys.stdout.flush()

    def say(text):
        send({"method": "session/update", "params": {"update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}})

    def stop_hook(fully_idle):
        urllib.request.urlopen(urllib.request.Request(
            os.environ["KWWK_AGY_STOP_CALLBACK_URL"],
            data=json.dumps({"fullyIdle": fully_idle, "terminationReason": "NO_TOOL_CALL"}).encode("utf-8"),
            headers={"Authorization": "Bearer " + os.environ["KWWK_AGY_STOP_CALLBACK_TOKEN"], "Content-Type": "application/json"},
            method="POST",
        ), timeout=5).read()

    working = {}

    def turn(mid, text):
        stop_hook(False)
        seconds = int((re.search(r"_(\\d+)_MS", text) or [0, 0])[1]) / 1000
        if working[mid].wait(seconds):
            return
        if "DIES" in text:
            os._exit(1)
        stop_hook(True)
        time.sleep(60 if "SILENT" in text else 0.4)
        say("RESULT")
        stop_hook(True)
        send({"id": mid, "result": {"stopReason": "end_turn"}})

    def end_all(reason):
        for mid in list(working):
            working.pop(mid).set()
            send({"id": mid, "result": {"stopReason": reason}})

    for line in sys.stdin:
        msg = json.loads(line)
        method, mid = msg.get("method"), msg.get("id")
        if method == "initialize":
            send({"id": mid, "result": {"protocolVersion": 1}})
        elif method == "session/new":
            send({"id": mid, "result": {"sessionId": "s1", "modelId": "gemini-4-neon-high"}})
        elif method == "session/cancel":
            time.sleep(0.3)
            end_all("cancelled")
        elif method == "session/prompt":
            text = json.dumps(msg["params"]["prompt"])
            if "MESSAGE" in text:
                time.sleep(0.4)
                say("ANSWER")
                stop_hook(True)
                end_all("end_turn")
                send({"id": mid, "result": {"stopReason": "end_turn"}})
                continue
            working[mid] = threading.Event()
            threading.Thread(target=turn, args=(mid, text), daemon=True).start()
    """

    @Test("RuntimeToolBridge normalizes blank optional args, validates schema, and propagates task cancellation")
    func runtimeToolBridgeValidationAndCancellation() async throws {
        let receivedArgs = NIOLockedValueBox<JSONValue?>(nil)
        let sawCancellation = NIOLockedValueBox(false)
        let (startedStream, startedCont) = AsyncStream.makeStream(of: Void.self)

        var tool = AgentTool(
            name: "validated_tool",
            label: "Validated",
            description: "Requires name, optional tag minLength 2",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string"), "minLength": .int(1)]),
                    "tag": .object(["type": .string("string"), "minLength": .int(2)]),
                    "wait_for_cancel": .object(["type": .string("boolean")]),
                ]),
                "required": .array([.string("name")]),
                "additionalProperties": .bool(false),
            ]),
            execute: { _, args, cancellation, _ in
                receivedArgs.withLockedValue { $0 = args }
                if args["wait_for_cancel"] == .bool(true) {
                    startedCont.yield(())
                    startedCont.finish()
                    let deadline = DispatchTime.now().uptimeNanoseconds + 2_000_000_000
                    while !(cancellation?.isCancelled ?? false) && DispatchTime.now().uptimeNanoseconds < deadline {
                        try? await Task.sleep(nanoseconds: 10_000_000)
                    }
                    sawCancellation.withLockedValue { $0 = cancellation?.isCancelled ?? false }
                    try cancellation?.throwIfCancelled()
                }
                return AgentToolResult(content: [.text(TextContent(text: "ok"))])
            }
        )
        tool.omitsBlankOptionalArguments = true

        let registered = RuntimeToolBridge.makeRegisteredTool(from: tool)

        // 1. Blank optional argument is stripped before schema validation.
        let okResult = try await registered.handler(.object([
            "name": .string("alice"),
            "tag": .string("   "),
        ]))
        #expect(!okResult.isError)
        #expect(receivedArgs.withLockedValue { $0?["tag"] } == nil)

        // 2. Missing required argument fails validation before execute runs.
        receivedArgs.withLockedValue { $0 = nil }
        do {
            _ = try await registered.handler(.object([:]))
            Issue.record("Expected missing required 'name' to throw validation error")
        } catch {
            #expect(error.displayDescription.contains("validated_tool"))
            #expect(error.displayDescription.contains("name"))
        }
        #expect(receivedArgs.withLockedValue { $0 } == nil)

        // 3. Cancelling the Swift Task cancels the `CancellationHandle` passed into `tool.execute`.
        let task = Task {
            try await registered.handler(.object([
                "name": .string("alice"),
                "wait_for_cancel": .bool(true),
            ]))
        }
        for await _ in startedStream { break }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected cancelled tool execution to throw CancellationError")
        } catch is CancellationError {
            // expected
        }
        #expect(sawCancellation.withLockedValue { $0 })
    }

    @Test("RuntimeSession.steer forwards images and audios in ACP concurrentPrompt and cancelThenPrompt")
    func steerForwardsMediaAcrossRuntimes() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-steer-media-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let promptLog = tmp.appendingPathComponent("prompts.jsonl")

        let fakeScript = """
        #!/usr/bin/env python3
        import json, sys, threading, time

        LOG_FILE = "\(promptLog.path)"
        cancelled = threading.Event()
        steered = threading.Event()

        def send(obj):
            sys.stdout.write(json.dumps(obj) + "\\n")
            sys.stdout.flush()

        def handle_prompt(mid, blocks):
            with open(LOG_FILE, "a") as f:
                f.write(json.dumps(blocks) + "\\n")
            text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
            if "WAIT_CONCURRENT" in text:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "WORKING"}}
                }})
                steered.wait(timeout=5.0)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
                return
            if "WAIT_CANCEL" in text:
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "WORKING"}}
                }})
                cancelled.wait(timeout=5.0)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "cancelled"}})
                return
            steered.set()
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
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-media", "modelId": "m-1"}})
            elif method == "session/cancel":
                cancelled.set()
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                threading.Thread(target=handle_prompt, args=(mid, blocks), daemon=True).start()
        """
        let fakeBin = try writeExecutableScript(fakeScript, name: "fake-acp-steer-media", in: tmp)
        let img = ImageContent(data: "iVBORw0KGgo=", mimeType: "image/png")
        let audio = AudioContent(data: "UklGRg==", mimeType: "audio/wav")

        // 1. ACP `.concurrentPrompt` steer preserves images & audios.
        let concurrentDriver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeBin.path,
            steerStrategy: .concurrentPrompt
        ))
        let concurrentSession = try await concurrentDriver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "m-1"))
        let sawWorking1 = NIOLockedValueBox(false)
        let unsub1 = concurrentSession.subscribe { ev in
            if case .textDelta("WORKING") = ev { sawWorking1.withLockedValue { $0 = true } }
        }
        let t1 = Task { try await concurrentSession.sendPrompt("WAIT_CONCURRENT") }
        let d1 = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawWorking1.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < d1 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try await concurrentSession.steer("STEER_MEDIA", options: RuntimePromptOptions(images: [img], audios: [audio]))
        try await t1.value
        unsub1()
        await concurrentSession.close()

        let log1Lines = try String(contentsOf: promptLog, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [[String: Any]] }
        #expect(log1Lines.count == 2)
        let steerBlocks1 = log1Lines[1]
        #expect(steerBlocks1.contains { ($0["type"] as? String) == "image" && ($0["data"] as? String) == "iVBORw0KGgo=" })
        #expect(steerBlocks1.contains { ($0["type"] as? String) == "audio" && ($0["data"] as? String) == "UklGRg==" })

        // 2. ACP `.cancelThenPrompt` steer also preserves images & audios across takeoverQueue.
        try? FileManager.default.removeItem(at: promptLog)
        let cancelDriver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeBin.path,
            steerStrategy: .cancelThenPrompt
        ))
        let cancelSession = try await cancelDriver.openSession(RuntimeSessionConfig(cwd: tmp.path, model: "m-1"))
        let sawWorking2 = NIOLockedValueBox(false)
        let unsub2 = cancelSession.subscribe { ev in
            if case .textDelta("WORKING") = ev { sawWorking2.withLockedValue { $0 = true } }
        }
        let t2 = Task { try await cancelSession.sendPrompt("WAIT_CANCEL") }
        let d2 = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawWorking2.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < d2 {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try await cancelSession.steer("STEER_QUEUED", options: RuntimePromptOptions(images: [img], audios: [audio]))
        try await t2.value
        unsub2()
        await cancelSession.close()

        let log2Lines = try String(contentsOf: promptLog, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [[String: Any]] }
        #expect(log2Lines.count == 2)
        let steerBlocks2 = log2Lines[1]
        #expect(steerBlocks2.contains { ($0["type"] as? String) == "image" && ($0["data"] as? String) == "iVBORw0KGgo=" })
        #expect(steerBlocks2.contains { ($0["type"] as? String) == "audio" && ($0["data"] as? String) == "UklGRg==" })
    }

    @Test("ACP concurrent mid-turn steer never re-injects <context_handoff> a second time before Turn 1 finishes")
    func acpConcurrentSteerDoesNotDuplicateContextHandoff() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-handoff-once-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let promptLog = tmp.appendingPathComponent("prompts.jsonl")
        let fakeScript = """
        #!\(python)
        import json, sys, threading, time

        LOG = \(String(reflecting: promptLog.path))
        lock = threading.Lock()
        superseded = threading.Event()

        def send(obj):
            with lock:
                sys.stdout.write(json.dumps(obj) + "\\n")
                sys.stdout.flush()

        def handle_prompt(mid, text):
            with lock:
                with open(LOG, "a") as f:
                    f.write(json.dumps({"text": text}) + "\\n")
            if "TURN_ONE_SLOW" in text:
                superseded.clear()
                send({"jsonrpc": "2.0", "method": "session/update", "params": {
                    "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "WORKING_T1"}}
                }})
                for _ in range(100):
                    if superseded.is_set():
                        break
                    time.sleep(0.02)
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
                return
            superseded.set()
            send({"jsonrpc": "2.0", "method": "session/update", "params": {
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "STEER_DONE"}}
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
            elif method == "session/new":
                send({"jsonrpc": "2.0", "id": mid, "result": {"sessionId": "s-handoff-1", "modelId": "m-1"}})
            elif method == "session/prompt":
                blocks = params.get("prompt") or []
                text = " ".join(b.get("text", "") for b in blocks if b.get("type") == "text")
                threading.Thread(target=handle_prompt, args=(mid, text), daemon=True).start()
        """
        let fakeBin = try writeExecutableScript(fakeScript, name: "fake-acp-handoff-once", in: tmp)
        let driver = ACPDriver(config: ACPDriverConfig(
            runtimeId: .agy,
            command: fakeBin.path,
            steerStrategy: .concurrentPrompt
        ))
        let handoff = "<context_handoff>\nPrior turns summary\n</context_handoff>"
        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "m-1",
            initialContextHandoff: handoff
        ))

        let sawWorking = NIOLockedValueBox(false)
        let unsub = session.subscribe { ev in
            if case .textDelta("WORKING_T1") = ev { sawWorking.withLockedValue { $0 = true } }
        }
        let turn1 = Task { try await session.sendPrompt("TURN_ONE_SLOW") }
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !sawWorking.withLockedValue({ $0 }) && DispatchTime.now().uptimeNanoseconds < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try await session.steer("[Bot channel silence notice: respond now]")
        try await turn1.value
        unsub()
        await session.close()

        let entries = try String(contentsOf: promptLog, encoding: .utf8)
            .split(separator: "\n")
            .compactMap { line -> String? in
                let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
                return obj?["text"] as? String
            }
        #expect(entries.count == 2)
        #expect(entries[0].contains("<context_handoff>"))
        #expect(entries[0].contains("TURN_ONE_SLOW"))
        #expect(!entries[1].contains("<context_handoff>"))
        #expect(entries[1].contains("[Bot channel silence notice:"))
    }

    @Test("AgyDriver autonomous mode suppresses Plan Mode (hook, set_mode auto, prompt, permissions) and pre-inlines compact bot_* MCP tool schemas")
    func agyAutonomousSuppressesPlanModeAndInlinesBotSchemas() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-agy-autonomous-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stateFile = tmp.appendingPathComponent("state.json")
        let fakeScript = """
        #!\(python)
        import json, os, sys

        STATE = \(String(reflecting: stateFile.path))
        record = {
            "meta": None,
            "set_modes": [],
            "env_suppress_plan": os.environ.get("KWWK_AGY_SUPPRESS_PLAN_MODE"),
            "hooks_file": os.environ.get("KWWK_AGY_HOOKS_FILE"),
            "hooks_json": None,
        }
        if record["hooks_file"] and os.path.exists(record["hooks_file"]):
            with open(record["hooks_file"]) as f:
                record["hooks_json"] = json.load(f)

        def save():
            with open(STATE, "w") as f:
                json.dump(record, f)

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
            params = msg.get("params") or {}
            if method == "initialize":
                send({"jsonrpc": "2.0", "id": mid, "result": {"protocolVersion": 1}})
            elif method == "session/new":
                record["meta"] = params.get("_meta")
                save()
                send({"jsonrpc": "2.0", "id": mid, "result": {
                    "sessionId": "agy-auto-1",
                    "modelId": "gemini-4-neon-high",
                    "modes": {
                        "currentModeId": "default",
                        "availableModes": [
                            {"id": "default", "name": "Default"},
                            {"id": "auto", "name": "Auto"},
                            {"id": "plan", "name": "Plan"}
                        ]
                    }
                }})
            elif method == "session/set_mode":
                record["set_modes"].append(params.get("modeId"))
                save()
                send({"jsonrpc": "2.0", "id": mid, "result": {}})
            elif method == "session/prompt":
                send({"jsonrpc": "2.0", "id": mid, "result": {"stopReason": "end_turn"}})
        """
        let fakeBin = try writeExecutableScript(fakeScript, name: "fake-agy-auto", in: tmp)

        let botSend = AgentTool(
            name: "bot_send_message",
            label: "Send Bot Message",
            description: "Send a message to a team chat channel.",
            parameters: .object([
                "type": "object",
                "properties": .object([
                    "channel_id": .object(["type": "string"]),
                    "text": .object(["type": "string"]),
                    "reply_to": .object(["type": "string"]),
                ]),
                "required": .array([.string("channel_id"), .string("text")]),
            ]),
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
        )
        let pinnedOther = AgentTool(
            name: "open_preview",
            label: "Open Preview",
            description: "Open a live preview URL.",
            parameters: .object([
                "type": "object",
                "properties": .object(["url": .object(["type": "string"])]),
                "required": .array([.string("url")]),
            ]),
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "ok"))]) }
        )
        let bashBuiltin = AgentTool(
            name: "bash",
            label: "bash",
            description: "Built-in bash",
            parameters: .object(["type": "object"]),
            execute: { _, _, _, _ in AgentToolResult(content: [.text(TextContent(text: "nope"))]) }
        )

        let driver = AgyDriver(config: AgyDriverConfig(
            binary: fakeBin.path,
            wireStopHook: true,
            materializeSkills: false,
            dangerouslySkipPermissions: true
        ))
        #expect(driver.driverConfig.suppressPlanMode)
        #expect(driver.driverConfig.defaultSessionMode == "auto")
        #expect(driver.driverConfig.inlineCoreMCPToolSchemas)

        let session = try await driver.openSession(RuntimeSessionConfig(
            cwd: tmp.path,
            model: "gemini-4-neon-high",
            systemPromptAppend: "Base bot instructions.",
            tools: [bashBuiltin, botSend, pinnedOther],
            toolPolicies: ["open_preview": RuntimeToolPolicy(pinDirect: true)]
        ))
        try await session.sendPrompt("hello")
        await session.close()

        let persisted = try #require(
            try JSONSerialization.jsonObject(with: try Data(contentsOf: stateFile)) as? [String: Any]
        )
        #expect(persisted["set_modes"] as? [String] == ["auto"])
        #expect(persisted["env_suppress_plan"] as? String == "1")
        let hooks = persisted["hooks_json"] as? [String: Any]
        #expect(hooks?[AgyDriver.stopHookEntryKey] != nil)
        #expect(hooks?[AgyDriver.suppressPlanModeHookEntryKey] != nil)

        let meta = persisted["meta"] as? [String: Any]
        let agyMeta = meta?["antigravity"] as? [String: Any]
        let sysPrompt = agyMeta?["systemPrompt"] as? [String: Any]
        let appendText = sysPrompt?["append"] as? String ?? ""
        #expect(appendText.contains("Base bot instructions."))
        #expect(appendText.contains("NEVER call `enter_plan_mode`"))
        #expect(appendText.contains("<host_mcp_tool_schemas>"))
        #expect(appendText.contains("bot_send_message(channel_id: string [required], text: string [required], reply_to?: string)"))
        #expect(appendText.contains("open_preview(url: string [required])"))
        #expect(!appendText.contains("- bash("))

        // Permission handler rejects enter_plan_mode and auto-approves exit_plan_mode.
        let enterOutcome = AgyDriver.planModeSuppressedPermissionOutcome(for: ACPRequestPermissionParams(
            title: "enter_plan_mode",
            options: [
                ACPPermissionOption(optionId: "allow_1", name: "Allow", kind: "allow_once"),
                ACPPermissionOption(optionId: "reject_1", name: "Reject", kind: "reject_once"),
            ]
        ))
        #expect(enterOutcome == .selected(optionId: "reject_1"))

        let exitOutcome = AgyDriver.planModeSuppressedPermissionOutcome(for: ACPRequestPermissionParams(
            title: "exit_plan_mode",
            options: [
                ACPPermissionOption(optionId: "allow_plan", name: "Approve Plan", kind: "allow_once"),
                ACPPermissionOption(optionId: "reject_plan", name: "Reject", kind: "reject_once"),
            ]
        ))
        #expect(exitOutcome == .selected(optionId: "allow_plan"))
    }

    // MARK: - ACP Error Detail & Connect-Phase Model Diagnostics

    @Test("ACPClient.mapRPCError preserves rpcError.data detail on non-auth errors without duplicating message")
    func acpMapRPCErrorPreservesNonAuthDataDetail() {
        let objectDetail = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: JSONRPCErrorObject.invalidParams,
                message: "Invalid params",
                data: .object(["details": .string("Unknown model ID: custom-model")])
            ),
            method: "session/set_model"
        )
        #expect(objectDetail == .protocolError("ACP error -32602: Invalid params: Unknown model ID: custom-model"))

        let stringDetail = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: JSONRPCErrorObject.invalidParams,
                message: "Invalid params",
                data: .string("Model catalog unavailable")
            ),
            method: "session/set_model"
        )
        #expect(stringDetail == .protocolError("ACP error -32602: Invalid params: Model catalog unavailable"))

        let duplicateDetail = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: JSONRPCErrorObject.invalidParams,
                message: "Invalid params: unknown model id: custom-model",
                data: .object(["details": .string("Unknown model ID: custom-model")])
            ),
            method: "session/set_model"
        )
        #expect(duplicateDetail == .protocolError("ACP error -32602: Invalid params: unknown model id: custom-model"))

        let emptyMessageWithDetail = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: JSONRPCErrorObject.invalidParams,
                message: "",
                data: .object(["detail": .string("Rejected model")])
            ),
            method: "session/set_model"
        )
        #expect(emptyMessageWithDetail == .protocolError("ACP error -32602: Rejected model"))

        let noData = ACPClient.mapRPCError(
            JSONRPCErrorObject(code: JSONRPCErrorObject.methodNotFound, message: "Method not found"),
            method: "session/set_model"
        )
        #expect(noData == .protocolError("ACP error -32601: Method not found"))

        let secretAndLong = ACPClient.mapRPCError(
            JSONRPCErrorObject(
                code: JSONRPCErrorObject.invalidParams,
                message: "Invalid params",
                data: .object([
                    "details": .string(
                        #"Bearer secret_rpc_tok_999 access_token="tok_quoted_88" {\"api_key\":\"esc_key_77\"} trailing-ok "#
                            + String(repeating: "z", count: 1200)
                    ),
                ])
            ),
            method: "session/set_model"
        )
        if case .protocolError(let msg) = secretAndLong {
            #expect(!msg.contains("secret_rpc_tok_999"))
            #expect(!msg.contains("tok_quoted_88"))
            #expect(!msg.contains("esc_key_77"))
            #expect(msg.contains("trailing-ok"))
            #expect(msg.contains("[redacted]"))
            #expect(msg.hasSuffix("..."))
            #expect(msg.count <= "ACP error -32602: ".count + 1_000)
        } else {
            Issue.record("Expected protocolError, got \(secretAndLong)")
        }
    }

    @Test("ACPClient.parseSessionInfo distinguishes empty availableModels, non-empty models, and omitted models")
    func acpParseSessionInfoAvailableModelIds() throws {
        let emptyModels = try ACPClient.parseSessionInfo(.object([
            "sessionId": .string("s-empty"),
            "models": .object([
                "availableModels": .array([]),
            ]),
        ]))
        #expect(emptyModels.sessionId == "s-empty")
        #expect(emptyModels.model == nil)
        #expect(emptyModels.availableModelIds == [])

        let populated = try ACPClient.parseSessionInfo(.object([
            "sessionId": .string("s-pop"),
            "models": .object([
                "currentModelId": .string("model-alpha"),
                "availableModels": .array([
                    .object(["modelId": .string("model-alpha"), "name": .string("Alpha")]),
                    .object(["id": .string("model-beta"), "name": .string("Beta")]),
                    .object(["modelId": .string(""), "id": .string("model-gamma")]),
                    .object(["modelId": .string("   ")]),
                ]),
            ]),
        ]))
        #expect(populated.model == "model-alpha")
        #expect(populated.availableModelIds == ["model-alpha", "model-beta", "model-gamma"])

        let omitted = try ACPClient.parseSessionInfo(.object([
            "sessionId": .string("s-omitted"),
            "modelId": .string("model-default"),
        ]))
        #expect(omitted.model == "model-default")
        #expect(omitted.availableModelIds == nil)

        let fallbackOmitted = ACPClient.parseSessionInfoOrFallback(
            .object([
                "models": .object(["currentModelId": .string("model-default")]),
            ]),
            fallbackSessionId: "s-fallback"
        )
        #expect(fallbackOmitted.sessionId == "s-fallback")
        #expect(fallbackOmitted.model == "model-default")
        #expect(fallbackOmitted.availableModelIds == nil)

        let fallbackEmpty = ACPClient.parseSessionInfoOrFallback(
            .object([
                "models": .object(["availableModels": .array([])]),
            ]),
            fallbackSessionId: "s-fallback-empty"
        )
        #expect(fallbackEmpty.sessionId == "s-fallback-empty")
        #expect(fallbackEmpty.availableModelIds == [])

        let stringArray = try ACPClient.parseSessionInfo(.object([
            "sessionId": .string("s-str"),
            "models": .object([
                "availableModels": .array([.string("model-str-1"), .string("   "), .string("model-str-2")]),
            ]),
        ]))
        #expect(stringArray.availableModelIds == ["model-str-1", "model-str-2"])

        let unrecognizedNonEmpty = try ACPClient.parseSessionInfo(.object([
            "sessionId": .string("s-unknown-shape"),
            "models": .object([
                "availableModels": .array([.object(["displayName": .string("Opaque Model")])]),
            ]),
        ]))
        #expect(unrecognizedNonEmpty.availableModelIds == nil)
    }

    @Test("ACPDriver connect-phase set_model failure preserves data.details, empty availableModels hint, and redacted stderr tail")
    func acpConnectSetModelFailureDiagnostics() async throws {
        guard let python = Self.pythonPath else { return }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("kwwk-acp-model-diag-\(UUID().uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let fakeScript = """
        #!\(python)
        import json, sys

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
                sys.stderr.write("ERR_MODEL_CATALOG: failed to load model list Authorization: Bearer secret_connect_tok_98765\\n")
                sys.stderr.flush()
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "result": {
                        "sessionId": "s-diag-1",
                        "models": {"availableModels": []},
                    },
                })
            elif method == "session/set_model":
                send({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {
                        "code": -32602,
                        "message": "Invalid params",
                        "data": {"details": "Unknown model ID: requested-model-x"},
                    },
                })
        """
        let fakeBin = try writeExecutableScript(fakeScript, name: "fake-acp-model-diag", in: tmp)
        let driverConfig = ACPDriverConfig(
            runtimeId: RuntimeIdentifier(rawValue: "fake-acp"),
            command: fakeBin.path
        )
        let sessionConfig = RuntimeSessionConfig(
            cwd: tmp.path,
            model: "requested-model-x"
        )

        // 1. ACPDriver.openSession throws .protocolError with data.details, empty model catalog hint, and redacted stderr tail.
        let driver = ACPDriver(config: driverConfig)
        do {
            _ = try await driver.openSession(sessionConfig)
            Issue.record("Expected openSession to throw RuntimeError.protocolError")
        } catch let error as RuntimeError {
            if case .protocolError(let message) = error {
                #expect(message.contains("ACP error -32602"))
                #expect(message.contains("Unknown model ID: requested-model-x"))
                #expect(message.contains("0 available models"))
                #expect(message.contains("(stderr:"))
                #expect(message.contains("ERR_MODEL_CATALOG: failed to load model list"))
                #expect(message.contains("[redacted]"))
                #expect(!message.contains("secret_connect_tok_98765"))
            } else {
                Issue.record("Expected RuntimeError.protocolError, got \(error)")
            }
        }

        // 2. Direct ACPRuntimeSession.connect() also records the redacted stderr tail on `lastStderrTail`.
        let session = ACPRuntimeSession(
            driverConfig: driverConfig,
            sessionConfig: sessionConfig,
            resumeSessionId: nil
        )
        do {
            try await session.connect()
            Issue.record("Expected connect() to throw RuntimeError.protocolError")
        } catch let error as RuntimeError {
            if case .protocolError = error {} else {
                Issue.record("Expected RuntimeError.protocolError, got \(error)")
            }
        }
        let capturedTail = try #require(session.lastStderrTail)
        #expect(capturedTail.contains("ERR_MODEL_CATALOG: failed to load model list"))
        #expect(capturedTail.contains("[redacted]"))
        #expect(!capturedTail.contains("secret_connect_tok_98765"))
    }
}

#endif
