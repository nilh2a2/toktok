import Foundation
import SQLite3

/// Reads Antigravity CLI conversation databases in strictly non-intrusive read-only mode
/// using system `libsqlite3`, without spawning subprocesses or creating journal/WAL files.
public actor AntigravityScanner {
    private struct FileCache {
        var lastStepIndex: Int = -1
        var model: String = ""
    }

    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var caches: [String: FileCache] = [:]
    private var lastError: String?

    public init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            self.rootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        }
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            samples.removeAll()
            caches.removeAll()
            lastError = nil
            return ([], nil)
        }

        let cutoff = now.addingTimeInterval(-TokSpeedFormatting.recentFileMinutes * 60)
        var recentPaths: [String] = []

        if let contents = try? fm.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in contents where url.pathExtension == "db" {
                let dbDate = modificationDate(of: url)
                // Also check the companion -wal file mtime, because WAL-mode writes update
                // the -wal file before checkpointing back into the main .db file.
                let walURL = URL(fileURLWithPath: url.path + "-wal")
                let walDate = modificationDate(of: walURL)
                let latest = [dbDate, walDate].compactMap { $0 }.max()
                guard let latest, latest >= cutoff else { continue }
                recentPaths.append(url.path)
            }
        }

        let recentSet = Set(recentPaths)
        for path in Array(caches.keys) where !recentSet.contains(path) {
            caches.removeValue(forKey: path)
        }

        lastError = nil
        for path in recentPaths {
            readDatabase(atPath: path)
        }

        prune(nowMs: now.timeIntervalSince1970 * 1000.0)
        return (samples, lastError)
    }

    private func modificationDate(of url: URL) -> Date? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
              values.isRegularFile == true
        else { return nil }
        return values.contentModificationDate
    }

    private func readDatabase(atPath path: String) {
        var cache = caches[path] ?? FileCache()
        let result = queryDatabase(atPath: path, afterStep: cache.lastStepIndex)

        switch result {
        case let .success(rows):
            if !rows.model.isEmpty {
                cache.model = rows.model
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
        case let .failure(errorMessage):
            if let errorMessage {
                lastError = errorMessage
            }
        }
    }

    private struct QueryOutput {
        var steps: [(index: Int, metadata: Data)]
        var model: String
    }

    private enum QueryResult {
        case success(QueryOutput)
        case failure(String?)
    }

    private func queryDatabase(atPath path: String, afterStep: Int) -> QueryResult {
        // Attempt 1: standard read-only (sees live WAL changes when -shm exists without creating files).
        // Attempt 2: immutable URI read-only (reads idle DBs without touching disk or creating -wal/-shm).
        // Attempt 3: read-write without CREATE flag, only if the file exists and is non-empty.
        let encoded = encodeSQLiteURIPath(path)
        let attempts: [(target: String, flags: Int32, requireExistingNonEmpty: Bool)] = [
            (path, SQLITE_OPEN_READONLY, false),
            ("file:\(encoded)?immutable=1", SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, false),
            (path, SQLITE_OPEN_READWRITE, true)
        ]

        var lastMessage = ""
        for attempt in attempts {
            if attempt.requireExistingNonEmpty {
                guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                      let size = attrs[.size] as? UInt64,
                      size > 0
                else {
                    return .failure(nil)
                }
            }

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

            switch executeQueries(on: db, afterStep: afterStep) {
            case let .success(output):
                return .success(output)
            case let .failure(msg):
                lastMessage = msg
                if !isOpenError(msg) {
                    return .failure(shouldReportError(msg) ? msg : nil)
                }
            }
        }

        return .failure(shouldReportError(lastMessage) ? lastMessage : nil)
    }

    private enum ExecResult {
        case success(QueryOutput)
        case failure(String)
    }

    private func executeQueries(on db: OpaquePointer, afterStep: Int) -> ExecResult {
        var steps: [(index: Int, metadata: Data)] = []
        var model = ""

        // 1. Fetch new planning steps (step_type = 15)
        let stepSQL = "SELECT idx, metadata FROM steps WHERE step_type = 15 AND idx > ? ORDER BY idx ASC;"
        var stepStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, stepSQL, -1, &stepStmt, nil) == SQLITE_OK, let stepStmt else {
            return .failure(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stepStmt) }

        sqlite3_bind_int64(stepStmt, 1, Int64(afterStep))
        while true {
            let rc = sqlite3_step(stepStmt)
            if rc == SQLITE_ROW {
                let idx = Int(sqlite3_column_int64(stepStmt, 0))
                let byteCount = Int(sqlite3_column_bytes(stepStmt, 1))
                if byteCount > 0, let ptr = sqlite3_column_blob(stepStmt, 1) {
                    let data = Data(bytes: ptr, count: byteCount)
                    steps.append((index: idx, metadata: data))
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                return .failure(String(cString: sqlite3_errmsg(db)))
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
                let headCount = Int(sqlite3_column_bytes(genStmt, 0))
                let head = (headCount > 0 && sqlite3_column_blob(genStmt, 0) != nil)
                    ? Data(bytes: sqlite3_column_blob(genStmt, 0)!, count: headCount)
                    : Data()

                let tailCount = Int(sqlite3_column_bytes(genStmt, 1))
                let tail = (tailCount > 0 && sqlite3_column_blob(genStmt, 1) != nil)
                    ? Data(bytes: sqlite3_column_blob(genStmt, 1)!, count: tailCount)
                    : Data()

                model = ProtobufReader.parseGenModel(head: head, tail: tail)
            }
        }

        return .success(QueryOutput(steps: steps, model: model))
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
        let ignorable = [
            "no such file",
            "not found",
            "cannot access",
            "permission denied",
            "enoent",
            "unable to open database file",
            "no such table"
        ]
        return !ignorable.contains(where: { lower.contains($0) })
    }

    private func prune(nowMs: Double) {
        let cutoff = nowMs - TokSpeedFormatting.retainMs - 60_000.0
        samples.removeAll { $0.endMs < cutoff }
    }
}
