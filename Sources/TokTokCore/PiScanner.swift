import Foundation

/// Reads finished assistant message samples incrementally from `~/.pi/agent/sessions/**/*.jsonl`.
public actor PiScanner {
    private let rootURL: URL
    private var samples: [TokenSample] = []
    private var fileOffsets: [String: UInt64] = [:]
    private var lastError: String?

    public init(rootURL: URL? = nil) {
        if let rootURL {
            self.rootURL = rootURL
        } else {
            self.rootURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".pi/agent/sessions", isDirectory: true)
        }
    }

    public func scan(now: Date = Date()) -> (samples: [TokenSample], error: String?) {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: rootURL.path, isDirectory: &isDir), isDir.boolValue else {
            samples.removeAll()
            fileOffsets.removeAll()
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
                guard fileURL.pathExtension == "jsonl" else { continue }
                guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      values.isRegularFile == true,
                      let modDate = values.contentModificationDate,
                      modDate >= cutoff
                else { continue }
                recentPaths.append(fileURL.path)
            }
        }

        let recentSet = Set(recentPaths)
        for path in Array(fileOffsets.keys) where !recentSet.contains(path) {
            fileOffsets.removeValue(forKey: path)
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

        var offset = fileOffsets[path] ?? 0
        if fileSize < offset {
            // File was truncated/rewritten rather than appended.
            samples.removeAll { $0.path == path }
            offset = 0
        }
        guard fileSize > offset else { return }

        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: offset)
            guard let chunk = try handle.readToEnd(), !chunk.isEmpty else { return }

            // Only advance offset through the last complete newline so partial lines
            // are retried cleanly on the next tick.
            guard let lastNewline = chunk.lastIndex(of: 0x0A) else { return }
            let consumedCount = chunk.distance(from: chunk.startIndex, to: lastNewline) + 1
            let completeSlice = chunk.prefix(consumedCount)

            if let text = String(data: completeSlice, encoding: .utf8) {
                for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    if let parsed = Self.parseLine(String(line), path: path) {
                        samples.append(parsed)
                    }
                }
            }

            fileOffsets[path] = offset + UInt64(consumedCount)
        } catch {
            // File vanished or transiently unreadable; next scan handles it.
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

        guard let output = numberValue(usage["output"]), output > 0,
              let durationMs = numberValue(message["durationMs"]), durationMs > 0
        else { return nil }

        let ts: Double
        if let msgTs = numberValue(message["timestamp"]) {
            ts = msgTs
        } else if let recordTsStr = json["timestamp"] as? String,
                  let parsedDate = parseISO8601(recordTsStr)
        {
            ts = parsedDate.timeIntervalSince1970 * 1000.0
        } else {
            return nil
        }

        guard ts.isFinite else { return nil }
        let model = (message["model"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "unknown"
        return TokenSample(
            startMs: ts,
            durationMs: durationMs,
            outputTokens: output,
            model: model,
            path: path,
            source: .pi
        )
    }

    private static func numberValue(_ raw: Any?) -> Double? {
        if let n = raw as? NSNumber {
            // Avoid matching booleans bridged as NSNumber.
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            let val = n.doubleValue
            return val.isFinite ? val : nil
        }
        return nil
    }

    private static func parseISO8601(_ str: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: str) { return date }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: str)
    }

    private func prune(nowMs: Double) {
        let cutoff = nowMs - TokSpeedFormatting.retainMs - 60_000.0
        samples.removeAll { $0.endMs < cutoff }
    }
}
