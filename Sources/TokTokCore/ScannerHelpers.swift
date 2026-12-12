import Foundation

/// Shared file-scanning, JSONL-reading, and timestamp/number parsing utilities
/// used across TokTokCore scanners.
enum ScannerHelpers {
    private static let isoFractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let isoBasic = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    static func directoryExists(at url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    static func recentFiles(
        in rootURL: URL,
        since cutoff: Date,
        matching filter: (URL) -> Bool
    ) -> [String] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        let keySet = Set(keys)
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var paths: [String] = []
        for case let fileURL as URL in enumerator {
            guard filter(fileURL),
                  let values = try? fileURL.resourceValues(forKeys: keySet),
                  values.isRegularFile == true,
                  let modDate = values.contentModificationDate,
                  modDate >= cutoff
            else { continue }
            paths.append(fileURL.path)
        }
        return paths
    }

    /// Reads newly appended complete newline-terminated lines from `path` starting at `currentOffset`.
    /// Calls `onTruncate` if the file shrank below `currentOffset`.
    /// Returns the updated byte offset if the file was truncated or new complete lines were consumed.
    static func readCompleteLines(
        atPath path: String,
        from currentOffset: UInt64,
        onTruncate: () -> Void,
        onLine: (String) -> Void
    ) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64
        else { return nil }

        var offset = currentOffset
        var didTruncate = false
        if fileSize < offset {
            // File was truncated/rewritten rather than appended.
            onTruncate()
            offset = 0
            didTruncate = true
        }
        guard fileSize > offset else { return didTruncate ? 0 : nil }

        guard let handle = FileHandle(forReadingAtPath: path) else {
            return didTruncate ? 0 : nil
        }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: offset)
            guard let chunk = try handle.readToEnd(), !chunk.isEmpty else {
                return didTruncate ? 0 : nil
            }

            // Only advance offset through the last complete newline so partial lines
            // are retried cleanly on the next tick.
            guard let lastNewline = chunk.lastIndex(of: 0x0A) else {
                return didTruncate ? 0 : nil
            }
            let consumedCount = chunk.distance(from: chunk.startIndex, to: lastNewline) + 1
            let completeSlice = chunk.prefix(consumedCount)

            if let text = String(data: completeSlice, encoding: .utf8) {
                for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
                    onLine(String(rawLine))
                }
            }

            return offset + UInt64(consumedCount)
        } catch {
            // File vanished or transiently unreadable; next scan retries.
            return didTruncate ? 0 : nil
        }
    }

    static func jsonNumber(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else {
            return nil
        }
        let val = n.doubleValue
        return val.isFinite ? val : nil
    }

    static func nonEmptyString(_ raw: Any?) -> String? {
        guard let s = raw as? String, !s.isEmpty else { return nil }
        return s
    }

    static func parseISO8601Ms(_ str: String) -> Double? {
        if let date = try? isoFractional.parse(str) {
            return date.timeIntervalSince1970 * 1000.0
        }
        if let date = try? isoBasic.parse(str) {
            return date.timeIntervalSince1970 * 1000.0
        }
        return nil
    }

    /// Returns true for requests that likely stalled (human approval, rate-limit wait, sleep)
    /// and would distort tok/s.
    static func isStalledSample(durationMs: Double, outputTokens: Double) -> Bool {
        durationMs > 120_000 && (outputTokens / (durationMs / 1000.0)) < 5.0
    }

    static func pruneSamples(_ samples: inout [TokenSample], nowMs: Double) {
        let cutoff = nowMs - TokSpeedFormatting.retainMs - 60_000.0
        samples.removeAll { $0.endMs < cutoff }
    }
}
