import Foundation
import SQLite3

/// Reads Antigravity CLI conversation databases in strictly non-intrusive read-only mode
/// using system `libsqlite3`, without spawning subprocesses or creating journal/WAL files.
public actor AntigravityScanner {
    private struct FileCache {
        var lastStepIndex: Int = -1
        var model: String = ""
    }

    private struct QueryOutput {
        var steps: [(index: Int, metadata: Data)]
        var model: String
    }

    private struct SQLiteError: Error {
        let message: String
    }

    private static let maxStepsPerQuery: Int64 = 2000
    private static let maxMetadataBytes: Int64 = 1_048_576
    private static let maxGenSliceBytes: Int = 4096

    private static let ignorableErrorSubstrings = [
        "no such file",
        "not found",
        "cannot access",
        "permission denied",
        "enoent",
        "unable to open database file",
        "no such table"
    ]

    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var caches: [String: FileCache] = [:]

    public init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        guard ScannerHelpers.directoryExists(at: rootURL) else {
            samples.removeAll()
            caches.removeAll()
            return ([], nil)
        }

        let cutoff = now.addingTimeInterval(-TokSpeedFormatting.recentFileMinutes * 60)
        var recentPaths: [String] = []

        if let contents = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents where url.pathExtension == "db" {
                // Require the main .db entry itself to be a regular file (reject symlinks/directories)
                // before inspecting any companion -wal file mtime.
                guard let dbDate = modificationDate(of: url) else { continue }
                // Also check the companion -wal file mtime, because WAL-mode writes update
                // the -wal file before checkpointing back into the main .db file.
                let walDate = modificationDate(of: URL(fileURLWithPath: url.path + "-wal"))
                let latest = walDate.map { max(dbDate, $0) } ?? dbDate
                guard latest >= cutoff else { continue }
                recentPaths.append(url.path)
            }
        }

        let recentSet = Set(recentPaths)
        caches = caches.filter { recentSet.contains($0.key) }

        var lastError: String?
        for path in recentPaths {
            if let error = readDatabase(atPath: path) {
                lastError = error
            }
        }

        ScannerHelpers.pruneSamples(&samples, nowMs: now.timeIntervalSince1970 * 1000.0)
        return (samples, lastError)
    }

    private func modificationDate(of url: URL) -> Date? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
              values.isRegularFile == true
        else { return nil }
        return values.contentModificationDate
    }

    private func readDatabase(atPath path: String) -> String? {
        var cache = caches[path] ?? FileCache()
        switch queryDatabase(atPath: path, afterStep: cache.lastStepIndex) {
        case let .success(rows):
            let sanitizedModel = TokSpeedFormatting.sanitizeModelName(rows.model)
            if !sanitizedModel.isEmpty {
                cache.model = sanitizedModel
            }
            let modelName = cache.model.isEmpty ? "gemini" : cache.model
            for step in rows.steps {
                if let parsed = ProtobufReader.parseStepSample(step.metadata) {
                    samples.append(
                        TokenSample(
                            startMs: parsed.startMs,
                            durationMs: parsed.durationMs,
                            outputTokens: parsed.outputTokens,
                            model: modelName,
                            path: path,
                            source: .antigravity
                        )
                    )
                    cache.lastStepIndex = max(cache.lastStepIndex, step.index)
                }
            }
            caches[path] = cache
            return nil
        case let .failure(error):
            return shouldReportError(error.message)
                ? TokSpeedFormatting.sanitizeDisplayText(error.message, maxLength: 256)
                : nil
        }
    }

    private func queryDatabase(atPath path: String, afterStep: Int) -> Result<QueryOutput, SQLiteError> {
        // Attempt 1: standard read-only (sees live WAL changes when -shm exists without creating files).
        // Attempt 2: immutable URI read-only (reads idle DBs without touching disk or creating -wal/-shm).
        // Strictly read-only: never fall back to SQLITE_OPEN_READWRITE so we cannot modify live DBs.
        let encoded = encodeSQLiteURIPath(path)
        let attempts: [(target: String, flags: Int32)] = [
            (path, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW),
            ("file:\(encoded)?immutable=1", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOFOLLOW)
        ]

        var lastMessage = ""
        for attempt in attempts {
            var db: OpaquePointer?
            let openCode = sqlite3_open_v2(attempt.target, &db, attempt.flags, nil)
            defer {
                if let db { sqlite3_close(db) }
            }

            guard openCode == SQLITE_OK, let db else {
                lastMessage = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unable to open database file"
                if !isOpenError(lastMessage) { break }
                continue
            }

            sqlite3_busy_timeout(db, 2000)
            sqlite3_exec(db, "PRAGMA query_only = ON;", nil, nil, nil)
            sqlite3_exec(db, "PRAGMA trusted_schema = OFF;", nil, nil, nil)

            do {
                return .success(try executeQueries(on: db, afterStep: afterStep))
            } catch {
                lastMessage = error.message
                if !isOpenError(lastMessage) {
                    return .failure(error)
                }
            }
        }

        return .failure(SQLiteError(message: lastMessage))
    }

    private func executeQueries(on db: OpaquePointer, afterStep: Int) throws(SQLiteError) -> QueryOutput {
        var steps: [(index: Int, metadata: Data)] = []
        var model = ""

        // 1. Fetch new planning steps (step_type = 15) with bounded row count and blob size
        let stepSQL = """
            SELECT idx, metadata
            FROM steps
            WHERE step_type = 15 AND idx > ? AND length(metadata) <= ?
            ORDER BY idx ASC
            LIMIT ?;
            """
        var stepStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, stepSQL, -1, &stepStmt, nil) == SQLITE_OK, let stepStmt else {
            throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stepStmt) }

        sqlite3_bind_int64(stepStmt, 1, Int64(afterStep))
        sqlite3_bind_int64(stepStmt, 2, Self.maxMetadataBytes)
        sqlite3_bind_int64(stepStmt, 3, Self.maxStepsPerQuery)
        while true {
            let rc = sqlite3_step(stepStmt)
            if rc == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stepStmt, 0))
                if let data = columnData(stepStmt, index: 1, maxBytes: Int(Self.maxMetadataBytes)) {
                    steps.append((index: idx, metadata: data))
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw SQLiteError(message: String(cString: sqlite3_errmsg(db)))
            }
        }

        // 2. Fetch head & tail slices of the newest gen_metadata record for the model name
        let genSQL = """
            SELECT substr(data, 1, 2048), substr(data, max(1, length(data) - 255))
            FROM gen_metadata
            ORDER BY idx DESC
            LIMIT 1;
            """
        var genStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, genSQL, -1, &genStmt, nil) == SQLITE_OK, let genStmt {
            defer { sqlite3_finalize(genStmt) }
            if sqlite3_step(genStmt) == SQLITE_ROW {
                let head = columnData(genStmt, index: 0, maxBytes: Self.maxGenSliceBytes) ?? Data()
                let tail = columnData(genStmt, index: 1, maxBytes: Self.maxGenSliceBytes) ?? Data()
                model = ProtobufReader.parseGenModel(head: head, tail: tail)
            }
        }

        return QueryOutput(steps: steps, model: model)
    }

    private func columnData(_ stmt: OpaquePointer, index: Int32, maxBytes: Int) -> Data? {
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0, count <= maxBytes, let ptr = sqlite3_column_blob(stmt, index) else { return nil }
        return Data(bytes: ptr, count: count)
    }

    private func encodeSQLiteURIPath(_ path: String) -> String {
        path
            .replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3f")
            .replacingOccurrences(of: "#", with: "%23")
    }

    private func isOpenError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("unable to open database file")
            || lower.contains("readonly")
            || lower.contains("attempt to write")
    }

    private func shouldReportError(_ message: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        return !Self.ignorableErrorSubstrings.contains(where: { lower.contains($0) })
    }
}
