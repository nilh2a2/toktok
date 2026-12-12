import Foundation

/// Reads finished assistant message samples incrementally from Command Code (`cmd`)
/// session logs under `~/.commandcode/projects/**/*.jsonl`.
///
/// Command Code writes each turn pair (assistant + tool result) once the tool finishes:
/// - `message.meta.createdAt` on an assistant record marks when the model finished generating.
/// - Its parent record's `message.meta.createdAt` (for a user prompt) or `timestamp` (for a tool
///   result) marks when the request to the model began.
public actor CommandCodeScanner {
    private struct FileState {
        var offset: UInt64 = 0
        var recordTimesMs: [String: Double] = [:]
    }

    private static let maxRecordTimesPerFile = 4096
    private static let recordTimeRetainMs: Double = 60 * 60_000

    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var files: [String: FileState] = [:]

    public init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".commandcode/projects", isDirectory: true)
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        guard ScannerHelpers.directoryExists(at: rootURL) else {
            samples.removeAll()
            files.removeAll()
            return ([], nil)
        }

        let cutoff = now.addingTimeInterval(-TokSpeedFormatting.recentFileMinutes * 60)
        let recentPaths = ScannerHelpers.recentFiles(in: rootURL, since: cutoff) {
            let name = $0.lastPathComponent
            return name.hasSuffix(".jsonl") && !name.hasSuffix(".checkpoints.jsonl")
        }

        let recentSet = Set(recentPaths)
        files = files.filter { recentSet.contains($0.key) }

        let nowMs = now.timeIntervalSince1970 * 1000.0
        for path in recentPaths {
            readFile(atPath: path, nowMs: nowMs)
        }

        ScannerHelpers.pruneSamples(&samples, nowMs: nowMs)
        return (samples, nil)
    }

    private func readFile(atPath path: String, nowMs: Double) {
        var state = files[path] ?? FileState()
        if let newOffset = ScannerHelpers.readCompleteLines(
            atPath: path,
            from: state.offset,
            onTruncate: {
                samples.removeAll { $0.path == path }
                state = FileState()
            },
            onLine: { line in
                if let sample = processLine(line, path: path, state: &state) {
                    samples.append(sample)
                }
            }
        ) {
            state.offset = newOffset
            Self.pruneRecordTimes(&state.recordTimesMs, nowMs: nowMs, maxEntries: Self.maxRecordTimesPerFile)
            files[path] = state
        }
    }

    static func pruneRecordTimes(
        _ recordTimesMs: inout [String: Double],
        nowMs: Double,
        maxEntries: Int = maxRecordTimesPerFile
    ) {
        guard recordTimesMs.count > maxEntries else { return }
        let cutoff = nowMs - recordTimeRetainMs
        recordTimesMs = recordTimesMs.filter { $0.value >= cutoff }
        guard recordTimesMs.count > maxEntries else { return }
        let keepCount = max(1, maxEntries / 2)
        let newest = recordTimesMs.sorted { $0.value > $1.value }.prefix(keepCount)
        recordTimesMs = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    private func processLine(_ line: String, path: String, state: inout FileState) -> TokenSample? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["type"] as? String) == "message"
        else { return nil }

        let message = json["message"] as? [String: Any]
        let meta = message?["meta"] as? [String: Any]
        let createdAtMs = ScannerHelpers.jsonNumber(meta?["createdAt"])
        let recordTsMs = (json["timestamp"] as? String).flatMap(ScannerHelpers.parseISO8601Ms)

        // Record effective timestamp for this message so child assistant turns can compute duration:
        // - For user prompts (`meta.createdAt` present), `createdAt` is when the user submitted.
        // - For tool results (`meta.createdAt` absent), `record.timestamp` is when the tool returned.
        if let id = ScannerHelpers.nonEmptyString(json["id"]),
           let effectiveTs = createdAtMs ?? recordTsMs
        {
            state.recordTimesMs[id] = effectiveTs
        }

        guard (message?["role"] as? String) == "assistant",
              let usage = json["usage"] as? [String: Any],
              let outputTokens = ScannerHelpers.jsonNumber(usage["outputTokens"]),
              outputTokens > 0
        else { return nil }

        guard let parentId = json["parentId"] as? String,
              let startMs = state.recordTimesMs[parentId],
              let endMs = createdAtMs ?? recordTsMs
        else { return nil }

        let durationMs = endMs - startMs
        guard durationMs > 0, startMs > 0,
              !ScannerHelpers.isStalledSample(durationMs: durationMs, outputTokens: outputTokens)
        else { return nil }

        let rawModel = ScannerHelpers.nonEmptyString(json["model"]) ?? "cmd"
        let sanitizedModel = TokSpeedFormatting.sanitizeModelName(rawModel)
        let model = sanitizedModel.isEmpty ? "cmd" : sanitizedModel
        return TokenSample(
            startMs: startMs,
            durationMs: durationMs,
            outputTokens: outputTokens,
            model: model,
            path: path,
            source: .commandCode
        )
    }
}
