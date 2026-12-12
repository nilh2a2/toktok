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

    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var files: [String: FileState] = [:]
    private var lastError: String?

    public init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            self.rootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".commandcode/projects", isDirectory: true)
        }
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            samples.removeAll()
            files.removeAll()
            lastError = nil
            return ([], nil)
        }

        let cutoff = now.addingTimeInterval(-TokSpeedFormatting.recentFileMinutes * 60)
        var recentPaths: [String] = []

        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let name = fileURL.lastPathComponent
                guard name.hasSuffix(".jsonl"), !name.hasSuffix(".checkpoints.jsonl") else { continue }
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      values.isRegularFile == true,
                      let modDate = values.contentModificationDate,
                      modDate >= cutoff
                else { continue }
                recentPaths.append(fileURL.path)
            }
        }

        let recentSet = Set(recentPaths)
        for path in Array(files.keys) where !recentSet.contains(path) {
            files.removeValue(forKey: path)
        }

        for path in recentPaths {
            readFile(atPath: path)
        }

        prune(nowMs: now.timeIntervalSince1970 * 1000.0)
        lastError = nil
        return (samples, lastError)
    }

    private func readFile(atPath path: String) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64
        else { return }

        var state = files[path] ?? FileState()
        if fileSize < state.offset {
            samples.removeAll { $0.path == path }
            state = FileState()
        }
        guard fileSize > state.offset else { return }

        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: state.offset)
            guard let chunk = try handle.readToEnd(), !chunk.isEmpty else { return }
            guard let lastNewline = chunk.lastIndex(of: 0x0A) else { return }

            let consumedCount = chunk.distance(from: chunk.startIndex, to: lastNewline) + 1
            let completeSlice = chunk.prefix(consumedCount)

            if let text = String(data: completeSlice, encoding: .utf8) {
                for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    if let sample = processLine(String(rawLine), path: path, state: &state) {
                        samples.append(sample)
                    }
                }
            }

            state.offset += UInt64(consumedCount)
            files[path] = state
        } catch {
            // File vanished or transiently unreadable; next scan retries.
        }
    }

    private func processLine(_ line: String, path: String, state: inout FileState) -> TokenSample? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["type"] as? String) == "message"
        else { return nil }

        let message = json["message"] as? [String: Any]
        let meta = message?["meta"] as? [String: Any]
        let createdAtMs = Self.numberValue(meta?["createdAt"])
        let recordTsMs = (json["timestamp"] as? String).flatMap(Self.parseISO8601Ms)

        // Record effective timestamp for this message so child assistant turns can compute duration:
        // - For user prompts (`meta.createdAt` present), `createdAt` is when the user submitted.
        // - For tool results (`meta.createdAt` absent), `record.timestamp` is when the tool returned.
        if let id = json["id"] as? String, !id.isEmpty,
           let effectiveTs = createdAtMs ?? recordTsMs
        {
            state.recordTimesMs[id] = effectiveTs
        }

        guard (message?["role"] as? String) == "assistant",
              let usage = json["usage"] as? [String: Any],
              let outputTokens = Self.numberValue(usage["outputTokens"]),
              outputTokens > 0
        else { return nil }

        guard let parentId = json["parentId"] as? String,
              let startMs = state.recordTimesMs[parentId],
              let endMs = createdAtMs ?? recordTsMs
        else { return nil }

        let durationMs = endMs - startMs
        guard durationMs > 0, startMs > 0 else { return nil }

        // Ignore stalls (sleep, human pause, rate-limit wait) that would distort tok/s.
        if durationMs > 120_000 && (outputTokens / (durationMs / 1000.0)) < 5.0 {
            return nil
        }

        let model = (json["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "cmd"
        return TokenSample(
            startMs: startMs,
            durationMs: durationMs,
            outputTokens: outputTokens,
            model: model,
            path: path,
            source: .commandCode
        )
    }

    private static func numberValue(_ raw: Any?) -> Double? {
        if let n = raw as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let val = n.doubleValue
            return val.isFinite ? val : nil
        }
        return nil
    }

    private static func parseISO8601Ms(_ str: String) -> Double? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: str) {
            return date.timeIntervalSince1970 * 1000.0
        }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        if let date = basic.date(from: str) {
            return date.timeIntervalSince1970 * 1000.0
        }
        return nil
    }

    private func prune(nowMs: Double) {
        let cutoff = nowMs - TokSpeedFormatting.retainMs - 60_000.0
        samples.removeAll { $0.endMs < cutoff }
    }
}
