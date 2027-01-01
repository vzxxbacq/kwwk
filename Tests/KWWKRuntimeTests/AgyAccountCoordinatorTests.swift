import Foundation
import KWWKRuntime
import Testing
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

struct AgyAccountCoordinatorTests {
    private typealias Failure = AgyAccountCoordinator.CoordinationError
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func coordinator(_ scope: String = "owner") throws -> AgyAccountCoordinator {
        try AgyAccountCoordinator(directory: root, scopeID: scope)
    }

    @Test func restartAndRevocationNeverRebind() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try coordinator()
        let a = try await original.acquire(sessionID: "../session", model: "m", accountIDs: ["A"], resuming: false)
        a.release()
        a.release()
        let restarted = try coordinator()
        let resumed = try await restarted.acquire(
            sessionID: "../session", model: "changed", accountIDs: ["A", "B"], resuming: true
        )
        #expect(resumed.accountID == "A")
        resumed.release()
        for resuming in [true, false] {
            await #expect(throws: Failure.boundAccountUnavailable) {
                try await restarted.acquire(sessionID: "../session", model: "m", accountIDs: ["B"], resuming: resuming)
            }
        }
        let other = try coordinator("../owner")
        await #expect(throws: Failure.missingBinding) {
            try await other.acquire(sessionID: "../session", model: "m", accountIDs: ["A", "B"], resuming: true)
        }
        await #expect(throws: Failure.noAvailableAccount) {
            try await other.acquire(sessionID: "new", model: "m", accountIDs: [], resuming: false)
        }
        let b = try await other.acquire(sessionID: "../session", model: "m", accountIDs: ["B"], resuming: false)
        #expect(b.accountID == "B")
    }

    // A subprocess being spawned holds copies of every descriptor until its
    // exec. Duplicates of the lock files stand in for that window.
    @Test func releaseFreesLocksWhoseDescriptorsWereCopied() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try coordinator()
        let lease = try await c.acquire(sessionID: "s", model: "m", accountIDs: ["A"], resuming: false)
        var copies: [Int32] = []
        defer { copies.forEach { _ = close($0) } }
        for name in try FileManager.default.subpathsOfDirectory(atPath: root.path) where name.hasSuffix(".lock") {
            var wanted = stat()
            try #require(stat(root.appendingPathComponent(name).path, &wanted) == 0)
            for descriptor in Int32(3)..<1024 {
                var opened = stat()
                guard fstat(descriptor, &opened) == 0,
                      opened.st_dev == wanted.st_dev, opened.st_ino == wanted.st_ino,
                      !copies.contains(descriptor) else { continue }
                copies.append(dup(descriptor))
            }
        }
        #expect(copies.count == 2)
        lease.release()
        let again = try await c.acquire(sessionID: "s", model: "m", accountIDs: ["A"], resuming: true)
        again.release()
    }

    @Test func concurrentLoadAndRelease() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let leases = try await withThrowingTaskGroup(of: AgyAccountLease.self) { group in
            for i in 0..<10 {
                group.addTask {
                    try await coordinator().acquire(
                        sessionID: "s\(i)", model: "m", accountIDs: ["B", "A"], resuming: false
                    )
                }
            }
            var result: [AgyAccountLease] = []
            for try await lease in group { result.append(lease) }
            return result
        }
        defer { leases.forEach { $0.release() } }
        #expect(leases.filter { $0.accountID == "A" }.count == 5)
        let a = try #require(leases.first { $0.accountID == "A" })
        a.release()
        a.release()
        let c = try coordinator()
        // Touch A without retaining its lease. With a leaked slot LRU would select B.
        _ = try await c.acquire(sessionID: "temporary", model: "m", accountIDs: ["A"], resuming: false)
        let next = try await c.acquire(sessionID: "next", model: "m", accountIDs: ["A", "B"], resuming: false)
        #expect(next.accountID == "A")
    }

    @Test func cancelledAcquisitionLeavesNoBinding() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try coordinator()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await c.acquire(sessionID: "s", model: "m", accountIDs: ["A"], resuming: false)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: Failure.missingBinding) {
            try await c.acquire(sessionID: "s", model: "m", accountIDs: ["A"], resuming: true)
        }
    }

    @Test func renewalCancellation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try coordinator()
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let holder = Task {
            defer { signal.finish() }
            try await c.withRenewalLock(accountID: "A") {
                signal.yield()
                try await Task.sleep(for: .seconds(30))
            }
        }
        for await _ in entered { break }
        let independent = try await coordinator("other").withRenewalLock(accountID: "A") { 42 }
        #expect(independent == 42)
        holder.cancel()
        await #expect(throws: CancellationError.self) { try await holder.value }
        try await c.withRenewalLock(accountID: "A") {}
    }

    // SwiftPM runs Swift Testing in its own executable. Re-enter just this
    // fixture so the child exercises the actual runtime, not a lock imitation.
    @Test func agyLeaseChild() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["KWWK_TEST_AGY_ROOT"], let id = env["KWWK_TEST_AGY_ID"] else { return }
        let root = URL(fileURLWithPath: path)
        let c = try AgyAccountCoordinator(directory: root, scopeID: "owner")
        let lease = try await c.acquire(sessionID: id, model: "m", accountIDs: [id], resuming: false)
        defer { lease.release() }
        try await c.withRenewalLock(accountID: id) {
            try Data().write(to: root.appendingPathComponent(id))
            try await Task.sleep(for: .seconds(30))
        }
    }

    private func spawn(_ id: String) async throws -> Process {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        // SwiftPM's macOS loader takes an explicit bundle path on newer
        // toolchains; older loaders use the first positional argument.
        let args = CommandLine.arguments.dropFirst()
        var loader = Array(args.prefix { !$0.hasPrefix("-") })
        if let index = args.firstIndex(of: "--test-bundle-path") {
            loader = Array(args[index...].prefix(2))
        }
        child.arguments = loader + ["--testing-library", "swift-testing", "--filter", "agyLeaseChild"]
        var environment = ProcessInfo.processInfo.environment.filter {
            $0.key == "DYLD_FRAMEWORK_PATH" || $0.key == "DYLD_LIBRARY_PATH"
        }
        environment["KWWK_TEST_AGY_ROOT"] = root.path
        environment["KWWK_TEST_AGY_ID"] = id
        child.environment = environment
        try child.run()
        var started = false
        defer { if !started { stop(child) } }
        let deadline = ContinuousClock.now + .seconds(10)
        while !FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path) {
            guard child.isRunning, ContinuousClock.now < deadline else {
                throw POSIXError(.ETIMEDOUT)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        started = true
        return child
    }

    private func stop(_ child: Process) {
        if child.isRunning { _ = kill(child.processIdentifier, SIGKILL) }
        child.waitUntilExit()
    }

    @Test func processDeathReclaimsOnlyItsOwnLocks() async throws {
        guard ProcessInfo.processInfo.environment["KWWK_TEST_AGY_ROOT"] == nil else { return }
        defer { try? FileManager.default.removeItem(at: root) }
        let c = try coordinator()
        let a = try await spawn("A")
        defer { if a.isRunning { stop(a) } }
        for resuming in [false, true] {
            await #expect(throws: Failure.sessionInUse) {
                try await c.acquire(sessionID: "A", model: "m", accountIDs: ["A", "B"], resuming: resuming)
            }
        }
        // A second session can share the same account while the child holds
        // both its own session lock and the account's renewal lock.
        let parallel = try await c.acquire(sessionID: "parallel", model: "m", accountIDs: ["A"], resuming: false)
        #expect(parallel.accountID == "A")
        #expect(a.isRunning)
        parallel.release()
        // Make A the LRU: only a live child lease should divert new work to B.
        let touch = try await c.acquire(sessionID: "touch", model: "m", accountIDs: ["B"], resuming: false)
        touch.release()
        let spread = try await c.acquire(sessionID: "spread", model: "m", accountIDs: ["A", "B"], resuming: false)
        #expect(spread.accountID == "B")
        spread.release()
        let b = try await spawn("B")
        defer { stop(b) }
        stop(a)
        #expect(a.terminationReason == .uncaughtSignal)
        #expect(a.terminationStatus == SIGKILL)
        await #expect(throws: Failure.sessionInUse) {
            try await c.acquire(sessionID: "B", model: "m", accountIDs: ["B"], resuming: true)
        }
        try await c.withRenewalLock(accountID: "A") {}
        let restored = try await c.acquire(sessionID: "A", model: "m", accountIDs: ["A", "B"], resuming: true)
        #expect(restored.accountID == "A")
        restored.release()
        let next = try await c.acquire(sessionID: "fresh", model: "m", accountIDs: ["A", "B"], resuming: false)
        #expect(next.accountID == "A")
        let waiter = Task { try await c.withRenewalLock(accountID: "B") { 1 } }
        try await Task.sleep(for: .milliseconds(100))
        waiter.cancel()
        await #expect(throws: CancellationError.self) { try await waiter.value }
        #expect(b.isRunning)
    }
}
