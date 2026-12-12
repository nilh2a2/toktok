import Darwin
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

    static let defaultChunkSize = 1_048_576     // 1 MiB per read
    static let defaultMaxLineBytes = 4_194_304  // 4 MiB max buffered line

    /// Reads newly appended complete newline-terminated lines from `path` starting at `currentOffset`
    /// using bounded chunked I/O so large files or oversized lines never exhaust memory.
    /// Calls `onTruncate` if the file shrank below `currentOffset`.
    /// Returns the updated byte offset if the file was truncated or new complete lines were consumed.
    static func readCompleteLines(
        atPath path: String,
        from currentOffset: UInt64,
        chunkSize: Int = defaultChunkSize,
        maxLineBytes: Int = defaultMaxLineBytes,
        onTruncate: () -> Void,
        onLine: (String) -> Void
    ) -> UInt64? {
        // Open directly with O_NOFOLLOW + O_NONBLOCK and verify via fstat to avoid
        // symlink/FIFO TOCTOU races between stat and open.
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 0
        else {
            close(fd)
            return nil
        }

        let fileSize = UInt64(st.st_size)
        var offset = currentOffset
        var didTruncate = false
        if fileSize < offset {
            // File was truncated/rewritten rather than appended.
            onTruncate()
            offset = 0
            didTruncate = true
        }
        guard fileSize > offset else {
            close(fd)
            return didTruncate ? 0 : nil
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }

        let safeChunkSize = max(1, chunkSize)
        let safeMaxLineBytes = max(1, maxLineBytes)
        var consumedOffset = offset

        do {
            try handle.seek(toOffset: offset)

            var pending = Data()
            var pendingByteCount: UInt64 = 0
            var skippingOversizedLine = false

            while true {
                guard let chunk = try handle.read(upToCount: safeChunkSize), !chunk.isEmpty else {
                    break
                }

                var cursor = chunk.startIndex
                while cursor < chunk.endIndex {
                    if let nlIndex = chunk[cursor...].firstIndex(of: 0x0A) {
                        let segment = chunk[cursor..<nlIndex]
                        let segmentLen = UInt64(segment.count)

                        if skippingOversizedLine {
                            consumedOffset += pendingByteCount + segmentLen + 1
                            pendingByteCount = 0
                            skippingOversizedLine = false
                        } else if pending.count + segment.count > safeMaxLineBytes {
                            pending.removeAll(keepingCapacity: false)
                            consumedOffset += pendingByteCount + segmentLen + 1
                            pendingByteCount = 0
                        } else {
                            let lineData: Data
                            if pending.isEmpty {
                                lineData = Data(segment)
                            } else {
                                pending.append(contentsOf: segment)
                                lineData = pending
                                pending = Data()
                            }
                            consumedOffset += pendingByteCount + segmentLen + 1
                            pendingByteCount = 0

                            if !lineData.isEmpty, let line = String(data: lineData, encoding: .utf8) {
                                onLine(line)
                            }
                        }
                        cursor = chunk.index(after: nlIndex)
                    } else {
                        let remainder = chunk[cursor...]
                        pendingByteCount += UInt64(remainder.count)
                        if !skippingOversizedLine {
                            if pending.count + remainder.count > safeMaxLineBytes {
                                pending.removeAll(keepingCapacity: false)
                                skippingOversizedLine = true
                            } else {
                                pending.append(contentsOf: remainder)
                            }
                        }
                        break
                    }
                }
            }

            if consumedOffset > offset {
                return consumedOffset
            }
            return didTruncate ? 0 : nil
        } catch {
            // File vanished or transiently unreadable; preserve any complete lines already emitted.
            if consumedOffset > offset {
                return consumedOffset
            }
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
