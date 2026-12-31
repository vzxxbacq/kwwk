import Foundation
import KWWKAI
import NIOConcurrencyHelpers
#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// SDK-safe default shell for command execution. CLI entry points may override
/// this with the user's configured shell after explicitly opting into CLI
/// ambient behavior.
#if os(iOS)
/// The launcher exports physical bootstrap directories in PATH. Swift does
/// not share a RootHide shell's virtual filesystem view. Retain fixed probes
/// for direct invocation on other bootstrap layouts.
public let kwwkDefaultShellPath: String = {
    let pathShells = (ProcessInfo.processInfo.environment["PATH"] ?? "")
        .split(separator: ":").filter { $0.hasPrefix("/") }.map { "\($0)/sh" }
    let candidates = pathShells + ["/var/jb/bin/sh", "/bin/sh", "/var/jb/usr/bin/sh", "/usr/bin/sh"]
    return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/bin/sh"
}()
#else
/// Prefer GNU bash when executable so brace expansion (`{a,b}`), `pipefail`,
/// `[[ ... ]]`, and other standard bash features work out of the box instead
/// of failing under dash or BusyBox `/bin/sh`. Falls back to `/bin/sh` when
/// bash is absent.
public let kwwkDefaultShellPath: String = resolveDefaultShellPath()
#endif

/// Resolves the default shell binary from ordered candidates, preferring bash
/// when executable and falling back to `/bin/sh`.
func resolveDefaultShellPath(
    candidates: [String] = ["/bin/bash", "/usr/bin/bash", "/bin/sh"],
    isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
) -> String {
    candidates.first(where: isExecutable) ?? "/bin/sh"
}

/// Runtime command boundary for shell-enabled coding tools.
///
/// `.buildAndTestOnly` is intentionally conservative: it accepts one direct
/// build/test process on a single line and rejects shell composition,
/// redirection, expansion, comments, environment variables that change which
/// program, library or startup script runs, and executables outside the
/// workspace and PATH before a process is spawned. Commands are read with
/// POSIX shell rules, so every command is rejected when the tool runs a shell
/// of another family, such as fish. It is an accidental-destruction guard for
/// specialist agents, not an OS sandbox; the selected build system, and the
/// options given to it, still execute trusted project code.
public enum BashCommandPolicy: Sendable, Equatable {
    case unrestricted
    case buildAndTestOnly
}

public struct BashToolOptions: Sendable {
    /// Legacy pipe-based executor used when `manager` is nil. Tests can
    /// inject a fake here.
    public var operations: BashOperations
    /// Soft foreground timeout. When a `BackgroundTaskManager` is attached
    /// and `autoBackgroundOnTimeout` is true, the command flips to
    /// background on this deadline instead of erroring.
    public var defaultTimeoutSeconds: Int
    /// Maximum allowed user-supplied `timeout` (seconds). A larger `timeout`
    /// is silently lowered, not rejected, so this is also the longest any one
    /// call can keep the model waiting: with a `BackgroundTaskManager`
    /// attached the command flips to the background at that point even
    /// though the model asked for a foreground run; without one it fails as
    /// an ordinary timeout. Hosts with a runtime-wide wait cap
    /// (`CodingAgentConfig.maxTaskTimeoutSeconds`) fold it into this and
    /// `defaultTimeoutSeconds`.
    public var maxTimeoutSeconds: Int
    /// Opt-in background support. When set, the tool exposes
    /// `run_in_background` + auto-backgrounds foreground runs that exceed
    /// `timeout`.
    public var manager: BackgroundTaskManager?
    public var sessionId: String?
    public var autoBackgroundOnTimeout: Bool
    /// Hard ceiling for background-task runtime (seconds). Passed to the
    /// Manager so even runaway processes eventually get cancelled.
    public var hardTimeoutSeconds: Int
    /// Shell for the `-c <command>` invocation (used by file-based paths;
    /// the `operations` executor may use its own shell).
    public var shellPath: String
    /// Exact environment passed to spawned shell processes.
    public var environment: [String: String]
    /// Optional runtime restriction applied after schema validation and any
    /// `beforeToolCall` argument rewrite, immediately before execution.
    public var commandPolicy: BashCommandPolicy

    public init(
        environment: [String: String],
        operations: BashOperations? = nil,
        defaultTimeoutSeconds: Int = 120,
        maxTimeoutSeconds: Int = 600,
        manager: BackgroundTaskManager? = nil,
        sessionId: String? = nil,
        autoBackgroundOnTimeout: Bool = true,
        hardTimeoutSeconds: Int = BashBackgroundRunner.defaultHardTimeoutSeconds,
        shellPath: String = kwwkDefaultShellPath,
        commandPolicy: BashCommandPolicy = .unrestricted
    ) {
        self.operations = operations ?? LocalBashOperations(
            shellPath: shellPath,
            environment: environment
        )
        self.defaultTimeoutSeconds = defaultTimeoutSeconds
        self.maxTimeoutSeconds = maxTimeoutSeconds
        self.manager = manager
        self.sessionId = sessionId
        self.autoBackgroundOnTimeout = autoBackgroundOnTimeout
        self.hardTimeoutSeconds = hardTimeoutSeconds
        self.shellPath = shellPath
        self.environment = environment
        self.commandPolicy = commandPolicy
    }
}

public func createBashTool(cwd: String, options: BashToolOptions) -> AgentTool {
    let hasManager = options.manager != nil
    let ops: BashOperations = {
        if let local = options.operations as? LocalBashOperations, local.cwd == nil {
            return LocalBashOperations(
                cwd: cwd,
                shellPath: local.shellPath,
                environment: options.environment
            )
        }
        return options.operations
    }()

    let maxTimeoutSec = max(1, options.maxTimeoutSeconds)
    let defaultTimeoutSec = min(max(1, options.defaultTimeoutSeconds), maxTimeoutSec)
    let manager = options.manager
    let sessionId = options.sessionId
    let autoBg = options.autoBackgroundOnTimeout
    let hardTimeoutSec = options.hardTimeoutSeconds
    let shellPath = options.shellPath
    let environment = options.environment
    let commandPolicy = options.commandPolicy

    var tool = AgentTool(
        name: "bash",
        label: "bash",
        description: bashToolDescription(
            hasManager: hasManager,
            cwd: cwd,
            hardTimeoutSec: hardTimeoutSec,
            maxTimeoutSec: maxTimeoutSec
        ),
        parameters: bashToolParameters(
            hasManager: hasManager,
            defaultTimeoutSec: defaultTimeoutSec,
            maxTimeoutSec: maxTimeoutSec
        ),
        interruptible: hasManager && autoBg,
        execute: { _, args, cancellation, _ in
            if cancellation?.isCancelled == true,
               !(hasManager && autoBg && cancellation?.reason == "steering")
            {
                throw CodingToolError.aborted
            }
            let input = try BashInput.parse(
                args,
                defaultTimeoutSec: defaultTimeoutSec,
                maxTimeoutSec: maxTimeoutSec
            )
            // Dispatch: background spawn → foreground-with-auto-flip → legacy pipe.
            // Only the first two paths need a manager; without one we fall
            // through to the pre-background pipe executor so older callers
            // keep working. A custom `operations` executor's shell is unknown.
            let usesManagerShell = manager != nil && (input.runInBackground || autoBg)
            let localOps = usesManagerShell ? nil : ops as? LocalBashOperations
            try validateBashCommand(
                input.command,
                policy: commandPolicy,
                shellPath: usesManagerShell ? shellPath : localOps?.shellPath,
                environment: localOps?.environment ?? environment
            )

            if input.runInBackground, let manager {
                return await runBashInBackground(
                    input: input,
                    manager: manager,
                    sessionId: sessionId,
                    cwd: cwd,
                    shellPath: shellPath,
                    environment: environment,
                    hardTimeoutSeconds: hardTimeoutSec
                )
            }
            if let manager, autoBg {
                return try await runBashForegroundWithFlip(
                    input: input,
                    manager: manager,
                    sessionId: sessionId,
                    cwd: cwd,
                    shellPath: shellPath,
                    environment: environment,
                    hardTimeoutSeconds: hardTimeoutSec,
                    cancellation: cancellation
                )
            }
            return try await runBashLegacy(
                input: input,
                ops: ops,
                cancellation: cancellation
            )
        }
    )
    tool.codingToolCapabilities = .bash
    return tool
}

// MARK: - Schema

private func bashToolDescription(
    hasManager: Bool,
    cwd: String,
    hardTimeoutSec: Int,
    maxTimeoutSec: Int
) -> String {
    let outputGuidance = "Inline output is already bounded. Do not append `head` or `tail` merely to truncate output; use them only when they are part of the command's actual intent."
    if hasManager {
        let hardLimit = hardTimeoutSec > 0 ? " Background runtime limit: \(hardTimeoutSec)s." : ""
        let capNote = " No foreground command waits longer than \(maxTimeoutSec)s, whatever `timeout` says; slower commands or ones interrupted by a new message move to the background with no work lost."
        return """
        Execute a shell command. Runs in \(cwd) by default. Stdout and stderr are returned on completion.

        \(outputGuidance)

        Run commands in the foreground when you need their output before the next step. Use run_in_background=true when you have independent concurrent work to do while a long command (install, build, test suite) runs. Background commands return a task ID immediately and notify you on completion. Use task_list({}) for bounded live status and task_read({"task_id":"...","offset":0,"limit":8192}) for manager-authorized stdout/stderr inspection; for searching a large log, grep the raw output file whose path the tool reports. Do NOT poll or sleep merely to retrieve output.

        Foreground commands that exceed the `timeout` or are interrupted by a new incoming message are automatically moved to the background (the process keeps running — no work is lost) and you are notified on completion.\(capNote)\(hardLimit)
        """
    }
    return "Execute a shell command and return its output. Commands are limited to \(maxTimeoutSec)s of runtime, whatever `timeout` says; slower ones fail with a timeout. \(outputGuidance)"
}

private func bashToolParameters(
    hasManager: Bool,
    defaultTimeoutSec: Int,
    maxTimeoutSec: Int
) -> JSONValue {
    var props: [String: JSONValue] = [
        "command": ["type": "string"],
        "timeout": .object([
            "type": .string("number"),
            "description": .string("Seconds before the foreground soft timeout. When a background manager is attached, the command auto-moves to background at this point. Default \(defaultTimeoutSec), max \(maxTimeoutSec) (a larger value is lowered to \(maxTimeoutSec), not rejected)."),
            "minimum": .int(1),
            "maximum": .int(maxTimeoutSec),
        ]),
    ]
    if hasManager {
        props["description"] = [
            "type": "string",
            "description": "Short active-voice description of what this command does (e.g. \"Install deps\", \"Run tests\"). Shown to the user; helps identify background tasks.",
        ]
        props["run_in_background"] = [
            "type": "boolean",
            "description": "If true, start the command in the background and return immediately with a task id. You will be notified on completion. Do NOT use '&' at the end of the command.",
        ]
    }
    return .object([
        "type": .string("object"),
        "properties": .object(props),
        "required": .array([.string("command")]),
    ])
}

// MARK: - Input parsing

/// Validated view of the `bash` tool arguments. Centralizes the JSONValue
/// unpacking so the dispatch code reads like business logic.
private struct BashInput {
    let command: String
    let description: String?
    /// Seconds, already clamped to `[1, maxTimeoutSec]`.
    let timeoutSeconds: Int
    let runInBackground: Bool

    static func parse(
        _ args: JSONValue,
        defaultTimeoutSec: Int,
        maxTimeoutSec: Int
    ) throws -> BashInput {
        guard case .object(let obj) = args,
              case .string(let command) = obj["command"] ?? .null else {
            throw CodingToolError.invalidArgument("bash: `command` is required")
        }
        let description: String? = {
            if case .string(let s) = obj["description"] ?? .null {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }()
        let timeoutSec: Int = {
            let raw: Int
            if case .int(let v) = obj["timeout"] ?? .null { raw = v }
            else if case .double(let v) = obj["timeout"] ?? .null, let n = clampedToolInt(v) { raw = n }
            else { raw = defaultTimeoutSec }
            return min(max(raw, 1), maxTimeoutSec)
        }()
        let runInBg: Bool = {
            if case .bool(let b) = obj["run_in_background"] ?? .null { return b }
            return false
        }()
        return BashInput(
            command: command,
            description: description,
            timeoutSeconds: timeoutSec,
            runInBackground: runInBg
        )
    }
}

private func validateBashCommand(
    _ command: String,
    policy: BashCommandPolicy,
    shellPath: String?,
    environment: [String: String]
) throws {
    guard policy == .buildAndTestOnly else { return }
    do {
        // The parser below follows POSIX sh; another shell language could
        // run the same text as different commands.
        if let shellPath, !SpawnedBashProcess.isBourneShell(shellPath) {
            throw RestrictedBashCommandError(
                message: "shell '\(URL(fileURLWithPath: shellPath).lastPathComponent)' "
                    + "does not use POSIX sh syntax"
            )
        }
        let words = try restrictedShellWords(command)
        try validateBuildAndTestWords(words, environment: environment)
    } catch let error as RestrictedBashCommandError {
        throw CodingToolError.invalidArgument(
            "bash: command rejected by build-and-test policy: \(error.message). "
                + "Run one direct build/test command per call; bash already runs in the "
                + "workspace and captures bounded stdout/stderr without pipes or redirection."
        )
    }
}

private struct RestrictedBashCommandError: Error {
    var message: String
}

/// One shell word as the restricted parser read it.
private struct RestrictedShellWord {
    /// The argument the program receives once quotes and escapes are removed.
    var text: String
    /// The word as written, quotes and escapes included.
    var source: String
    /// False when the shell may still rewrite the word: an unquoted glob
    /// character, or an unquoted `~` at its start.
    var isLiteral: Bool

    /// The `NAME=value` this word assigns when it leads a command. The shell
    /// reads it as an assignment only when the name is written bare.
    var assignment: (name: String, value: String)? {
        guard let equal = source.unicodeScalars.firstIndex(of: "="),
              isShellName(String(String.UnicodeScalarView(source.unicodeScalars[..<equal])))
        else { return nil }
        return splitAssignment(text)
    }
}

/// Parse one shell command into words while rejecting composition before the
/// shell sees it. Quotes and backslash escapes remain available for ordinary
/// arguments, but anything that could add a second process, write an
/// arbitrary path, or make the shell read the words differently is forbidden:
/// operators, control characters such as newlines, comments, and `$` or
/// backtick expansions. Only space and tab separate words, as in the shell.
/// This is deliberately smaller than a shell grammar so unsupported syntax
/// fails closed.
///
/// The command is read one Unicode scalar at a time, not one `Character`:
/// the shell reads bytes, and a combining mark after `'` or a prepended mark
/// before `;` would otherwise fold an ASCII quote or operator into a
/// `Character` that no longer equals it. Every shell metacharacter is ASCII,
/// and UTF-8 never encodes another scalar with an ASCII byte.
private func restrictedShellWords(_ command: String) throws -> [RestrictedShellWord] {
    enum Quote: Equatable {
        case none
        case single
        case double
    }

    let scalars = Array(command.unicodeScalars)
    var quote = Quote.none
    var escaped = false
    var inWord = false
    var text = String.UnicodeScalarView()
    var source = String.UnicodeScalarView()
    var isLiteral = true
    var words: [RestrictedShellWord] = []

    func reject(_ syntax: Unicode.Scalar) throws -> Never {
        throw RestrictedBashCommandError(
            message: "shell operator '\(syntax)' is not allowed"
        )
    }

    func rejectExpansion(before next: Unicode.Scalar?) throws -> Never {
        throw RestrictedBashCommandError(
            message: next == "(" ? "command substitution is not allowed" : "shell expansion is not allowed"
        )
    }

    func finishWord() {
        guard inWord else { return }
        words.append(RestrictedShellWord(
            text: String(text),
            source: String(source),
            isLiteral: isLiteral
        ))
        inWord = false
        text = String.UnicodeScalarView()
        source = String.UnicodeScalarView()
        isLiteral = true
    }

    var index = 0
    while index < scalars.count {
        let scalar = scalars[index]
        let next = index + 1 < scalars.count ? scalars[index + 1] : nil
        index += 1
        if isRestrictedControlCharacter(scalar) {
            throw RestrictedBashCommandError(
                message: "control characters such as newlines are not allowed"
            )
        }
        if quote == .none, !escaped, scalar == " " || scalar == "\t" {
            finishWord()
            continue
        }
        let startsWord = !inWord
        inWord = true
        source.append(scalar)
        if escaped {
            // Inside double quotes a backslash escapes only `$`, a backtick,
            // `"` and `\`; before anything else the shell keeps it.
            if quote == .double, !"$`\"\\".unicodeScalars.contains(scalar) {
                text.append("\\")
            }
            text.append(scalar)
            escaped = false
            continue
        }

        switch quote {
        case .single:
            if scalar == "'" { quote = .none }
            else { text.append(scalar) }

        case .double:
            if scalar == "\"" {
                quote = .none
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == "`" {
                try rejectExpansion(before: "(")
            } else if scalar == "$", dollarStartsExpansion(before: next, quoted: true) {
                try rejectExpansion(before: next)
            } else {
                text.append(scalar)
            }

        case .none:
            if scalar == "'" {
                quote = .single
            } else if scalar == "\"" {
                quote = .double
            } else if scalar == "\\" {
                escaped = true
            } else if scalar == "`" {
                try rejectExpansion(before: "(")
            } else if scalar == "$", dollarStartsExpansion(before: next, quoted: false) {
                try rejectExpansion(before: next)
            } else if scalar == "#", startsWord {
                throw RestrictedBashCommandError(message: "shell comments are not allowed")
            } else if ";|&><(){}".unicodeScalars.contains(scalar) {
                try reject(scalar)
            } else {
                if "*?[".unicodeScalars.contains(scalar) || (scalar == "~" && startsWord) {
                    isLiteral = false
                }
                text.append(scalar)
            }
        }
    }

    guard quote == .none, !escaped else {
        throw RestrictedBashCommandError(message: "unterminated quote or escape")
    }
    finishWord()
    guard !words.isEmpty else {
        throw RestrictedBashCommandError(message: "command is empty")
    }
    return words
}

/// C0 and C1 control characters other than tab, and DEL. A newline or
/// carriage return ends the command for the shell and NUL truncates it.
private func isRestrictedControlCharacter(_ scalar: Unicode.Scalar) -> Bool {
    (scalar.value < 0x20 && scalar != "\t") || (0x7F...0x9F).contains(scalar.value)
}

/// Whether a `$` followed by `next` starts an expansion in some Bourne shell.
/// Before anything else (a space, `/`, `|`, a closing quote, the end of the
/// command) `$` stays literal, which keeps anchors such as `^TestFoo$`. A
/// shell may read the bytes of a non-ASCII character as part of a name, so
/// one of those counts as an expansion too.
private func dollarStartsExpansion(before next: Unicode.Scalar?, quoted: Bool) -> Bool {
    guard let next else { return false }
    if !next.isASCII || isASCIIAlphanumeric(next) || "_{([@*#?-$!~^=+".unicodeScalars.contains(next) {
        return true
    }
    return !quoted && (next == "'" || next == "\"")
}

private func isASCIIAlphanumeric(_ scalar: Unicode.Scalar) -> Bool {
    ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar) || ("0"..."9").contains(scalar)
}

private func validateBuildAndTestWords(
    _ originalWords: [RestrictedShellWord],
    environment: [String: String]
) throws {
    var words = originalWords[...]
    // A leading `time` is a reserved word in bash, zsh and ksh, which then
    // read the words after it as a new command, assignments included. dash
    // runs /usr/bin/time instead, which takes the next word as the program.
    // An assignment there means something different to each, so it is
    // rejected.
    if words.first?.text == "time" {
        words.removeFirst()
        if let assignment = words.first?.assignment {
            throw RestrictedBashCommandError(
                message: "environment variable '\(assignment.name)' after 'time' is not allowed"
            )
        }
    }
    while let assignment = words.first?.assignment {
        try validateEnvironmentAssignment(assignment)
        words.removeFirst()
    }
    if words.first?.text == "env" {
        words.removeFirst()
        // env stops reading options at `--` and at its first assignment.
        var readsOptions = true
        while let first = words.first {
            if readsOptions, ["-i", "-", "--ignore-environment"].contains(first.text) {
                words.removeFirst()
            } else if readsOptions, first.text == "--" {
                readsOptions = false
                words.removeFirst()
            } else if readsOptions, startsWithDash(first.text) {
                throw RestrictedBashCommandError(
                    message: "env option '\(first.text)' is not allowed"
                )
            } else if let assignment = splitAssignment(first.text) {
                // env reads every word with `=` before the command as an
                // assignment, whatever its name.
                guard isShellName(assignment.name) else {
                    throw RestrictedBashCommandError(
                        message: "environment variable '\(assignment.name)' is not allowed"
                    )
                }
                try validateEnvironmentAssignment(assignment)
                readsOptions = false
                words.removeFirst()
            } else {
                break
            }
        }
    }
    // In `CI=1 time swift test`, /usr/bin/time starts the next word as the
    // program. A word with `=` there is rejected as the executable below,
    // however a shell reads it.
    if words.first?.text == "time" { words.removeFirst() }
    guard !words.isEmpty else {
        throw RestrictedBashCommandError(message: "missing build/test executable")
    }

    if words.first?.text == "xcrun" {
        words.removeFirst()
        // An option taking a value, such as `--toolchain`, would leave that
        // value where the tool name is checked.
        let xcrunOptions = [
            "-v", "--verbose", "-l", "--log", "-n", "--no-cache", "-k", "--kill-cache", "-r", "--run",
        ]
        while let option = words.first?.text, startsWithDash(option) {
            guard xcrunOptions.contains(option) else {
                throw RestrictedBashCommandError(
                    message: "xcrun option '\(option)' is not allowed"
                )
            }
            words.removeFirst()
        }
    }
    let leadingTexts = words.prefix(2).map(\.text)
    if leadingTexts == ["bundle", "exec"]
        || leadingTexts == ["poetry", "run"]
        || leadingTexts == ["uv", "run"] {
        words.removeFirst(2)
    }
    guard let executableWord = words.first else {
        throw RestrictedBashCommandError(message: "missing build/test executable")
    }
    try validateExecutableWord(executableWord, environment: environment)
    let executable = executableWord.text.utf8.split(separator: UInt8(ascii: "/")).last
        .map { String(decoding: $0, as: UTF8.self).lowercased() } ?? ""
    let arguments = words.dropFirst().map(\.text)
    let loweredArguments = arguments.map { $0.lowercased() }

    let destructiveWords = [
        "clean", "distclean", "clobber", "purge", "reset", "install", "uninstall",
    ]
    if let destructive = loweredArguments.first(where: { argument in
        destructiveWords.contains(argument)
            || destructiveWords.contains { argument.contains("--\($0)") }
    }) {
        throw RestrictedBashCommandError(
            message: "destructive build argument '\(destructive)' is not allowed"
        )
    }

    let accepted: Bool
    switch executable {
    case "swift":
        accepted = loweredArguments.first.map { ["build", "test"].contains($0) } ?? false
    case "python", "python3":
        accepted = loweredArguments.count >= 2
            && loweredArguments[0] == "-m"
            && ["pytest", "unittest", "tox", "nox"].contains(loweredArguments[1])
    case "npm", "pnpm", "yarn", "bun":
        accepted = packageManagerArgumentsAreBuildOrTest(loweredArguments)
    case "cargo":
        accepted = loweredArguments.first.map {
            ["build", "test", "check", "clippy", "bench"].contains($0)
        } ?? false
    case "go":
        accepted = loweredArguments.first.map {
            ["build", "test", "vet"].contains($0)
        } ?? false
    case "dotnet":
        accepted = loweredArguments.first.map { ["build", "test"].contains($0) } ?? false
    case "mix":
        accepted = loweredArguments.first.map { ["compile", "test"].contains($0) } ?? false
    case "cmake":
        // cmake builds only when `--build` or `--workflow` comes first;
        // otherwise it runs another mode, such as `-E rm` or `-P <script>`.
        accepted = loweredArguments.first.map { ["--build", "--workflow"].contains($0) } ?? false
    case "make", "gmake", "ninja":
        accepted = makeLikeArgumentsAreBuildOrTest(loweredArguments)
    case "xcodebuild":
        accepted = !loweredArguments.contains("clean")
    case "gradle", "gradlew", "mvn", "mvnw", "bazel", "buck", "buck2":
        accepted = loweredArguments.contains { buildOrTestToken($0) }
    case "pytest", "py.test", "tox", "nox", "rspec", "rake", "jest", "vitest", "mocha", "ctest":
        accepted = true
    default:
        accepted = false
    }

    guard accepted else {
        throw RestrictedBashCommandError(
            message: "executable '\(executable)' is not an allowed build/test invocation"
        )
    }
}

/// Variables that pick which program, shared library or startup script runs,
/// or that load code into every interpreter a build starts, compared without
/// case because zsh ties `path` to `PATH`. The list covers the common ways to
/// run code from outside the build and is not exhaustive. Settings read by one
/// build tool, such as `CC`, `RUSTC_WRAPPER`, `RUSTFLAGS` or `JAVA_HOME`, stay
/// allowed: that tool's own command-line options reach the same settings.
/// `HOME` stays allowed too, although it also moves where tools read their
/// configuration and where Python finds user-installed packages.
private let restrictedEnvironmentNames: Set<String> = [
    // Program lookup, including the toolchain and SDK Xcode's shims pick.
    "PATH", "SHELL", "DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT",
    // Shell startup and tracing.
    "ENV", "ZDOTDIR", "SHELLOPTS", "BASHOPTS", "PS4", "PROMPT_COMMAND", "IFS",
    // Interpreter startup code.
    "NODE_OPTIONS", "PYTHONHOME", "PYTHONSTARTUP", "PYTHONUSERBASE", "RUBYOPT", "PERL5OPT",
    "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS",
]

/// Dynamic loader settings, bash settings such as `BASH_ENV`, and git
/// settings, several of which run commands whenever a package manager calls
/// git.
private let restrictedEnvironmentPrefixes = ["LD_", "DYLD_", "BASH_", "GIT_"]

/// Module search paths. Workspace paths load project code, which the build
/// runs anyway; any other path would load code from elsewhere.
private let workspaceOnlyEnvironmentNames: Set<String> = [
    "PYTHONPATH", "NODE_PATH", "RUBYLIB", "PERL5LIB", "PERLLIB",
]

private func validateEnvironmentAssignment(
    _ assignment: (name: String, value: String)
) throws {
    let name = assignment.name.uppercased()
    if restrictedEnvironmentNames.contains(name)
        || restrictedEnvironmentPrefixes.contains(where: { name.hasPrefix($0) }) {
        throw RestrictedBashCommandError(
            message: "environment variable '\(assignment.name)' is not allowed"
        )
    }
    // Split as bytes, as the loader does, so no mark next to a `:` hides it.
    if workspaceOnlyEnvironmentNames.contains(name),
       !assignment.value.utf8.split(separator: UInt8(ascii: ":"))
           .allSatisfy({ isWorkspaceRelativePath(Array($0)) }) {
        throw RestrictedBashCommandError(
            message: "environment variable '\(assignment.name)' may only list workspace paths"
        )
    }
}

/// The executable word must name a program. A word that starts with `-` is an
/// option, such as one left after `uv run`; a word with `=` is one a shell
/// may read as an assignment, such as `NAME+=value`, before running the next
/// word as the program; and a word with `:` may be read as a URL, such as
/// `https://host/pytest`, which `uv run` downloads and runs as a script.
///
/// A path to the executable must stay in the workspace (relative, without
/// `..`) or sit in a directory on the host's PATH, so an allowed tool name
/// cannot run a same-named program from anywhere else. The word must be
/// literal, since a glob or `~` lets the shell pick the file. Paths are
/// compared as bytes, as the kernel reads them.
private func validateExecutableWord(
    _ word: RestrictedShellWord,
    environment: [String: String]
) throws {
    guard word.isLiteral else {
        throw RestrictedBashCommandError(
            message: "executable '\(word.text)' must be written literally"
        )
    }
    let path = Array(word.text.utf8)
    guard !startsWithDash(word.text),
          !path.contains(UInt8(ascii: "=")),
          !path.contains(UInt8(ascii: ":")) else {
        throw RestrictedBashCommandError(
            message: "'\(word.text)' is not a build/test executable"
        )
    }
    guard path.contains(slashByte) else { return }
    let allowed: Bool
    if path.first == slashByte {
        let searchDirectories = (environment["PATH"] ?? "").utf8
            .split(separator: UInt8(ascii: ":"))
            .filter { $0.first == slashByte }
            .compactMap { plainPathComponents(Array($0)) }
        allowed = plainPathComponents(path).map { components in
            searchDirectories.contains(Array(components.dropLast()))
        } ?? false
    } else {
        allowed = isWorkspaceRelativePath(path)
    }
    guard allowed else {
        throw RestrictedBashCommandError(
            message: "executable path '\(word.text)' is outside the workspace and PATH"
        )
    }
}

private let slashByte = UInt8(ascii: "/")

/// The components of a UTF-8 `path` without empty or `.` parts, or nil when
/// it climbs with `..`.
private func plainPathComponents(_ path: [UInt8]) -> [[UInt8]]? {
    let components = path.split(separator: slashByte).map(Array.init).filter { $0 != Array(".".utf8) }
    return components.contains(Array("..".utf8)) ? nil : components
}

/// A relative UTF-8 path that cannot leave the working directory. A leading
/// `~` or `=` is refused because a shell may expand it to a path elsewhere:
/// `~` to a home directory and, in zsh, `=name` to a program on PATH.
private func isWorkspaceRelativePath(_ path: [UInt8]) -> Bool {
    if let first = path.first, [slashByte, UInt8(ascii: "~"), UInt8(ascii: "=")].contains(first) {
        return false
    }
    return plainPathComponents(path) != nil
}

/// Whether a program reads `word` as an option: its first byte is `-`.
private func startsWithDash(_ word: String) -> Bool {
    word.utf8.first == UInt8(ascii: "-")
}

/// Split `NAME=value` at its first `=`.
private func splitAssignment(_ word: String) -> (name: String, value: String)? {
    let scalars = word.unicodeScalars
    guard let equal = scalars.firstIndex(of: "=") else { return nil }
    return (
        String(String.UnicodeScalarView(scalars[..<equal])),
        String(String.UnicodeScalarView(scalars[scalars.index(after: equal)...]))
    )
}

/// A shell variable name: ASCII letters, digits and `_`, not starting with a
/// digit.
private func isShellName(_ name: String) -> Bool {
    let scalars = name.unicodeScalars
    guard let first = scalars.first, !("0"..."9").contains(first) else { return false }
    return scalars.allSatisfy { $0 == "_" || isASCIIAlphanumeric($0) }
}

private func packageManagerArgumentsAreBuildOrTest(_ arguments: [String]) -> Bool {
    guard let first = arguments.first else { return false }
    if ["test", "build", "check", "lint", "typecheck"].contains(first) { return true }
    guard first == "run", arguments.count >= 2 else { return false }
    return buildOrTestToken(arguments[1])
}

private func makeLikeArgumentsAreBuildOrTest(_ arguments: [String]) -> Bool {
    let targets = arguments.filter { !$0.hasPrefix("-") && !$0.contains("=") }
    return targets.isEmpty || targets.allSatisfy(buildOrTestToken)
}

private func buildOrTestToken(_ token: String) -> Bool {
    let normalized = token.lowercased()
    return ["build", "test", "check", "lint", "verify", "typecheck", "compile", "bench"]
        .contains { normalized.contains($0) }
}

// MARK: - Path 1: explicit background

private func runBashInBackground(
    input: BashInput,
    manager: BackgroundTaskManager,
    sessionId: String?,
    cwd: String,
    shellPath: String,
    environment: [String: String],
    hardTimeoutSeconds: Int
) async -> AgentToolResult {
    let runner = BashBackgroundRunner(
        command: input.command,
        workDir: cwd,
        description: input.description,
        hardTimeoutSeconds: hardTimeoutSeconds,
        shellPath: shellPath,
        label: input.description ?? bashShortLabel(input.command),
        environment: environment
    )
    let (taskId, outputFile) = await manager.spawn(
        runner: runner,
        sessionId: sessionId
    )
    let msg = "Command started in background with task id \(taskId). You will receive an internal runtime completion notification when it completes. To inspect stdout/stderr in the meantime, use task_read({\"task_id\":\"\(taskId)\",\"offset\":0,\"limit\":8192}); do NOT poll or sleep. The complete raw output lives at \(outputFile.path) (outside the workspace) — grepping that file directly also works, e.g. grep -n \"error:\" \(bashShellQuote(outputFile.path))."
    return AgentToolResult(
        content: [.text(TextContent(text: msg))],
        details: .object([
            "status": .string("background_started"),
            "taskId": .string(taskId),
            "outputFile": .string(outputFile.path),
        ])
    )
}

// MARK: - Path 2: foreground with auto-flip-to-background on timeout

/// Run the command in the foreground with stdout/stderr fd-dup'd onto a file.
/// If it exceeds `input.timeoutSeconds`, hand the still-running process off
/// to the background manager (adopt) and return an `auto_backgrounded`
/// result — the process is NOT killed, bytes already on disk are preserved,
/// and the completion notification fires via the Manager.
private func runBashForegroundWithFlip(
    input: BashInput,
    manager: BackgroundTaskManager,
    sessionId: String?,
    cwd: String,
    shellPath: String,
    environment: [String: String],
    hardTimeoutSeconds: Int,
    cancellation: CancellationHandle?
) async throws -> AgentToolResult {
    let outputFile = await manager.allocateForegroundOutputFile(createFile: false)

    // posix_spawn onto the output file (own process group, stdout+stderr → file,
    // stdin ← /dev/null). `cd`-prefix the command since posix_spawn has no cwd
    // file action — same convention as the background runner.
    let effectiveCommand = "cd \(bashShellQuote(cwd)) && \(input.command)"
    let control = BashProcessControl(pid: 0)
    let start = Date()

    let spawned: SpawnedBashProcess
    do {
        spawned = try SpawnedBashProcess.start(
            shellPath: shellPath,
            command: effectiveCommand,
            outputFile: outputFile,
            environment: environment,
            extraEnv: [:]
        )
    } catch {
        try? FileManager.default.removeItem(at: outputFile)
        throw CodingToolError.commandFailed(stderr: error.displayDescription, exitCode: -1)
    }
    control.setPid(spawned.pid)
    let cancelRegistration = cancellation?.onCancel { reason in
        // Hard aborts terminate the process group; incoming steering messages
        // flip a still-running command to background instead of killing it.
        if reason != "steering" {
            control.terminate()
        }
    }

    let bundle = ForegroundBashExecution(
        spawned: spawned,
        outputFile: outputFile,
        control: control,
        startedAt: start
    )

    let waitOutcome = await bundle.waitUpTo(
        seconds: input.timeoutSeconds,
        cancellation: cancellation
    )
    // The run's handle only owns the foreground phase. Once the process has
    // exited or been adopted, a later abort of the run must not signal it.
    cancelRegistration?.cancel()

    if case .exited(let status) = waitOutcome {
        // Completed within soft timeout. If the inline output had to be
        // truncated, the raw artifact stays on disk so the model can
        // grep/page the omitted middle — a build's first compile error
        // routinely lands there. Untruncated output needs no artifact.
        let output = bundle.readOutput(fullOutputPath: outputFile.path)
        if !output.truncated {
            _ = unlink(outputFile.path)
        }
        if cancellation?.isCancelled == true, cancellation?.reason != "steering" {
            throw CodingToolError.aborted
        }
        let code = status.code
        if code != 0 {
            throw CodingToolError.commandFailed(
                stderr: output.text.isEmpty ? "command exited with code \(code)" : output.text,
                exitCode: code
            )
        }
        let durationMs = Int(Date().timeIntervalSince(start) * 1000)
        var details: [String: JSONValue] = [
            "exitCode": .int(Int(code)),
            "durationMs": .int(durationMs),
        ]
        if output.truncated {
            details["outputFile"] = .string(outputFile.path)
        }
        return AgentToolResult(
            content: [.text(TextContent(text: output.text))],
            details: .object(details)
        )
    }

    // Soft timeout or steering fired. Flip to background — the process keeps
    // running, its fds keep writing to outputFile, and the manager owns completion.
    let steered: Bool
    if case .steered = waitOutcome {
        steered = true
    } else {
        steered = false
    }
    let spec = BackgroundTaskSpec(
        kind: "bash",
        label: input.description ?? bashShortLabel(input.command),
        description: input.description,
        hardTimeoutSeconds: hardTimeoutSeconds
    )
    let (taskId, adoptedFile) = await manager.adopt(
        spec: spec,
        outputFile: outputFile,
        sessionId: sessionId,
        waitForCompletion: { bgCancel in
            await bundle.awaitAdoptedCompletion(cancellation: bgCancel)
        }
    )
    let msg: String
    if steered {
        msg = "Command was moved to the background with task id \(taskId) because a new message arrived while it was running. The process is still running — no work was lost. You will receive an internal runtime completion notification when it completes. To inspect stdout/stderr, use task_read({\"task_id\":\"\(taskId)\",\"offset\":0,\"limit\":8192}); do NOT poll or sleep. The complete raw output lives at \(adoptedFile.path) (outside the workspace) — grepping that file directly also works, e.g. grep -n \"error:\" \(bashShellQuote(adoptedFile.path))."
    } else {
        msg = "Command exceeded the foreground soft timeout of \(input.timeoutSeconds)s and has been moved to the background with task id \(taskId). The process is still running — no work was lost. You will receive an internal runtime completion notification when it completes. To inspect stdout/stderr, use task_read({\"task_id\":\"\(taskId)\",\"offset\":0,\"limit\":8192}); do NOT poll or sleep. The complete raw output lives at \(adoptedFile.path) (outside the workspace) — grepping that file directly also works, e.g. grep -n \"error:\" \(bashShellQuote(adoptedFile.path)). For commands you know will take long, set run_in_background=true from the start."
    }
    return AgentToolResult(
        content: [.text(TextContent(text: msg))],
        details: .object([
            "status": .string("auto_backgrounded"),
            "reason": .string(steered ? "steering" : "timeout"),
            "taskId": .string(taskId),
            "outputFile": .string(adoptedFile.path),
            "softTimeoutSeconds": .int(input.timeoutSeconds),
        ])
    )
}

// MARK: - Path 3: legacy pipe-based foreground (no manager attached)

private func runBashLegacy(
    input: BashInput,
    ops: BashOperations,
    cancellation: CancellationHandle?
) async throws -> AgentToolResult {
    let result = try await ops.execute(
        command: input.command,
        timeout: input.timeoutSeconds * 1000,
        cancellation: cancellation
    )
    let body = boundBashOutput(
        [result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    )
    return AgentToolResult(
        content: [.text(TextContent(text: body))],
        details: .object([
            "exitCode": .int(Int(result.exitCode)),
            "durationMs": .int(result.durationMs),
        ])
    )
}

// MARK: - Foreground/adopted process wrapper

/// Sendable wrapper over a `SpawnedBashProcess`. Two roles:
///   * Race the soft timeout against process termination via `waitUpTo`.
///   * If the timeout wins, let the Manager's adopt closure await the same
///     cached termination result and map it to a `BackgroundTaskOutcome`.
///
/// A single background thread runs the blocking `waitpid`; its cached result
/// fans out to every registered `onExit` callback, so the soft-timeout race and
/// a later adopted wait share one reap.
private final class ForegroundBashExecution: Sendable {
    let spawned: SpawnedBashProcess
    let outputFile: URL
    let control: BashProcessControl
    let startedAt: Date
    private let state = NIOLockedValueBox(State())

    private struct State {
        var exitWaiterStarted = false
        var exitStatus: SpawnedBashProcess.ExitStatus?
        var exitCallbacks: [@Sendable (SpawnedBashProcess.ExitStatus) -> Void] = []
    }

    init(
        spawned: SpawnedBashProcess,
        outputFile: URL,
        control: BashProcessControl,
        startedAt: Date
    ) {
        self.spawned = spawned
        self.outputFile = outputFile
        self.control = control
        self.startedAt = startedAt
    }

    enum ForegroundWaitOutcome: Sendable {
        case exited(SpawnedBashProcess.ExitStatus)
        case softTimeout
        case steered
    }

    func waitUpTo(seconds: Int, cancellation: CancellationHandle? = nil) async -> ForegroundWaitOutcome {
        let alreadySteered = (cancellation?.isCancelled == true && cancellation?.reason == "steering")
        let steerRegBox = NIOLockedValueBox<CancellationRegistration?>(nil)
        let outcome = await withCheckedContinuation { (cont: CheckedContinuation<ForegroundWaitOutcome, Never>) in
            let oneShot = OneShotContinuation(cont)
            self.onExit { status in
                oneShot.resume(returning: .exited(status))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
                oneShot.resume(returning: .softTimeout)
            }
            if alreadySteered {
                // Steering was already queued before this command started: give
                // instant commands (ls, git status) a brief 500ms grace to return
                // inline before flipping longer work to background.
                let graceMs = min(500, max(0, seconds) * 1_000)
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(graceMs)) {
                    oneShot.resume(returning: .steered)
                }
            } else if let cancellation {
                let reg = cancellation.onCancel { reason in
                    if reason == "steering" {
                        oneShot.resume(returning: .steered)
                    }
                }
                steerRegBox.withLockedValue { $0 = reg }
            }
        }
        steerRegBox.withLockedValue { $0 }?.cancel()
        return outcome
    }

    func awaitAdoptedCompletion(cancellation: CancellationHandle) async -> BackgroundTaskOutcome {
        cancellation.onCancel { [control] _ in control.terminate() }
        let status = await awaitExitStatus()
        return BashProcessOutcome.from(
            status: status,
            cancelled: control.didCancel || cancellation.isCancelled
        )
    }

    /// Read the completed command's output, bounded to the read tool's budget.
    /// Reads only the tail window of the file so a multi-GB log never lands in
    /// memory; the full output stays on disk at `outputFile`. When the output
    /// was truncated, the returned notice points at `fullOutputPath` (if given)
    /// so the model can grep the artifact for the omitted middle.
    func readOutput(fullOutputPath: String? = nil) -> (text: String, truncated: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: outputFile) else {
            return ("", false)
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size == 0 { return ("", false) }
        // Read a generous tail window, then apply the line/byte budget on top.
        let window: UInt64 = 4 * 1024 * 1024
        let startOffset = size > window ? size - window : 0
        guard (try? handle.seek(toOffset: startOffset)) != nil,
              let data = try? handle.read(upToCount: Int(size - startOffset)) else {
            return ("", false)
        }
        return boundBashOutputDetailed(
            String(decoding: data, as: UTF8.self),
            fullOutputPath: fullOutputPath
        )
    }

    private func awaitExitStatus() async -> SpawnedBashProcess.ExitStatus {
        await withCheckedContinuation { (cont: CheckedContinuation<SpawnedBashProcess.ExitStatus, Never>) in
            onExit { status in cont.resume(returning: status) }
        }
    }

    private func onExit(_ callback: @escaping @Sendable (SpawnedBashProcess.ExitStatus) -> Void) {
        startExitWaiterIfNeeded()
        let status: SpawnedBashProcess.ExitStatus? = state.withLockedValue { state in
            if let exitStatus = state.exitStatus { return exitStatus }
            state.exitCallbacks.append(callback)
            return nil
        }
        if let status {
            callback(status)
        }
    }

    private func startExitWaiterIfNeeded() {
        let shouldStart: Bool = state.withLockedValue { state in
            if state.exitWaiterStarted { return false }
            state.exitWaiterStarted = true
            return true
        }
        guard shouldStart else { return }

        let spawned = self.spawned
        DispatchQueue.global().async { [weak self] in
            let status = spawned.wait()
            self?.finishExit(status: status)
        }
    }

    private func finishExit(status: SpawnedBashProcess.ExitStatus) {
        let callbacks: [@Sendable (SpawnedBashProcess.ExitStatus) -> Void] = state.withLockedValue { state in
            if state.exitStatus != nil { return [] }
            state.exitStatus = status
            let callbacks = state.exitCallbacks
            state.exitCallbacks.removeAll()
            return callbacks
        }
        for callback in callbacks {
            callback(status)
        }
    }
}

private final class OneShotContinuation<Value: Sendable>: Sendable {
    private let continuation: NIOLockedValueBox<CheckedContinuation<Value, Never>?>

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = NIOLockedValueBox(continuation)
    }

    func resume(returning value: Value) {
        let continuation: CheckedContinuation<Value, Never>? = self.continuation.withLockedValue { stored in
            let continuation = stored
            stored = nil
            return continuation
        }
        continuation?.resume(returning: value)
    }
}

// MARK: - Manager helper

extension BackgroundTaskManager {
    /// Allocate an output file inside the manager's output dir without
    /// registering a task. Used by the foreground-with-flip paths (bash and
    /// agent) so the adopted file lives under the same directory as spawned
    /// ones.
    func allocateForegroundOutputFile(createFile: Bool = true) -> URL {
        if !outputDirCreated {
            try? FileManager.default.createDirectory(
                at: outputDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            outputDirCreated = true
        }
        let id = "fg_\(UUID().uuidString.prefix(8))"
        let url = outputDir.appendingPathComponent("\(id).log")
        if createFile {
            FileManager.default.createFile(
                atPath: url.path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]
            )
        }
        return url
    }
}
