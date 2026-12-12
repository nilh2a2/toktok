import Foundation
import SQLite3
import Testing
@testable import TokTokCore

@Suite("TokTokCore")
struct TokTokCoreTests {
    // MARK: - Protobuf Helpers

    private func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var bytes: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { b |= 0x80 }
            bytes.append(b)
        } while v != 0
        return Data(bytes)
    }

    private func encodeVarintField(_ number: Int, _ value: UInt64) -> Data {
        var d = encodeVarint(UInt64(number * 8))
        d.append(encodeVarint(value))
        return d
    }

    private func encodeBytesField(_ number: Int, _ payload: Data) -> Data {
        var d = encodeVarint(UInt64(number * 8 + 2))
        d.append(encodeVarint(UInt64(payload.count)))
        d.append(payload)
        return d
    }

    private func encodeTimestamp(seconds: UInt64, nanos: UInt64) -> Data {
        var d = Data()
        d.append(encodeVarintField(1, seconds))
        d.append(encodeVarintField(2, nanos))
        return d
    }

    // MARK: - Tests

    @Test("ProtobufReader respects field numbers for usage and timestamps")
    func protobufFieldDisambiguation() {
        // Usage has field 1 (enum=1532), field 2 (input=9000), field 3 (output=420)
        var usage = Data()
        usage.append(encodeVarintField(1, 1532))
        usage.append(encodeVarintField(2, 9000))
        usage.append(encodeVarintField(3, 420))

        let start = encodeTimestamp(seconds: 1_700_000_000, nanos: 250_000_000)
        let end = encodeTimestamp(seconds: 1_700_000_005, nanos: 750_000_000)

        var meta = Data()
        meta.append(encodeBytesField(1, start))
        meta.append(encodeBytesField(8, end))
        meta.append(encodeBytesField(9, usage))

        let sample = ProtobufReader.parseStepSample(meta)
        #expect(sample != nil)
        #expect(sample?.outputTokens == 420)
        #expect(abs((sample?.durationMs ?? 0) - 5500.0) < 0.01)
    }

    @Test("ProtobufReader filters stalled long-wait samples")
    func protobufFiltersWaitOutliers() {
        var usage = Data()
        usage.append(encodeVarintField(3, 50)) // 50 tokens over 150s = 0.33 tok/s -> filtered
        let start = encodeTimestamp(seconds: 1_700_000_000, nanos: 0)
        let end = encodeTimestamp(seconds: 1_700_000_150, nanos: 0)

        var meta = Data()
        meta.append(encodeBytesField(1, start))
        meta.append(encodeBytesField(7, end))
        meta.append(encodeBytesField(9, usage))

        #expect(ProtobufReader.parseStepSample(meta) == nil)
    }

    @Test("ProtobufReader extracts model name from head and tail")
    func protobufGenModelExtraction() {
        let model = "Claude Sonnet 4 (High)"
        let inner = encodeBytesField(21, Data(model.utf8))
        let head = encodeBytesField(1, inner)
        #expect(ProtobufReader.parseGenModel(head: head, tail: Data()) == model)

        // Tail fallback when head doesn't contain inner model
        var tail = Data([0x00, 0x11, 0x22])
        tail.append(encodeBytesField(19, Data("gemini-2.5-pro".utf8)))
        #expect(ProtobufReader.parseGenModel(head: Data(), tail: tail) == "gemini-2.5-pro")
    }

    @Test("PiScanner reads jsonl incrementally and handles rewrites")
    func piScannerIncrementalAndRewrite() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("toktok-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let sessionFile = tmp.appendingPathComponent("session.jsonl")

        let line1 = """
        {"message":{"role":"assistant","model":"claude-sonnet-4","timestamp":\(nowMs - 10_000),"durationMs":2000,"usage":{"output":160}}}
        """
        try (line1 + "\n").write(to: sessionFile, atomically: true, encoding: .utf8)

        let scanner = PiScanner(rootURL: tmp)
        let first = await scanner.scan(now: now)
        #expect(first.error == nil)
        #expect(first.samples.count == 1)
        #expect(first.samples[0].model == "claude-sonnet-4")
        #expect(first.samples[0].outputTokens == 160)

        // Append a second line
        let line2 = """
        {"message":{"role":"assistant","model":"claude-sonnet-4","timestamp":\(nowMs - 5_000),"durationMs":1000,"usage":{"output":100}}}
        """
        let handle = try FileHandle(forWritingTo: sessionFile)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((line2 + "\n").utf8))
        try handle.close()

        let second = await scanner.scan(now: now)
        #expect(second.samples.count == 2)

        // Rewrite smaller file -> old samples dropped
        try (line2 + "\n").write(to: sessionFile, atomically: true, encoding: .utf8)
        let third = await scanner.scan(now: now)
        #expect(third.samples.count == 1)
        #expect(third.samples[0].outputTokens == 100)
    }

    @Test("RateAggregator computes weighted rates across 1m/5m/15m windows")
    func rateAggregatorWindows() {
        let nowMs = 1_700_000_000_000.0
        let samples: [TokenSample] = [
            // Ended 10s ago -> in 1m, 5m, 15m (100 tok / 1s = 100 tok/s)
            TokenSample(startMs: nowMs - 11_000, durationMs: 1_000, outputTokens: 100, model: "model-a", path: "p", source: .pi),
            // Ended 2m ago -> in 5m, 15m (200 tok / 4s = 50 tok/s)
            TokenSample(startMs: nowMs - 124_000, durationMs: 4_000, outputTokens: 200, model: "model-a", path: "p", source: .pi),
            // Ended 10m ago -> in 15m only (500 tok / 5s = 100 tok/s)
            TokenSample(startMs: nowMs - 605_000, durationMs: 5_000, outputTokens: 500, model: "model-b", path: "p", source: .antigravity)
        ]

        let rows = RateAggregator.combine(samples: samples, nowMs: nowMs)
        #expect(rows.count == 2)
        // Most recently used first
        #expect(rows[0].model == "model-a")
        #expect(abs((rows[0].rate1m ?? 0) - 100.0) < 0.01)
        // 5m weighted: (100 + 200) / (1 + 4) = 60 tok/s
        #expect(abs((rows[0].rate5m ?? 0) - 60.0) < 0.01)
        #expect(abs((rows[0].rate15m ?? 0) - 60.0) < 0.01)

        #expect(rows[1].model == "model-b")
        #expect(rows[1].rate1m == nil)
        #expect(rows[1].rate5m == nil)
        #expect(abs((rows[1].rate15m ?? 0) - 100.0) < 0.01)
    }

    @Test("Formatting and short model names stay crisp")
    func formattingRules() {
        #expect(TokSpeedFormatting.formatRate(nil) == "—")
        #expect(TokSpeedFormatting.formatRate(0) == "—")
        #expect(TokSpeedFormatting.formatRate(5.432) == "5.43")
        #expect(TokSpeedFormatting.formatRate(84.26) == "84.3")
        #expect(TokSpeedFormatting.formatRate(128.7) == "129")
        #expect(TokSpeedFormatting.formatMenuBarRate(nil) == "— tok/s")
        #expect(TokSpeedFormatting.formatMenuBarRate(84.26) == "84.3 tok/s")
        #expect(TokSpeedFormatting.formatMenuBarRate(128.7) == "129 tok/s")

        #expect(TokSpeedFormatting.shortModelName("Claude Sonnet 4 (Thinking)") == "Sonnet 4")
        #expect(TokSpeedFormatting.shortModelName("anthropic/claude-sonnet-4-20250514") == "sonnet-4")
        #expect(TokSpeedFormatting.shortModelName("deepseek/deepseek-v4-flash") == "ds-v4-flash")
        #expect(TokSpeedFormatting.shortModelName("Gemini 3 Pro (High)") == "Gemini 3 Pro")
        #expect(TokSpeedFormatting.shortModelName("gpt-5-preview") == "gpt-5")
        #expect(TokSpeedFormatting.shortModelName("") == "—")
        #expect(TokSpeedFormatting.shortModelName("   ") == "—")
    }

    @Test("CommandCodeScanner reads user and tool turns incrementally")
    func commandCodeScannerTurns() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("toktok-cmd-test-\(UUID().uuidString)", isDirectory: true)
        let projectDir = tmp.appendingPathComponent("users-test-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date()
        let t0 = Int64(now.timeIntervalSince1970 * 1000) - 20_000
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let t1Date = Date(timeIntervalSince1970: Double(t0 + 5_000) / 1000.0)
        let t2Date = Date(timeIntervalSince1970: Double(t0 + 15_000) / 1000.0)

        let jsonl = """
        {"type":"session","id":"s1","timestamp":"\(iso.string(from: t1Date))"}
        {"type":"message","id":"u1","parentId":null,"timestamp":"\(iso.string(from: t1Date))","message":{"role":"user","meta":{"source":"user","createdAt":\(t0)}}}
        {"type":"message","id":"a1","parentId":"u1","timestamp":"\(iso.string(from: t1Date))","message":{"role":"assistant","meta":{"source":"model","createdAt":\(t0 + 4_000)}},"usage":{"outputTokens":400},"model":"deepseek/deepseek-v4-flash"}
        {"type":"message","id":"t1","parentId":"a1","timestamp":"\(iso.string(from: t1Date))","message":{"role":"user","meta":{"source":"tool"}}}
        {"type":"message","id":"a2","parentId":"t1","timestamp":"\(iso.string(from: t2Date))","message":{"role":"assistant","meta":{"source":"model","createdAt":\(t0 + 10_000)}},"usage":{"outputTokens":500},"model":"deepseek/deepseek-v4-flash"}
        """
        let sessionFile = projectDir.appendingPathComponent("abc.jsonl")
        try (jsonl + "\n").write(to: sessionFile, atomically: true, encoding: .utf8)

        // Checkpoints file should be ignored
        let checkpointsFile = projectDir.appendingPathComponent("abc.checkpoints.jsonl")
        try "{\"type\":\"checkpoint\"}\n".write(to: checkpointsFile, atomically: true, encoding: .utf8)

        let scanner = CommandCodeScanner(rootURL: tmp)
        let result = await scanner.scan(now: now)
        #expect(result.error == nil)
        #expect(result.samples.count == 2)
        // Turn 1: 400 tokens over 4000ms = 100 tok/s
        #expect(result.samples[0].outputTokens == 400)
        #expect(abs(result.samples[0].durationMs - 4000.0) < 1.0)
        // Turn 2: parent t1 timestamp is t0+5000, a2 createdAt is t0+10000 -> 5000ms, 500 tokens = 100 tok/s
        #expect(result.samples[1].outputTokens == 500)
        #expect(abs(result.samples[1].durationMs - 5000.0) < 2.0)
        #expect(result.samples[1].source == .commandCode)
    }

    @Test("ScannerHelpers parses ISO8601 timestamps and rejects boolean JSON numbers")
    func scannerHelperParsing() {
        #expect(ScannerHelpers.jsonNumber(42) == 42)
        #expect(ScannerHelpers.jsonNumber(true) == nil)
        #expect(ScannerHelpers.jsonNumber(false) == nil)

        let fractional = ScannerHelpers.parseISO8601Ms("2026-04-01T12:34:56.789Z")
        let basic = ScannerHelpers.parseISO8601Ms("2026-04-01T12:34:56Z")
        let offset = ScannerHelpers.parseISO8601Ms("2026-04-01T20:34:56+08:00")
        #expect(fractional != nil)
        #expect(basic != nil)
        #expect(offset != nil)
        if let fractional, let basic, let offset {
            #expect(abs((fractional - basic) - 789.0) < 0.5)
            #expect(abs(offset - basic) < 0.5)
        }
        #expect(ScannerHelpers.parseISO8601Ms("not-a-date") == nil)

        // PiScanner falls back to record-level ISO8601 timestamp when message.timestamp is absent
        let line = """
        {"timestamp":"2026-04-01T12:34:56Z","message":{"role":"assistant","model":"claude-sonnet-4","durationMs":2000,"usage":{"output":100}}}
        """
        let sample = PiScanner.parseLine(line, path: "p")
        #expect(sample != nil)
        #expect(sample?.startMs == basic)
    }

    @Test("RateAggregator clamps overflowing token counts without crashing")
    func rateAggregatorOverflowSafety() {
        let nowMs = 1_700_000_000_000.0
        let samples: [TokenSample] = [
            TokenSample(startMs: nowMs - 5_000, durationMs: 1_000, outputTokens: Double(UInt64.max), model: "huge-u64", path: "p", source: .antigravity),
            TokenSample(startMs: nowMs - 4_000, durationMs: 1_000, outputTokens: 1e308, model: "huge-inf", path: "p", source: .pi),
            TokenSample(startMs: nowMs - 3_000, durationMs: 1_000, outputTokens: 1e308, model: "huge-inf", path: "p", source: .pi)
        ]

        let rows = RateAggregator.combine(samples: samples, nowMs: nowMs)
        #expect(rows.count == 2)
        let u64Row = rows.first { $0.model == "huge-u64" }
        let infRow = rows.first { $0.model == "huge-inf" }
        #expect(u64Row?.totalTokens15m == Int.max)
        #expect(infRow?.totalTokens15m == 0)
        #expect(infRow?.rate1m == nil)
    }

    @Test("ProtobufReader.tailText rejects out-of-range field numbers safely")
    func protobufTailTextBounds() {
        let data = Data([0xaa, 0x01, 0x05, 0x6d, 0x6f, 0x64, 0x65, 0x6c])
        #expect(ProtobufReader.tailText(data, field: -1) == "")
        #expect(ProtobufReader.tailText(data, field: 0) == "")
        #expect(ProtobufReader.tailText(data, field: 15) == "")
        #expect(ProtobufReader.tailText(data, field: 2048) == "")
        #expect(ProtobufReader.tailText(data, field: 100_000) == "")
    }

    @Test("Model and display text sanitization strips ANSI escapes, control chars, and caps length")
    func sanitizationStripsControlAndCapsLength() {
        let dirty = "\u{1B}[31mclaude-sonnet-4\u{1B}[0m\u{0007}\n\u{202E}spoof"
        let clean = TokSpeedFormatting.sanitizeModelName(dirty)
        #expect(clean == "claude-sonnet-4spoof")
        #expect(!clean.contains("\u{1B}"))
        #expect(!clean.contains("\n"))

        let overlyLong = String(repeating: "a", count: 500)
        #expect(TokSpeedFormatting.sanitizeModelName(overlyLong).count == TokSpeedFormatting.maxModelNameLength)
        #expect(TokSpeedFormatting.shortModelName(String(repeating: " ", count: 10_000) + "gpt-5") == "gpt-5")
    }

    @Test("ScannerHelpers.readCompleteLines streams chunks, skips oversized/invalid lines, and rejects symlinks")
    func readCompleteLinesChunkedAndHardened() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("toktok-chunk-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let file = tmp.appendingPathComponent("stream.jsonl")
        var content = Data()
        content.append(Data("line-one\n".utf8))
        content.append(Data(repeating: 0x41, count: 120)) // oversized (> 64 bytes)
        content.append(Data("\n".utf8))
        content.append(Data([0xff, 0xfe, 0x0a])) // invalid UTF-8 line
        content.append(Data("line-two\npartial-line".utf8))
        try content.write(to: file)

        var lines: [String] = []
        let nextOffset = ScannerHelpers.readCompleteLines(
            atPath: file.path,
            from: 0,
            chunkSize: 16,
            maxLineBytes: 64,
            onTruncate: { Issue.record("Unexpected truncate") },
            onLine: { lines.append($0) }
        )

        #expect(lines == ["line-one", "line-two"])
        let expectedOffset = UInt64(content.count - "partial-line".utf8.count)
        #expect(nextOffset == expectedOffset)

        // Append newline to finish partial-line and verify incremental resume
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        try handle.close()

        var secondPass: [String] = []
        let finalOffset = ScannerHelpers.readCompleteLines(
            atPath: file.path,
            from: expectedOffset,
            chunkSize: 16,
            maxLineBytes: 64,
            onTruncate: { Issue.record("Unexpected truncate") },
            onLine: { secondPass.append($0) }
        )
        #expect(secondPass == ["partial-line"])
        #expect(finalOffset == UInt64(content.count + 1))

        // Symlink must be rejected
        let symlink = tmp.appendingPathComponent("link.jsonl")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: file)
        let linkOffset = ScannerHelpers.readCompleteLines(
            atPath: symlink.path,
            from: 0,
            onTruncate: {},
            onLine: { _ in Issue.record("Symlink should not be read") }
        )
        #expect(linkOffset == nil)
    }

    @Test("CommandCodeScanner bounds recordTimesMs cache size")
    func commandCodePrunesRecordTimes() {
        let nowMs = 1_700_000_000_000.0
        var map: [String: Double] = [:]
        for i in 0..<20 {
            map["id-\(i)"] = nowMs - Double(i) * 1_000
        }
        CommandCodeScanner.pruneRecordTimes(&map, nowMs: nowMs, maxEntries: 10)
        #expect(map.count <= 10)
        #expect(map["id-0"] != nil)
    }

    @Test("AntigravityScanner reads SQLite strictly read-only and skips symlinked databases")
    func antigravityReadOnlyAndSymlinkGuard() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("toktok-agy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let now = Date()
        let nowSec = UInt64(now.timeIntervalSince1970)

        // Create a valid SQLite database outside the scan directory for symlink testing,
        // and another inside the scan directory for direct read-only testing.
        let realDB = tmp.appendingPathComponent("valid.db")
        let externalDir = tmp.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let externalDB = externalDir.appendingPathComponent("target.db")

        func populateDB(at url: URL, model: String, tokens: UInt64) throws {
            var db: OpaquePointer?
            #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
            defer { if let db { sqlite3_close(db) } }

            let schema = """
                CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB);
                CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
                """
            #expect(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)

            var usage = Data()
            usage.append(encodeVarintField(3, tokens))
            let start = encodeTimestamp(seconds: nowSec - 10, nanos: 0)
            let end = encodeTimestamp(seconds: nowSec - 5, nanos: 0)
            var meta = Data()
            meta.append(encodeBytesField(1, start))
            meta.append(encodeBytesField(8, end))
            meta.append(encodeBytesField(9, usage))

            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT INTO steps (idx, step_type, metadata) VALUES (1, 15, ?);", -1, &stmt, nil) == SQLITE_OK)
            meta.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(stmt, 1, buf.baseAddress, Int32(buf.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
            sqlite3_finalize(stmt)

            let inner = encodeBytesField(21, Data(model.utf8))
            let genData = encodeBytesField(1, inner)
            var genStmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata (idx, data) VALUES (1, ?);", -1, &genStmt, nil) == SQLITE_OK)
            genData.withUnsafeBytes { buf in
                _ = sqlite3_bind_blob(genStmt, 1, buf.baseAddress, Int32(buf.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(sqlite3_step(genStmt) == SQLITE_DONE)
            sqlite3_finalize(genStmt)
        }

        try populateDB(at: realDB, model: "Gemini 3 Pro\u{1B}[31m", tokens: 500)
        try populateDB(at: externalDB, model: "escaped-symlink-model", tokens: 999)

        // Create a symlinked .db alongside a regular recent -wal file to test the symlink guard
        let symlinkDB = tmp.appendingPathComponent("sneaky.db")
        try FileManager.default.createSymbolicLink(at: symlinkDB, withDestinationURL: externalDB)
        let fakeWal = tmp.appendingPathComponent("sneaky.db-wal")
        try Data("wal".utf8).write(to: fakeWal)

        let scanner = AntigravityScanner(rootURL: tmp)
        let result = await scanner.scan(now: now)
        #expect(result.error == nil)
        #expect(result.samples.count == 1)
        #expect(result.samples[0].model == "Gemini 3 Pro")
        #expect(result.samples[0].outputTokens == 500)

        // Verify no -wal or -shm files were created for the idle realDB
        #expect(!FileManager.default.fileExists(atPath: realDB.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: realDB.path + "-shm"))
    }
}
