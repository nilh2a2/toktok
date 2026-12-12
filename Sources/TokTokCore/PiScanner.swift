import Foundation

/// Reads finished assistant message samples incrementally from `~/.pi/agent/sessions/**/*.jsonl`.
public actor PiScanner {
    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var fileOffsets: [String: UInt64] = [:]

    public init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".pi/agent/sessions", isDirectory: true)
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        guard ScannerHelpers.directoryExists(at: rootURL) else {
            samples.removeAll()
            fileOffsets.removeAll()
            return ([], nil)
        }

        let cutoff = now.addingTimeInterval(-TokSpeedFormatting.recentFileMinutes * 60)
        let recentPaths = ScannerHelpers.recentFiles(in: rootURL, since: cutoff) {
            $0.pathExtension == "jsonl"
        }

        let recentSet = Set(recentPaths)
        fileOffsets = fileOffsets.filter { recentSet.contains($0.key) }

        for path in recentPaths {
            readFile(atPath: path)
        }

        ScannerHelpers.pruneSamples(&samples, nowMs: now.timeIntervalSince1970 * 1000.0)
        return (samples, nil)
    }

    private func readFile(atPath path: String) {
        if let newOffset = ScannerHelpers.readCompleteLines(
            atPath: path,
            from: fileOffsets[path] ?? 0,
            onTruncate: {
                samples.removeAll { $0.path == path }
            },
            onLine: { line in
                if let parsed = Self.parseLine(line, path: path) {
                    samples.append(parsed)
                }
            }
        ) {
            fileOffsets[path] = newOffset
        }
    }

    public static func parseLine(_ line: String, path: String) -> TokenSample? {
        guard line.contains("\"usage\""),
              let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = json["message"] as? [String: Any],
              (message["role"] as? String) == "assistant",
              let usage = message["usage"] as? [String: Any]
        else { return nil }

        guard let output = ScannerHelpers.jsonNumber(usage["output"]), output > 0,
              let durationMs = ScannerHelpers.jsonNumber(message["durationMs"]), durationMs > 0
        else { return nil }

        let ts: Double
        if let msgTs = ScannerHelpers.jsonNumber(message["timestamp"]) {
            ts = msgTs
        } else if let recordTsStr = json["timestamp"] as? String,
                  let parsedMs = ScannerHelpers.parseISO8601Ms(recordTsStr)
        {
            ts = parsedMs
        } else {
            return nil
        }

        guard ts.isFinite else { return nil }
        let rawModel = ScannerHelpers.nonEmptyString(message["model"]) ?? "unknown"
        let sanitizedModel = TokSpeedFormatting.sanitizeModelName(rawModel)
        let model = sanitizedModel.isEmpty ? "unknown" : sanitizedModel
        return TokenSample(
            startMs: ts,
            durationMs: durationMs,
            outputTokens: output,
            model: model,
            path: path,
            source: .pi
        )
    }
}
