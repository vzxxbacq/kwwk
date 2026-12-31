import Foundation
import Testing
@testable import KWWKAI
@testable import KWWKAgent

// Helpers

func makeTempDir(_ prefix: String = "kw-coding") -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func write(_ contents: String, to url: URL) throws {
    try contents.data(using: .utf8)!.write(to: url)
}

func textOutput(_ result: AgentToolResult) -> String {
    result.content.compactMap { block -> String? in
        if case .text(let t) = block { return t.text } else { return nil }
    }.joined(separator: "\n")
}

@Suite("Read tool")
struct ReadToolTests {
    @Test("reads file contents that fit within limits")
    func readsSimple() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("test.txt")
        try write("Hello, world!\nLine 2\nLine 3", to: file)

        let tool = createReadTool(cwd: dir.path)
        let result = try await tool.execute("call-1", ["path": .string(file.path)], nil, nil)
        #expect(textOutput(result) == "Hello, world!\nLine 2\nLine 3")
        #expect(result.details == nil)
    }

    @Test("throws for non-existent files")
    func missingFile() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("nope.txt")

        let tool = createReadTool(cwd: dir.path)
        await #expect(throws: Error.self) {
            _ = try await tool.execute("call-2", ["path": .string(missing.path)], nil, nil)
        }
    }

    @Test("allows explicit paths outside cwd")
    func allowsOutsideCwd() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outsideDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outside = outsideDir.appendingPathComponent("secret.txt")
        try write("secret", to: outside)

        let tool = createReadTool(cwd: dir.path)
        let result = try await tool.execute("call-outside", ["path": .string(outside.path)], nil, nil)
        #expect(textOutput(result) == "secret")
    }

    @Test("truncates files exceeding line limit")
    func truncatesByLines() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("large.txt")
        let lines = (1...2500).map { "Line \($0)" }.joined(separator: "\n")
        try write(lines, to: file)

        let tool = createReadTool(cwd: dir.path, options: ReadToolOptions(maxLines: 2000, defaultLimit: 2000))
        let result = try await tool.execute("call-3", ["path": .string(file.path)], nil, nil)
        let output = textOutput(result)
        #expect(output.contains("Line 1"))
        #expect(output.contains("Line 2000"))
        #expect(!output.contains("Line 2001"))
        #expect(output.contains("Showing lines 1-2000 of 2500"))
        #expect(output.contains("offset=2001"))
    }

    @Test("without a limit, read returns 500 lines and the offset to continue")
    func defaultWindow() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("long.txt")
        try write((1...3000).map { "Line \($0)" }.joined(separator: "\n"), to: file)

        let tool = createReadTool(cwd: dir.path)
        let output = textOutput(try await tool.execute("call-default", ["path": .string(file.path)], nil, nil))
        #expect(output.contains("\nLine 500\n"))
        #expect(!output.contains("Line 501"))
        #expect(output.contains("[Showing lines 1-500 of 3000. Use offset=501 to continue.]"))
        let explicit = textOutput(try await tool.execute(
            "call-explicit", ["path": .string(file.path), "limit": 2000], nil, nil
        ))
        #expect(explicit.contains("\nLine 2000\n"))
    }

    @Test("honours offset and limit parameters")
    func offsetLimit() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("offset.txt")
        let lines = (1...100).map { "Line \($0)" }.joined(separator: "\n")
        try write(lines, to: file)

        let tool = createReadTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-4",
            ["path": .string(file.path), "offset": 41, "limit": 20],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(!output.contains("Line 40"))
        #expect(output.contains("Line 41"))
        #expect(output.contains("Line 60"))
        #expect(!output.contains("Line 61"))
        #expect(output.contains("[40 more lines in file. Use offset=61 to continue.]"))
    }

    @Test("throws when offset is beyond the file length")
    func offsetOutOfRange() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("short.txt")
        try write("Line 1\nLine 2\nLine 3", to: file)

        let tool = createReadTool(cwd: dir.path)
        await #expect(throws: Error.self) {
            _ = try await tool.execute(
                "call-5",
                ["path": .string(file.path), "offset": 100],
                nil,
                nil
            )
        }
    }

    @Test("includes truncation details when output is truncated")
    func truncationDetails() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("large.txt")
        let lines = (1...2500).map { "Line \($0)" }.joined(separator: "\n")
        try write(lines, to: file)

        let tool = createReadTool(cwd: dir.path, options: ReadToolOptions(maxLines: 2000, defaultLimit: 2000))
        let result = try await tool.execute("call-6", ["path": .string(file.path)], nil, nil)
        guard case .object(let details) = result.details ?? .null,
              case .object(let trunc) = details["truncation"] ?? .null else {
            Issue.record("expected truncation details")
            return
        }
        #expect(trunc["truncated"] == .bool(true))
        #expect(trunc["truncatedBy"] == .string("lines"))
        #expect(trunc["totalLines"] == .int(2500))
        #expect(trunc["outputLines"] == .int(2000))
    }

    @Test("normalizes detected images and includes coordinate mapping")
    func pngDetection() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("image.txt")
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==")!
        try png.write(to: file)

        let tool = createReadTool(cwd: dir.path)
        let result = try await tool.execute("call-7", ["path": .string(file.path)], nil, nil)

        let image = try #require(result.content.compactMap { block -> ImageContent? in
            if case .image(let image) = block { return image }
            return nil
        }.first)
        #expect(["image/png", "image/jpeg", "image/webp"].contains(image.mimeType))
        #expect(Data(base64Encoded: image.data) != nil)

        let note = textOutput(result)
        #expect(note.contains(image.mimeType))
        #expect(note.contains("200x200"))
        #expect(note.contains("detail=standard"))
        #expect(note.contains("original 1x1, displayed at 200x200"))
        #expect(note.contains("Multiply coordinates by 0.01"))
    }

    @Test("read tool respects detail=standard default and detail=high opt-in for large images")
    func readImageDetailTiers() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("portrait.png")
        try makeGrayscalePNG(width: 1200, height: 2400).write(to: file)

        let tool = createReadTool(cwd: dir.path)

        let standardRes = try await tool.execute("call-std", ["path": .string(file.path)], nil, nil)
        let standardNote = textOutput(standardRes)
        #expect(standardNote.contains("512x1024"))
        #expect(standardNote.contains("detail=standard"))
        #expect(standardNote.contains("detail=\"high\""))

        let highRes = try await tool.execute("call-high", ["path": .string(file.path), "detail": .string("high")], nil, nil)
        let highNote = textOutput(highRes)
        #expect(highNote.contains("784x1568"))
        #expect(highNote.contains("detail=high"))
        #expect(!highNote.contains("Pass detail=\"high\""))

        await #expect(throws: CodingToolError.self) {
            _ = try await tool.execute("call-bad", ["path": .string(file.path), "detail": .string("ultra")], nil, nil)
        }
    }

    @Test("surfaces image decode failure")
    func invalidImageThrows() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("invalid.png")
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: file)

        let tool = createReadTool(cwd: dir.path)
        await #expect(throws: ImageNormalizationError.decodeFailed) {
            _ = try await tool.execute("call-invalid-image", ["path": .string(file.path)], nil, nil)
        }
    }

    @Test("unreadable file reports a permission error, not file-not-found")
    func unreadableFileIsNotNotFound() async throws {
        // Root bypasses mode bits, so the EACCES path is untestable there
        // (Linux CI containers run as root).
        guard getuid() != 0 else { return }
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("locked.txt")
        try "secret".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let tool = createReadTool(cwd: dir.path)
        do {
            _ = try await tool.execute("call-perm", ["path": .string(file.path)], nil, nil)
            Issue.record("expected a permission error")
        } catch let error as CodingToolError {
            let message = error.errorDescription ?? ""
            #expect(message.contains("not readable"))
            #expect(!message.contains("file not found"))
        }
    }

    @Test("streaming large-file read matches in-memory read across offsets, limits, UTF-8 boundaries, symlinks, CRLF, and errors")
    func streamingLargeFileReadParity() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Build a file with multi-byte UTF-8 characters spanning 64 KiB chunk boundaries.
        let lineBody = "héllo-世界-🚀-" + String(repeating: "x", count: 90)
        let content = (1...1200).map { "L\($0): \(lineBody)" }.joined(separator: "\n")
        let file = dir.appendingPathComponent("big-utf8.txt")
        try write(content, to: file)

        let memoryTool = createReadTool(
            cwd: dir.path,
            options: ReadToolOptions(operations: LocalReadOperations(streamingThresholdBytes: .max))
        )
        let streamTool = createReadTool(
            cwd: dir.path,
            options: ReadToolOptions(operations: LocalReadOperations(streamingThresholdBytes: 128))
        )

        // 1. Default window (no offset/limit).
        let memDefault = try await memoryTool.execute("m1", ["path": .string(file.path)], nil, nil)
        let strDefault = try await streamTool.execute("s1", ["path": .string(file.path)], nil, nil)
        #expect(textOutput(strDefault) == textOutput(memDefault))
        #expect(strDefault.details == memDefault.details)

        // 2. Explicit offset + limit well past the first 64 KiB chunk.
        let memSlice = try await memoryTool.execute("m2", ["path": .string(file.path), "offset": 750, "limit": 25], nil, nil)
        let strSlice = try await streamTool.execute("s2", ["path": .string(file.path), "offset": 750, "limit": 25], nil, nil)
        #expect(textOutput(strSlice) == textOutput(memSlice))
        #expect(strSlice.details == memSlice.details)

        // 3. Zero and negative limits match in-memory output.
        let memZero = try await memoryTool.execute("m2b", ["path": .string(file.path), "offset": 10, "limit": 0], nil, nil)
        let strZero = try await streamTool.execute("s2b", ["path": .string(file.path), "offset": 10, "limit": 0], nil, nil)
        #expect(textOutput(strZero) == textOutput(memZero))
        #expect(strZero.details == memZero.details)

        // 4. Symlink to a large file resolves target size and streams with exact parity.
        let link = dir.appendingPathComponent("big-link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let memLink = try await memoryTool.execute("m-link", ["path": .string(link.path), "offset": 500, "limit": 20], nil, nil)
        let strLink = try await streamTool.execute("s-link", ["path": .string(link.path), "offset": 500, "limit": 20], nil, nil)
        #expect(textOutput(strLink) == textOutput(memLink))
        #expect(strLink.details == memLink.details)

        // 5. Offset out of range throws the same error.
        await #expect(throws: CodingToolError.offsetOutOfRange(offset: 5000, totalLines: 1200)) {
            _ = try await streamTool.execute("s3", ["path": .string(file.path), "offset": 5000], nil, nil)
        }

        // 6. First line exceeding maxBytes matches in-memory formatting.
        let longLineFile = dir.appendingPathComponent("long-line.txt")
        try write(String(repeating: "a", count: 60_000) + "\nsecond", to: longLineFile)
        let memLong = try await memoryTool.execute("m4", ["path": .string(longLineFile.path)], nil, nil)
        let strLong = try await streamTool.execute("s4", ["path": .string(longLineFile.path)], nil, nil)
        #expect(textOutput(strLong) == textOutput(memLong))
        #expect(strLong.details == memLong.details)

        // 7. CRLF file parity.
        let crlfFile = dir.appendingPathComponent("big-crlf.txt")
        try write((1...600).map { "Row \($0) café\r\n" }.joined(), to: crlfFile)
        let memCRLF = try await memoryTool.execute("m-crlf", ["path": .string(crlfFile.path), "offset": 100, "limit": 50], nil, nil)
        let strCRLF = try await streamTool.execute("s-crlf", ["path": .string(crlfFile.path), "offset": 100, "limit": 50], nil, nil)
        #expect(textOutput(strCRLF) == textOutput(memCRLF))
        #expect(strCRLF.details == memCRLF.details)

        // 8. Invalid UTF-8 file is rejected (both mid-file and truncated sequence at EOF).
        let badUTF8File = dir.appendingPathComponent("bad.bin")
        var badData = Data(repeating: 0x41, count: 512)
        badData.append(contentsOf: [0xFF, 0xFE, 0x80])
        try badData.write(to: badUTF8File)
        await #expect(throws: CodingToolError.invalidArgument("read: file is not valid UTF-8")) {
            _ = try await streamTool.execute("s5", ["path": .string(badUTF8File.path)], nil, nil)
        }

        let truncatedUTF8File = dir.appendingPathComponent("trunc-utf8.bin")
        var truncData = Data(repeating: 0x41, count: 512)
        truncData.append(contentsOf: [0xF0, 0x9F]) // incomplete 4-byte emoji at EOF
        try truncData.write(to: truncatedUTF8File)
        await #expect(throws: CodingToolError.invalidArgument("read: file is not valid UTF-8")) {
            _ = try await streamTool.execute("s6", ["path": .string(truncatedUTF8File.path)], nil, nil)
        }
    }
}

@Suite("Write tool")
struct WriteToolTests {
    @Test("writes file contents")
    func writesFile() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("out.txt")

        let tool = createWriteTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["path": .string(file.path), "content": .string("Test content")],
            nil,
            nil
        )
        #expect(textOutput(result).contains("Successfully wrote"))
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written == "Test content")
    }

    @Test("creates parent directories when missing")
    func createsParents() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("nested/dir/out.txt")

        let tool = createWriteTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-2",
            ["path": .string(file.path), "content": .string("hi")],
            nil,
            nil
        )
        #expect(textOutput(result).contains("Successfully wrote"))
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("allows explicit writes outside cwd")
    func allowsOutsideCwd() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outsideDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outside = outsideDir.appendingPathComponent("out.txt")

        let tool = createWriteTool(cwd: dir.path)
        _ = try await tool.execute(
            "call-outside",
            ["path": .string(outside.path), "content": .string("outside")],
            nil,
            nil
        )
        #expect(try String(contentsOf: outside, encoding: .utf8) == "outside")
    }
}

@Suite("Edit tool")
struct EditToolTests {
    @Test("replaces text in a file")
    func replacesText() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("edit.txt")
        try write("Hello, world!", to: file)

        let tool = createEditTool(cwd: dir.path)
        let updates = EditUpdateCapture()
        let edits: JSONValue = .array([
            .object(["oldText": .string("world"), "newText": .string("testing")])
        ])
        let result = try await tool.execute(
            "call-1",
            .object(["path": .string(file.path), "edits": edits]),
            nil,
            { updates.record($0) }
        )

        #expect(textOutput(result).contains("Successfully replaced"))
        if case .object(let details) = result.details ?? .null,
           case .string(let diff) = details["diff"] ?? .null,
           case .string(let patch) = details["patch"] ?? .null,
           case .int(let firstChangedLine) = details["firstChangedLine"] ?? .null {
            #expect(diff.contains("testing"))
            #expect(patch.contains("--- \(file.path)"))
            #expect(patch.contains("+++ \(file.path)"))
            #expect(firstChangedLine == 1)
        } else {
            Issue.record("expected diff, patch, and firstChangedLine in details")
        }
        let previewDisplays = updates.uiDisplays()
        #expect(previewDisplays.contains(where: { $0.contains("Previewing 1 replacement") }))
        #expect(previewDisplays.contains(where: { $0.contains("testing") }))
        #expect(result.uiDisplay?.contains(where: { $0.contains("Successfully replaced") }) == true)
        let after = try String(contentsOf: file, encoding: .utf8)
        #expect(after == "Hello, testing!")
    }

    @Test("fails when oldText is not present")
    func missingOldText() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("edit.txt")
        try write("Hello, world!", to: file)

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("nonexistent"), "newText": .string("x")])
        ])
        await #expect(throws: Error.self) {
            _ = try await tool.execute(
                "call-2",
                .object(["path": .string(file.path), "edits": edits]),
                nil,
                nil
            )
        }
    }

    @Test("missing target error includes POSIX code")
    func missingTargetIncludesPOSIXCode() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.txt")

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("hello"), "newText": .string("world")])
        ])
        do {
            _ = try await tool.execute(
                "call-missing-target",
                .object(["path": .string(missing.path), "edits": edits]),
                nil,
                nil
            )
            Issue.record("expected missing target to throw")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            #expect(message.contains("Could not edit file: \(missing.path). Error code: ENOENT."))
        }
    }

    @Test("directory target error includes POSIX code")
    func directoryTargetIncludesPOSIXCode() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("hello"), "newText": .string("world")])
        ])
        do {
            _ = try await tool.execute(
                "call-directory-target",
                .object(["path": .string(dir.path), "edits": edits]),
                nil,
                nil
            )
            Issue.record("expected directory target to throw")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            #expect(message.contains("Could not edit file: \(dir.path). Error code: EISDIR."))
        }
    }

    @Test("permission target error includes POSIX code")
    func permissionTargetIncludesPOSIXCode() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("no-access.txt")
        try write("hello", to: file)

        let tool = createEditTool(
            cwd: dir.path,
            options: EditToolOptions(operations: AccessDeniedEditOperations())
        )
        let edits: JSONValue = .array([
            .object(["oldText": .string("hello"), "newText": .string("world")])
        ])
        do {
            _ = try await tool.execute(
                "call-permission-target",
                .object(["path": .string(file.path), "edits": edits]),
                nil,
                nil
            )
            Issue.record("expected permission target to throw")
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            #expect(message.contains("Could not edit file: \(file.path). Error code: EACCES."))
        }
    }

    @Test("allows explicit edits outside cwd")
    func allowsOutsideCwd() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let outsideDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        let outside = outsideDir.appendingPathComponent("edit.txt")
        try write("secret", to: outside)

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("secret"), "newText": .string("changed")])
        ])
        _ = try await tool.execute(
            "call-outside",
            .object(["path": .string(outside.path), "edits": edits]),
            nil,
            nil
        )
        #expect(try String(contentsOf: outside, encoding: .utf8) == "changed")
    }

    @Test("fails when oldText matches multiple locations")
    func ambiguousOldText() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("edit.txt")
        try write("foo foo foo", to: file)

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("foo"), "newText": .string("bar")])
        ])
        await #expect(throws: Error.self) {
            _ = try await tool.execute(
                "call-3",
                .object(["path": .string(file.path), "edits": edits]),
                nil,
                nil
            )
        }
    }

    @Test("applies multiple disjoint edits in one call")
    func multipleEdits() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("multi.txt")
        try write("alpha\nbeta\ngamma\ndelta\n", to: file)

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("alpha\n"), "newText": .string("ALPHA\n")]),
            .object(["oldText": .string("gamma\n"), "newText": .string("GAMMA\n")]),
        ])
        let result = try await tool.execute(
            "call-4",
            .object(["path": .string(file.path), "edits": edits]),
            nil,
            nil
        )
        #expect(textOutput(result).contains("Successfully replaced 2 block(s)"))
        let after = try String(contentsOf: file, encoding: .utf8)
        #expect(after == "ALPHA\nbeta\nGAMMA\ndelta\n")
    }

    @Test("collapses large unchanged gaps in displayed diff")
    func collapsedLargeGapDiff() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("large-gap.txt")
        let lines = (1...600).map { "line \(String(format: "%03d", $0))" }
        try write(lines.joined(separator: "\n") + "\n", to: file)

        let tool = createEditTool(cwd: dir.path)
        let edits: JSONValue = .array([
            .object(["oldText": .string("line 100\n"), "newText": .string("LINE 100\n")]),
            .object(["oldText": .string("line 300\n"), "newText": .string("LINE 300\n")]),
            .object(["oldText": .string("line 500\n"), "newText": .string("LINE 500\n")]),
        ])
        let result = try await tool.execute(
            "call-large-gap",
            .object(["path": .string(file.path), "edits": edits]),
            nil,
            nil
        )

        guard case .object(let details) = result.details ?? .null,
              case .string(let diff) = details["diff"] ?? .null else {
            Issue.record("expected diff in details")
            return
        }
        #expect(diff.contains("LINE 100"))
        #expect(diff.contains("LINE 300"))
        #expect(diff.contains("LINE 500"))
        #expect(diff.contains("..."))
        #expect(!diff.contains("line 250"))
        #expect(diff.components(separatedBy: "\n").count < 60)
    }
}

@Suite("Path utilities")
struct PathUtilsTests {
    @Test("resolveToCwd strips at-prefix and normalizes unicode spaces")
    func stripsAtPrefixAndNormalizesSpaces() {
        let resolved = PathUtils.resolveToCwd("@nested\u{00A0}dir/file.txt", cwd: "/tmp/root")
        #expect(resolved == "/tmp/root/nested dir/file.txt")
    }

    @Test("resolveToCwd expands tilde only for tilde paths")
    func expandsTildePaths() {
        #expect(PathUtils.resolveToCwd("~/file.txt", cwd: "/tmp").hasPrefix(NSHomeDirectory()))
        #expect(PathUtils.resolveToCwd("~not-home/file.txt", cwd: "/tmp") == "/tmp/~not-home/file.txt")
    }
}

private final class EditUpdateCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [AgentToolResult] = []

    func record(_ update: AgentToolResult) {
        lock.withLock { updates.append(update) }
    }

    func uiDisplays() -> [String] {
        lock.withLock { updates.flatMap { $0.uiDisplay ?? [] } }
    }
}

private struct AccessDeniedEditOperations: EditOperations {
    func readFile(_ absolutePath: String) async throws -> Data {
        Issue.record("readFile should not be called after access fails")
        return Data()
    }

    func writeFile(_ absolutePath: String, content: Data) async throws {
        Issue.record("writeFile should not be called after access fails")
    }

    func access(_ absolutePath: String) async throws {
        throw POSIXError(.EACCES)
    }
}

@Suite("Bash tool")
struct BashToolTests {
    @Test("runs a simple command and returns stdout")
    func simpleCommand() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createBashTool(
            cwd: dir.path,
            options: BashToolOptions(environment: testBashEnvironment)
        )
        let result = try await tool.execute(
            "call-1",
            ["command": .string("echo hello-kw")],
            nil,
            nil
        )
        #expect(textOutput(result).contains("hello-kw"))
    }

    @Test("uses only the explicit environment")
    func explicitEnvironmentOnly() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createBashTool(
            cwd: dir.path,
            options: BashToolOptions(environment: testBashEnvironment)
        )
        let result = try await tool.execute(
            "call-env",
            ["command": .string("printf '<%s>' \"$HOME\"")],
            nil,
            nil
        )
        #expect(textOutput(result) == "<>")
    }

    @Test("surfaces non-zero exit code as an error")
    func exitCodeFailure() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createBashTool(
            cwd: dir.path,
            options: BashToolOptions(environment: testBashEnvironment)
        )
        await #expect(throws: Error.self) {
            _ = try await tool.execute(
                "call-2",
                ["command": .string("exit 42")],
                nil,
                nil
            )
        }
    }

    @Test("respects cancellation")
    func cancels() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createBashTool(
            cwd: dir.path,
            options: BashToolOptions(environment: testBashEnvironment)
        )
        let cancel = CancellationHandle()
        // Cancel only after the child has demonstrably started: a fixed delay
        // can lose the scheduling race on a loaded runner and fire after the
        // command already finished, so no error would be thrown.
        let marker = dir.appendingPathComponent("started").path
        Task { @Sendable in
            for _ in 0..<6_000 where !FileManager.default.fileExists(atPath: marker) {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            cancel.cancel()
        }
        await #expect(throws: Error.self) {
            _ = try await tool.execute(
                "call-3",
                ["command": .string("touch started && sleep 30")],
                cancel,
                nil
            )
        }
    }
}

@Suite("Grep tool")
struct GrepToolTests {
    @Test("returns matches across files")
    func basicGrep() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("needle one\nhaystack\nneedle two", to: dir.appendingPathComponent("a.txt"))
        try write("something else", to: dir.appendingPathComponent("b.txt"))

        let tool = createGrepTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["pattern": .string("needle"), "path": .string("")],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("needle one"))
        #expect(output.contains("needle two"))
        #expect(!output.contains("something else"))
    }

    @Test("a glob with a slash matches relative to the search root")
    func slashGlobMatchesRelativeToRoot() async throws {
        // makeTempDir lives under /var on macOS — a firmlink the enumerator
        // resolves to /private/var. The relative-path slice must use the same
        // canonical base or the glob prefix is cut at the wrong offset and
        // nothing matches (the bug Glob.canonicalDirectoryPath fixes).
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("src/nested"),
            withIntermediateDirectories: true
        )
        try write("needle direct", to: dir.appendingPathComponent("src/direct.swift"))
        try write("needle buried", to: dir.appendingPathComponent("src/nested/buried.swift"))
        try write("needle outside", to: dir.appendingPathComponent("top.swift"))

        let tool = createGrepTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            [
                "pattern": .string("needle"),
                "path": .string(dir.path),
                "glob": .string("src/*.swift"),
            ],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("needle direct"))
        // `src/*.swift` does not cross into src/nested and never leaves src.
        #expect(!output.contains("needle buried"))
        #expect(!output.contains("needle outside"))
    }
}

@Suite("Find tool")
struct FindToolTests {
    @Test("finds files matching a glob")
    func findsGlob() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("sub"),
            withIntermediateDirectories: true
        )
        try write("x", to: dir.appendingPathComponent("one.swift"))
        try write("x", to: dir.appendingPathComponent("sub/two.swift"))
        try write("x", to: dir.appendingPathComponent("three.txt"))

        let tool = createFindTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["pattern": .string("**/*.swift"), "path": .string("")],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("one.swift"))
        #expect(output.contains("two.swift"))
        #expect(!output.contains("three.txt"))
    }

    @Test("a slashless pattern matches by name at any depth (recursive)")
    func slashlessPatternRecurses() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("sub/deep"),
            withIntermediateDirectories: true
        )
        try write("x", to: dir.appendingPathComponent("top.swift"))
        try write("x", to: dir.appendingPathComponent("sub/mid.swift"))
        try write("x", to: dir.appendingPathComponent("sub/deep/low.swift"))
        try write("x", to: dir.appendingPathComponent("sub/note.txt"))

        let tool = createFindTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["pattern": .string("*.swift"), "path": .string(dir.path)],
            nil,
            nil
        )
        let output = textOutput(result)
        // Every .swift, regardless of depth — not just the top-level one.
        #expect(output.contains("top.swift"))
        #expect(output.contains("mid.swift"))
        #expect(output.contains("low.swift"))
        #expect(!output.contains("note.txt"))
    }

    @Test("a pattern with a slash scopes to that directory, not deeper")
    func slashPatternScopesToDirectory() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("src/nested"),
            withIntermediateDirectories: true
        )
        try write("x", to: dir.appendingPathComponent("src/direct.swift"))
        try write("x", to: dir.appendingPathComponent("src/nested/buried.swift"))

        let tool = createFindTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["pattern": .string("src/*.swift"), "path": .string(dir.path)],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("direct.swift"))
        // `src/*.swift` does not cross into src/nested — that needs src/**/*.swift.
        #expect(!output.contains("buried.swift"))
    }

    @Test("find skips .airbuild/worktree, .engine/session-store, .git, and node_modules unless explicitly targeted")
    func defaultDirectoryExclusions() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for rel in [
            "Sources",
            ".airbuild/worktree/wt-001",
            ".engine/session-store/sess-1",
            ".git/hooks",
            "node_modules/pkg",
        ] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(rel),
                withIntermediateDirectories: true
            )
        }
        try write("ok", to: dir.appendingPathComponent("Sources/App.swift"))
        try write("wt", to: dir.appendingPathComponent(".airbuild/worktree/wt-001/Worktree.swift"))
        try write("ss", to: dir.appendingPathComponent(".engine/session-store/sess-1/Session.swift"))
        try write("git", to: dir.appendingPathComponent(".git/hooks/Hook.swift"))
        try write("nm", to: dir.appendingPathComponent("node_modules/pkg/Dep.swift"))

        let tool = createFindTool(cwd: dir.path)
        let rootResult = try await tool.execute(
            "call-root",
            ["pattern": .string("*.swift"), "path": .string(".")],
            nil,
            nil
        )
        let rootOut = textOutput(rootResult)
        #expect(rootOut.contains("App.swift"))
        #expect(!rootOut.contains("Worktree.swift"))
        #expect(!rootOut.contains("Session.swift"))
        #expect(!rootOut.contains("Hook.swift"))
        #expect(!rootOut.contains("Dep.swift"))

        // Explicitly targeting inside an excluded directory still walks it.
        let explicitWorktree = textOutput(try await tool.execute(
            "call-wt",
            ["pattern": .string("*.swift"), "path": .string(".airbuild/worktree")],
            nil,
            nil
        ))
        #expect(explicitWorktree.contains("Worktree.swift"))

        let explicitSessionStore = textOutput(try await tool.execute(
            "call-ss",
            ["pattern": .string("*.swift"), "path": .string(".engine/session-store")],
            nil,
            nil
        ))
        #expect(explicitSessionStore.contains("Session.swift"))

        let explicitNodeModules = textOutput(try await tool.execute(
            "call-nm",
            ["pattern": .string("*.swift"), "path": .string("node_modules/pkg")],
            nil,
            nil
        ))
        #expect(explicitNodeModules.contains("Dep.swift"))
    }

    @Test("find returns partial matches with a clear timeout note when timeBudget expires")
    func findTimeoutReturnsPartialResults() async throws {
        struct PartialTimeoutFindOps: FindOperations {
            func find(pattern: String, cwd: String, limit: Int?) async throws -> [String] { [] }
            func find(
                pattern: String,
                cwd: String,
                limit: Int?,
                timeBudget: Double?,
                cancellation: CancellationHandle?
            ) async throws -> FindSearchResult {
                FindSearchResult(
                    files: ["\(cwd)/Sources/A.swift", "\(cwd)/Sources/B.swift"],
                    timedOut: true,
                    timeoutSeconds: timeBudget ?? 30
                )
            }
        }

        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createFindTool(cwd: dir.path, options: FindToolOptions(operations: PartialTimeoutFindOps()))
        let result = try await tool.execute(
            "call-timeout",
            ["pattern": .string("*.swift"), "timeoutSeconds": .int(5)],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("A.swift"))
        #expect(output.contains("B.swift"))
        #expect(output.contains("[timed out after 5s: showing 2 partial matches"))
        #expect(result.details?["timedOut"] == .bool(true))
    }
}

@Suite("LS tool")
struct LSToolTests {
    @Test("find and ls cap their default listing and say more exist")
    func defaultListingCaps() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for index in 1...1_001 { try write("", to: dir.appendingPathComponent("f\(index).txt")) }

        let ls = textOutput(try await createLSTool(cwd: dir.path).execute("ls-cap", ["path": .string("")], nil, nil))
        #expect(ls.components(separatedBy: "\n").filter { $0.hasSuffix(".txt") }.count == 500)
        #expect(ls.hasSuffix("[truncated: showing the first 500 entries; pass a larger limit or narrow the pattern or path]"))
        let find = textOutput(try await createFindTool(cwd: dir.path).execute("find-cap", ["pattern": "*.txt"], nil, nil))
        // 1,001 absolute temp paths also pass the 50KB cap, which stops first.
        let shown = find.components(separatedBy: "\n").filter { $0.hasSuffix(".txt") }.count
        #expect(shown < 1_001 && find.utf8.count <= Truncate.defaultMaxBytes + 200)
        #expect(find.contains("[truncated: showing the first \(shown) entries"))
    }

    @Test("lists a directory's contents")
    func listsDirectory() async throws {
        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("x", to: dir.appendingPathComponent("a.txt"))
        try write("x", to: dir.appendingPathComponent("b.txt"))

        let tool = createLSTool(cwd: dir.path)
        let result = try await tool.execute(
            "call-1",
            ["path": .string("")],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("a.txt"))
        #expect(output.contains("b.txt"))
    }

    @Test("allows an explicit absolute directory outside cwd by default")
    func allowsAbsoluteDirectoryOutsideCwd() async throws {
        let cwd = makeTempDir()
        defer { try? FileManager.default.removeItem(at: cwd) }
        let outsideDir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        try write("x", to: outsideDir.appendingPathComponent("outside.txt"))

        let tool = createLSTool(cwd: cwd.path)
        let result = try await tool.execute(
            "call-absolute",
            ["path": .string(outsideDir.path)],
            nil,
            nil
        )

        #expect(textOutput(result).contains("outside.txt"))
    }

    @Test("ls returns partial entries with a clear timeout note when timeBudget expires")
    func lsTimeoutReturnsPartialEntries() async throws {
        struct PartialTimeoutLSOps: LSOperations {
            func list(path: String) async throws -> [LSEntry] { [] }
            func list(
                path: String,
                limit: Int?,
                timeBudget: Double?,
                cancellation: CancellationHandle?
            ) async throws -> LSListResult {
                LSListResult(
                    entries: [
                        LSEntry(name: "alpha", kind: .directory, size: 64),
                        LSEntry(name: "beta.txt", kind: .file, size: 12),
                    ],
                    timedOut: true,
                    timeoutSeconds: timeBudget ?? 30
                )
            }
        }

        let dir = makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let tool = createLSTool(cwd: dir.path, options: LSToolOptions(operations: PartialTimeoutLSOps()))
        let result = try await tool.execute(
            "call-ls-timeout",
            ["path": .string("."), "timeoutSeconds": .int(3)],
            nil,
            nil
        )
        let output = textOutput(result)
        #expect(output.contains("alpha/"))
        #expect(output.contains("beta.txt"))
        #expect(output.contains("[timed out after 3s: showing 2 partial entries"))
        #expect(result.details?["timedOut"] == .bool(true))
    }
}

private func makeGrayscalePNG(width: Int, height: Int) -> Data {
    func crc32(_ bytes: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in bytes {
            crc ^= UInt32(b)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (0xEDB8_8320 ^ (crc >> 1)) : (crc >> 1)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
    func adler32(_ bytes: [UInt8]) -> UInt32 {
        var s1: UInt32 = 1
        var s2: UInt32 = 0
        for b in bytes {
            s1 = (s1 + UInt32(b)) % 65521
            s2 = (s2 + s1) % 65521
        }
        return (s2 << 16) | s1
    }
    func be32(_ v: UInt32) -> [UInt8] {
        [UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
    }
    func chunk(_ type: String, _ data: [UInt8]) -> [UInt8] {
        let t = Array(type.utf8)
        return be32(UInt32(data.count)) + t + data + be32(crc32(t + data))
    }

    let rowSize = 1 + width
    var raw = [UInt8](repeating: 0, count: rowSize * height)
    for y in 0..<height {
        let base = y * rowSize
        raw[base] = 0
        raw[base + 1] = UInt8(y & 0xFF)
    }
    var zlib: [UInt8] = [0x78, 0x01]
    var offset = 0
    while offset < raw.count {
        let len = min(65535, raw.count - offset)
        let isFinal: UInt8 = (offset + len == raw.count) ? 1 : 0
        zlib.append(isFinal)
        let u16 = UInt16(len)
        let nlen = ~u16
        zlib.append(UInt8(u16 & 0xFF))
        zlib.append(UInt8((u16 >> 8) & 0xFF))
        zlib.append(UInt8(nlen & 0xFF))
        zlib.append(UInt8((nlen >> 8) & 0xFF))
        zlib.append(contentsOf: raw[offset..<(offset + len)])
        offset += len
    }
    zlib.append(contentsOf: be32(adler32(raw)))

    var ihdr: [UInt8] = []
    ihdr += be32(UInt32(width))
    ihdr += be32(UInt32(height))
    ihdr += [8, 0, 0, 0, 0]

    var out: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    out += chunk("IHDR", ihdr)
    out += chunk("IDAT", zlib)
    out += chunk("IEND", [])
    return Data(out)
}
