import Crypto
import Foundation
import KWWKAI
import KWWKAuth
import NIOConcurrencyHelpers
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// Retain through session shutdown and cleanup. Releasing a lease removes
/// its load and allows takeover, but never deletes the persistent binding.
public final class AgyAccountLease: Sendable {
    public let accountID: String
    private let locks: NIOLockedValueBox<(slot: AgyFileLock?, session: AgyFileLock?)>

    fileprivate init(accountID: String, slot: AgyFileLock, session: AgyFileLock) {
        self.accountID = accountID
        self.locks = NIOLockedValueBox((slot: slot, session: session))
    }

    public func release() {
        locks.withLockedValue {
            $0.slot = nil
            $0.session = nil
        }
    }

    deinit { release() }
}

/// Coordinates processes sharing a trusted, private local directory with flock
/// and atomic rename support. Use a stable scope per authorization domain.
public struct AgyAccountCoordinator: Sendable {
    public enum CoordinationError: Error, Equatable {
        case invalidIdentifier
        case sessionInUse
        case missingBinding
        case boundAccountUnavailable
        case noAvailableAccount
    }

    private let directory: URL

    public init(directory: URL, scopeID: String) throws {
        self.directory = directory.appendingPathComponent(try Self.key(scopeID), isDirectory: true)
        try FileManager.default.createDirectory(
            at: self.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    /// Supply only currently authorized accounts. An existing binding always
    /// wins, even for a retried first turn; a resume never creates a binding.
    public func acquire(
        sessionID: String, model: String, accountIDs: [String], resuming: Bool
    ) async throws -> AgyAccountLease {
        let session = try Self.key(sessionID)
        guard accountIDs.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            throw CoordinationError.invalidIdentifier
        }
        try Task.checkCancellation()
        // Claim the session before waiting on shared state. A competing owner
        // must fail immediately, not queue up to reopen a live session.
        let sessionURL = directory.appendingPathComponent("session-\(session).lock")
        guard let ownership = try AgyFileLock.tryAcquire(sessionURL) else {
            throw CoordinationError.sessionInUse
        }
        let transaction = try await AgyFileLock.acquire(directory.appendingPathComponent("state.lock"))
        defer { withExtendedLifetime(transaction) {} }
        try Task.checkCancellation()
        let url = directory.appendingPathComponent("state.json")
        var state = try State.read(url)
        let bound = state.bindings[session]
        if let bound {
            guard accountIDs.contains(where: { $0.utf8.elementsEqual(bound.utf8) }) else {
                throw CoordinationError.boundAccountUnavailable
            }
        } else if resuming {
            throw CoordinationError.missingBinding
        }

        // Slot files are pooled up to peak concurrency. The kernel lock, not
        // the recorded owner, determines liveness even after SIGKILL. Only the
        // transaction holder can assign slots, so free slots stay free here.
        var active: [String: Int] = [:]
        var free: (index: Int, lock: AgyFileLock)?
        for (index, owner) in state.slots.enumerated() {
            if let lock = try AgyFileLock.tryAcquire(slotURL(index)) {
                if free == nil { free = (index, lock) }
            } else {
                active[owner, default: 0] += 1
            }
        }
        let accountID: String
        if let bound {
            accountID = bound
        } else {
            let accounts = accountIDs.map { ProviderAccountDescriptor(accountId: $0, providerId: "agy") }
            guard let selected = AccountLoadBalancer.select(
                from: accounts, modelId: model,
                state: .init(activeSessionsByAccount: active, lastSelectedAtByAccount: state.lastSelected)
            ) else { throw CoordinationError.noAvailableAccount }
            accountID = selected.accountId
            state.bindings[session] = accountID
        }
        let slot: AgyFileLock
        if let free {
            slot = free.lock
            state.slots[free.index] = accountID
        } else {
            guard let lock = try AgyFileLock.tryAcquire(slotURL(state.slots.count)) else {
                throw POSIXError(.EBUSY)
            }
            slot = lock
            state.slots.append(accountID)
        }
        state.lastSelected[accountID] = Date()
        try Task.checkCancellation()
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        try Task.checkCancellation()
        return AgyAccountLease(accountID: accountID, slot: slot, session: ownership)
    }

    /// Re-read the account version inside `operation` before deciding whether
    /// to renew. Other accounts and session acquisition remain independent.
    public func withRenewalLock<T: Sendable>(
        accountID: String, operation: @Sendable () async throws -> T
    ) async throws -> T {
        let url = directory.appendingPathComponent("renew-\(try Self.key(accountID)).lock")
        let lock = try await AgyFileLock.acquire(url)
        defer { withExtendedLifetime(lock) {} }
        try Task.checkCancellation()
        return try await operation()
    }

    private func slotURL(_ index: Int) -> URL {
        directory.appendingPathComponent("slot-\(index).lock")
    }

    private static func key(_ value: String) throws -> String {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw CoordinationError.invalidIdentifier
        }
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct State: Codable {
        var bindings: [String: String] = [:]
        var lastSelected: [String: Date] = [:]
        var slots: [String] = []

        static func read(_ url: URL) throws -> Self {
            do {
                return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
            } catch CocoaError.fileReadNoSuchFile {
                return Self()
            }
        }
    }
}

/// Never unlink lock files: a waiter may already have opened the same inode.
/// Unlock before closing: a subprocess being spawned elsewhere holds a copy of
/// the descriptor until its exec, and the lock would outlive the close with it.
private final class AgyFileLock: Sendable {
    private let descriptor: Int32

    private init(_ descriptor: Int32) { self.descriptor = descriptor }
    deinit {
        _ = flock(descriptor, LOCK_UN)
        _ = close(descriptor)
    }

    static func tryAcquire(_ url: URL) throws -> AgyFileLock? {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            _ = close(fd)
            if code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return AgyFileLock(fd)
    }

    static func acquire(_ url: URL) async throws -> AgyFileLock {
        while true {
            try Task.checkCancellation()
            if let lock = try tryAcquire(url) { return lock }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }
}
