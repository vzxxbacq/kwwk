import Foundation
import KWWKAI

public struct ReadToolOptions: Sendable {
    public var operations: ReadOperations
    public var maxLines: Int
    public var maxBytes: Int
    /// Lines returned when the call passes no `limit`.
    public var defaultLimit: Int
    /// Image resolution used when `detail` is omitted on an image read.
    public var defaultImageDetail: ImageDetail

    public init(
        operations: ReadOperations = LocalReadOperations(),
        maxLines: Int = Truncate.defaultMaxLines,
        maxBytes: Int = Truncate.defaultMaxBytes,
        defaultLimit: Int = Truncate.readDefaultLimit,
        defaultImageDetail: ImageDetail = .standard
    ) {
        self.operations = operations
        self.maxLines = maxLines
        self.maxBytes = maxBytes
        self.defaultLimit = defaultLimit
        self.defaultImageDetail = defaultImageDetail
    }
}

public struct LocalReadOperations: ReadOperations {
    /// Text files larger than this threshold are streamed in bounded chunks
    /// instead of loading the entire file into memory (eliminating 2x RSS
    /// spikes on large log/data files while preserving identical output).
    static let defaultStreamingThresholdBytes: UInt64 = 256 * 1024
    static let streamChunkBytes = 64 * 1024

    struct StreamedTextWindow: Sendable {
        var totalLines: Int
        var firstLineBytes: Int
        var userLimitedLines: Int?
        var truncation: Truncate.Result
    }

    let streamingThresholdBytes: UInt64

    public init() {
        self.streamingThresholdBytes = Self.defaultStreamingThresholdBytes
    }

    init(streamingThresholdBytes: UInt64) {
        self.streamingThresholdBytes = streamingThresholdBytes
    }

    public func readFile(_ absolutePath: String) async throws -> Data {
        try Data(contentsOf: URL(fileURLWithPath: absolutePath))
    }

    func streamTextWindowIfLarge(
        _ absolutePath: String,
        offset: Int?,
        limit: Int?,
        maxLines: Int,
        maxBytes: Int,
        defaultLimit: Int
    ) throws -> StreamedTextWindow? {
        let resolvedPath = URL(fileURLWithPath: absolutePath).resolvingSymlinksInPath().path
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedPath)
        guard let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize > streamingThresholdBytes else {
            return nil
        }
        return try Self.streamTextWindow(
            absolutePath: absolutePath,
            offset: offset,
            limit: limit,
            maxLines: maxLines,
            maxBytes: maxBytes,
            defaultLimit: defaultLimit
        )
    }

    static func streamTextWindow(
        absolutePath: String,
        offset: Int?,
        limit: Int?,
        maxLines: Int,
        maxBytes: Int,
        defaultLimit: Int
    ) throws -> StreamedTextWindow {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: absolutePath))
        defer { try? handle.close() }

        let startLine = (offset.map { $0 > 0 ? $0 - 1 : 0 }) ?? 0
        let userLimit = limit.map { max(0, $0) }
        var accumulator = Truncate.HeadAccumulator(
            maxLines: limit == nil ? defaultLimit : maxLines,
            maxBytes: maxBytes
        )

        var totalLines = 1
        var currentLine = 0
        var selectedLinesCount = 0
        var currentLineBytes = 0
        var currentLineBuffer = Data()
        var currentLineBudget: Int?

        func inWindow(_ lineIdx: Int) -> Bool {
            lineIdx >= startLine && (userLimit == nil || (lineIdx - startLine) < userLimit!)
        }

        func beginLine(_ lineIdx: Int) {
            currentLineBytes = 0
            currentLineBuffer.removeAll(keepingCapacity: true)
            currentLineBudget = inWindow(lineIdx) ? accumulator.nextLineByteBudget : nil
        }

        func finishLine(_ lineIdx: Int) {
            guard inWindow(lineIdx) else { return }
            selectedLinesCount += 1
            accumulator.append(byteCount: currentLineBytes) {
                String(decoding: currentLineBuffer, as: UTF8.self)
            }
        }

        beginLine(0)

        var pendingUTF8: [UInt8] = []
        while true {
            let chunk = try handle.read(upToCount: streamChunkBytes) ?? Data()
            if chunk.isEmpty { break }

            try validateUTF8Chunk(chunk, pendingUTF8: &pendingUTF8)

            // Scan lines on raw 0x0A byte boundaries (0x0A never appears inside
            // a multi-byte UTF-8 sequence).
            var pos = chunk.startIndex
            while pos < chunk.endIndex {
                let newline = chunk[pos..<chunk.endIndex].firstIndex(of: 0x0A)
                let segEnd = newline ?? chunk.endIndex
                if inWindow(currentLine) {
                    let segLen = segEnd - pos
                    currentLineBytes += segLen
                    if let budget = currentLineBudget {
                        if currentLineBuffer.count + segLen <= budget {
                            currentLineBuffer.append(chunk[pos..<segEnd])
                        } else {
                            currentLineBudget = nil
                            currentLineBuffer.removeAll(keepingCapacity: false)
                        }
                    }
                }
                if let nl = newline {
                    finishLine(currentLine)
                    currentLine += 1
                    totalLines += 1
                    beginLine(currentLine)
                    pos = chunk.index(after: nl)
                } else {
                    pos = chunk.endIndex
                }
            }
        }

        if !pendingUTF8.isEmpty {
            throw CodingToolError.invalidArgument("read: file is not valid UTF-8")
        }
        finishLine(currentLine)

        if startLine >= totalLines {
            throw CodingToolError.offsetOutOfRange(offset: offset ?? 0, totalLines: totalLines)
        }

        let truncation = accumulator.finish()
        return StreamedTextWindow(
            totalLines: totalLines,
            firstLineBytes: accumulator.firstLineBytes,
            userLimitedLines: limit == nil ? nil : selectedLinesCount,
            truncation: truncation
        )
    }

    private static func validateUTF8Chunk(_ chunk: Data, pendingUTF8: inout [UInt8]) throws {
        let combined: Data
        if pendingUTF8.isEmpty {
            combined = chunk
        } else {
            var merged = Data(capacity: pendingUTF8.count + chunk.count)
            merged.append(contentsOf: pendingUTF8)
            merged.append(chunk)
            pendingUTF8.removeAll(keepingCapacity: true)
            combined = merged
        }
        let trailingIncomplete = trailingIncompleteUTF8Count(in: combined)
        if trailingIncomplete > 0 {
            let splitIdx = combined.index(combined.endIndex, offsetBy: -trailingIncomplete)
            pendingUTF8.append(contentsOf: combined[splitIdx...])
            if splitIdx > combined.startIndex,
               String(data: combined[combined.startIndex..<splitIdx], encoding: .utf8) == nil {
                throw CodingToolError.invalidArgument("read: file is not valid UTF-8")
            }
        } else if String(data: combined, encoding: .utf8) == nil {
            throw CodingToolError.invalidArgument("read: file is not valid UTF-8")
        }
    }

    /// Returns the number of trailing bytes (`0...3`) in `data` that form the
    /// prefix of a valid multi-byte UTF-8 sequence split at the chunk boundary.
    private static func trailingIncompleteUTF8Count(in data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        return data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Int in
            let count = bytes.count
            let last = bytes[count - 1]
            if last < 0x80 { return 0 }
            let maxBack = min(3, count)
            for back in 1...maxBack {
                let b = bytes[count - back]
                if b & 0xC0 == 0x80 { continue } // continuation byte
                let expected: Int
                if b >= 0xC2 && b <= 0xDF { expected = 2 }
                else if b >= 0xE0 && b <= 0xEF { expected = 3 }
                else if b >= 0xF0 && b <= 0xF4 { expected = 4 }
                else { return 0 } // invalid lead byte — let UTF-8 check reject it
                return back < expected ? back : 0
            }
            return 0
        }
    }

    public func access(_ absolutePath: String) async throws {
        if !FileManager.default.fileExists(atPath: absolutePath) {
            throw CodingToolError.fileNotFound(absolutePath)
        }
        // A file that exists but cannot be read is a permissions problem, not
        // a wrong path — reporting it as "not found" sends the model into
        // path-variation retries instead of recognizing EACCES.
        if !FileManager.default.isReadableFile(atPath: absolutePath) {
            throw CodingToolError.runtime(
                "file exists but is not readable (permission denied, EACCES): \(absolutePath)"
            )
        }
    }

    public func detectImageMimeType(_ absolutePath: String) async throws -> String? {
        // Read the first 12 bytes for sniffing.
        guard let handle = FileHandle(forReadingAtPath: absolutePath) else { return nil }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 12) ?? Data()
        return PathUtils.detectImageMimeType(from: data)
    }

    public func detectAudioMimeType(_ absolutePath: String) async throws -> String? {
        guard let handle = FileHandle(forReadingAtPath: absolutePath) else { return nil }
        defer { try? handle.close() }
        let data = try handle.read(upToCount: 64) ?? Data()
        let ext = URL(fileURLWithPath: absolutePath).pathExtension
        return PathUtils.detectAudioMimeType(from: data, pathExtension: ext.isEmpty ? nil : ext)
    }
}

public func createReadTool(
    cwd: String,
    options: ReadToolOptions = .init(),
    fileAccessPolicy: FileAccessPolicy = .unrestricted
) -> AgentTool {
    let parameters: JSONValue = [
        "type": "object",
        "properties": [
            "path": ["type": "string", "description": "Path (relative or absolute) to the file."],
            "offset": ["type": "number", "description": "Line number to start reading from (1-indexed)."],
            "limit": ["type": "number", "description": "Maximum number of lines to read."],
            "detail": [
                "type": "string",
                "enum": ["standard", "high"],
                "description": "Image resolution when reading an image file: `standard` (default, up to 1024px long edge for routine layout/UI inspection) or `high` (up to 1568px for small text or fine pixel details).",
            ],
        ],
        "required": ["path"],
    ]

    let ops = options.operations
    let maxLines = options.maxLines
    let maxBytes = options.maxBytes
    let defaultLimit = min(options.defaultLimit, maxLines)
    let defaultImageDetail = options.defaultImageDetail

    var tool = AgentTool(
        name: "read",
        label: "read",
        description: "Read the contents of a text, image, or audio file. Without `limit` it returns up to \(defaultLimit) lines; use offset/limit for large files. Images default to `detail=\"standard\"` (up to 1024px); pass `detail=\"high\"` (up to 1568px) to inspect small text or fine details.",
        parameters: parameters,
        execute: { _, args, cancellation, _ in
            try cancellation?.throwIfCancelled()
            guard case .object(let obj) = args,
                  case .string(let rawPath) = obj["path"] ?? .null else {
                throw CodingToolError.invalidArgument("read: `path` is required")
            }
            let imageDetail: ImageDetail = try {
                guard let raw = obj["detail"], raw != .null else {
                    return defaultImageDetail
                }
                guard case .string(let value) = raw,
                      let parsed = ImageDetail(rawValue: value) else {
                    throw CodingToolError.invalidArgument("read: `detail` must be \"standard\" or \"high\"")
                }
                return parsed
            }()
            let offset: Int? = {
                if case .int(let v) = obj["offset"] ?? .null { return v }
                if case .double(let v) = obj["offset"] ?? .null { return clampedToolInt(v) }
                return nil
            }()
            let limit: Int? = {
                if case .int(let v) = obj["limit"] ?? .null { return v }
                if case .double(let v) = obj["limit"] ?? .null { return clampedToolInt(v) }
                return nil
            }()

            let absolutePath = try PathUtils.resolveForAccess(
                rawPath,
                cwd: cwd,
                policy: fileAccessPolicy,
                intent: .read
            )
            try await ops.access(absolutePath)

            // Image path.
            if try await ops.detectImageMimeType(absolutePath) != nil {
                let buffer = try await ops.readFile(absolutePath)
                let normalized = try ImageNormalizer.normalize(buffer, detail: imageDetail)
                var note = "Read image file [\(normalized.content.mimeType), \(normalized.width)x\(normalized.height), \(normalized.byteCount) bytes, detail=\(imageDetail.rawValue)]"
                if let coordinateMappingNote = normalized.coordinateMappingNote {
                    note += "\n\(coordinateMappingNote)"
                }
                if imageDetail == .standard && (normalized.width < normalized.originalWidth || normalized.height < normalized.originalHeight) {
                    note += "\nPass detail=\"high\" to re-read at higher resolution if small text or fine details are unclear."
                }
                return AgentToolResult(
                    content: [
                        .text(TextContent(text: note)),
                        .image(normalized.content),
                    ]
                )
            }

            // Audio path.
            if let detectedAudioMime = try await ops.detectAudioMimeType(absolutePath) {
                let buffer = try await ops.readFile(absolutePath)
                let ext = URL(fileURLWithPath: absolutePath).pathExtension
                let normalized = try AudioNormalizer.normalize(
                    buffer,
                    declaredMimeType: detectedAudioMime,
                    pathExtension: ext.isEmpty ? nil : ext
                )
                let note = "Read audio file [\(normalized.content.mimeType), \(normalized.byteCount) bytes]"
                return AgentToolResult(
                    content: [
                        .text(TextContent(text: note)),
                        .audio(normalized.content),
                    ]
                )
            }

            // Text path.
            let startLine = (offset.map { $0 > 0 ? $0 - 1 : 0 }) ?? 0
            let startDisplay = startLine + 1

            let totalLines: Int
            let trunc: Truncate.Result
            let firstWindowLineBytes: Int
            let userLimitedLines: Int?

            if let localOps = ops as? LocalReadOperations,
               let streamed = try localOps.streamTextWindowIfLarge(
                   absolutePath,
                   offset: offset,
                   limit: limit,
                   maxLines: maxLines,
                   maxBytes: maxBytes,
                   defaultLimit: defaultLimit
               ) {
                totalLines = streamed.totalLines
                trunc = streamed.truncation
                firstWindowLineBytes = streamed.firstLineBytes
                userLimitedLines = streamed.userLimitedLines
            } else {
                let buffer = try await ops.readFile(absolutePath)
                guard let text = String(data: buffer, encoding: .utf8) else {
                    throw CodingToolError.invalidArgument("read: file is not valid UTF-8")
                }
                // Total line count via a single newline pass — cheap and
                // allocation-free, unlike materializing every line as a String.
                totalLines = text.utf8.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
                if startLine >= totalLines {
                    throw CodingToolError.offsetOutOfRange(offset: offset ?? 0, totalLines: totalLines)
                }

                // A negative limit selects nothing; a huge one stops at EOF.
                let window = readLineWindow(text, startLine: startLine, limit: limit.map { max(0, $0) })
                let selectedContent = window.content
                userLimitedLines = limit == nil ? nil : window.lines

                trunc = Truncate.truncateHead(
                    selectedContent,
                    maxLines: limit == nil ? defaultLimit : maxLines,
                    maxBytes: maxBytes
                )
                firstWindowLineBytes = selectedContent.utf8.prefix { $0 != 0x0A }.count
            }

            var outputText: String
            var returnDetails: JSONValue?

            if trunc.firstLineExceedsLimit {
                let firstLineSize = Truncate.formatSize(firstWindowLineBytes)
                outputText = "[Line \(startDisplay) is \(firstLineSize), exceeds \(Truncate.formatSize(maxBytes)) limit.]"
                returnDetails = encodeTruncation(trunc)
            } else if trunc.truncated {
                let endDisplay = startDisplay + trunc.outputLines - 1
                let nextOffset = endDisplay + 1
                outputText = trunc.content
                if trunc.truncatedBy == "lines" {
                    outputText += "\n\n[Showing lines \(startDisplay)-\(endDisplay) of \(totalLines). Use offset=\(nextOffset) to continue.]"
                } else {
                    outputText += "\n\n[Showing lines \(startDisplay)-\(endDisplay) of \(totalLines) (\(Truncate.formatSize(maxBytes)) limit). Use offset=\(nextOffset) to continue.]"
                }
                returnDetails = encodeTruncation(trunc)
            } else if let ul = userLimitedLines, startLine + ul < totalLines {
                let remaining = totalLines - (startLine + ul)
                let nextOffset = startLine + ul + 1
                outputText = "\(trunc.content)\n\n[\(remaining) more lines in file. Use offset=\(nextOffset) to continue.]"
            } else {
                outputText = trunc.content
            }

            return AgentToolResult(
                content: [.text(TextContent(text: outputText))],
                details: returnDetails
            )
        }
    )
    tool.fileAccessPolicy = fileAccessPolicy
    tool.fileAccessCwd = cwd
    tool.codingToolCapabilities = .read
    return tool
}

/// Lines `startLine ..< startLine + limit` (to EOF when `limit` is nil),
/// joined by their own "\n" and the number of lines taken. `startLine`
/// must be below the file's line count.
///
/// Lines are cut on the "\n" byte, exactly as `totalLines` counts them, and
/// a "\r" before it stays with its line. Swift's Character view reads "\r\n"
/// as one grapheme, so `String.split(separator: "\n")` finds no break at all
/// in a CRLF file: the window came back as one piece while `totalLines`
/// counted every line, and slicing it at the offset trapped (SIGILL).
func readLineWindow(_ text: String, startLine: Int, limit: Int?) -> (content: String, lines: Int) {
    let utf8 = text.utf8
    var begin = utf8.startIndex
    for _ in 0..<startLine {
        guard let newline = utf8[begin...].firstIndex(of: 0x0A) else { break }
        begin = utf8.index(after: newline)
    }
    var end = utf8.endIndex
    var lines = 0
    if let limit {
        end = begin
        var cursor = begin
        while lines < limit {
            lines += 1
            guard let newline = utf8[cursor...].firstIndex(of: 0x0A) else {
                end = utf8.endIndex
                break
            }
            end = newline
            cursor = utf8.index(after: newline)
        }
    }
    return (String(decoding: utf8[begin..<end], as: UTF8.self), lines)
}

private func encodeTruncation(_ t: Truncate.Result) -> JSONValue {
    var obj: [String: JSONValue] = [
        "truncated": .bool(t.truncated),
        "totalLines": .int(t.totalLines),
        "outputLines": .int(t.outputLines),
        "maxLines": .int(t.maxLines),
        "maxBytes": .int(t.maxBytes),
        "firstLineExceedsLimit": .bool(t.firstLineExceedsLimit),
    ]
    if let by = t.truncatedBy { obj["truncatedBy"] = .string(by) }
    return .object(["truncation": .object(obj)])
}
