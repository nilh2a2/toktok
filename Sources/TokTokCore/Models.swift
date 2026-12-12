import Foundation

public enum SpeedSource: String, Sendable, Equatable, Hashable {
    case pi
    case antigravity
    case commandCode
}

public struct TokenSample: Sendable, Equatable {
    /// Start timestamp in milliseconds since Unix epoch.
    public let startMs: Double
    /// Request duration in milliseconds.
    public let durationMs: Double
    /// Output token count.
    public let outputTokens: Double
    /// Model identifier or display name.
    public let model: String
    /// Source file path (for cache eviction when a file is rewritten).
    public let path: String
    /// Where this sample originated.
    public let source: SpeedSource

    public var endMs: Double {
        startMs + durationMs
    }

    public init(
        startMs: Double,
        durationMs: Double,
        outputTokens: Double,
        model: String,
        path: String,
        source: SpeedSource
    ) {
        self.startMs = startMs
        self.durationMs = durationMs
        self.outputTokens = outputTokens
        self.model = model
        self.path = path
        self.source = source
    }
}

public struct ModelRateRow: Sendable, Equatable, Identifiable {
    public var id: String { model }
    public let model: String
    /// Weighted tok/s over [1m, 5m, 15m]; nil when no finished sample fell into that window.
    public let rates: [Double?]
    /// Most recent sample end timestamp (ms) across all windows.
    public let lastEndMs: Double
    /// Total output tokens across the 15m window (for tooltips / detail).
    public let totalTokens15m: Int
    /// Request count across the 15m window.
    public let requestCount15m: Int

    public var rate1m: Double? { rates.indices.contains(0) ? rates[0] : nil }
    public var rate5m: Double? { rates.indices.contains(1) ? rates[1] : nil }
    public var rate15m: Double? { rates.indices.contains(2) ? rates[2] : nil }

    public init(
        model: String,
        rates: [Double?],
        lastEndMs: Double,
        totalTokens15m: Int = 0,
        requestCount15m: Int = 0
    ) {
        self.model = model
        self.rates = rates
        self.lastEndMs = lastEndMs
        self.totalTokens15m = totalTokens15m
        self.requestCount15m = requestCount15m
    }
}

public struct TokSpeedSnapshot: Sendable, Equatable {
    public let rows: [ModelRateRow]
    public let errors: [String]
    public let updatedAt: Date

    public init(rows: [ModelRateRow], errors: [String], updatedAt: Date = Date()) {
        self.rows = rows
        self.errors = errors
        self.updatedAt = updatedAt
    }

    public static let empty = TokSpeedSnapshot(rows: [], errors: [], updatedAt: .distantPast)
}

public enum TokSpeedFormatting {
    public static let windowsMs: [Double] = [60_000, 5 * 60_000, 15 * 60_000]
    public static let refreshIntervalSeconds: TimeInterval = 15
    public static let recentFileMinutes: TimeInterval = 20
    public static let retainMs: Double = 17 * 60_000
    public static let maxModelNameLength: Int = 128

    private static let trimEdgeCharacters = CharacterSet(charactersIn: " -_")
    private static let prefixReplacements: [(prefix: String, replacement: String)] = [
        ("claude-", ""),
        ("claude ", ""),
        ("deepseek-", "ds-"),
        ("deepseek ", "ds ")
    ]

    /// Format tok/s precision: >= 100 -> integer, >= 10 -> 1 decimal, > 0 -> 2 decimals, else "—".
    public static func formatRate(_ value: Double?) -> String {
        guard let n = value, n.isFinite, n > 0 else { return "—" }
        if n >= 100 { return String(format: "%.0f", n) }
        if n >= 10 { return String(format: "%.1f", n) }
        return String(format: "%.2f", n)
    }

    /// Format the rate (bottom) line for the two-line menu bar item.
    public static func formatMenuBarRate(_ value: Double?) -> String {
        "\(formatRate(value)) t/s"
    }

    /// Strips ANSI escape sequences, control characters, and bidirectional override characters
    /// so external strings are safe for UI labels and terminal output.
    public static func sanitizeDisplayText(_ raw: String, maxLength: Int? = nil) -> String {
        let pretrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pretrimmed.isEmpty else { return "" }

        // Only run ANSI CSI / OSC regexes when an ESC byte is actually present.
        let withoutAnsi: String
        if pretrimmed.contains("\u{1B}") {
            withoutAnsi = pretrimmed
                .replacing(/\u{1B}\[[0-9;?]*[ -\/]*[@-~]/, with: "")
                .replacing(/\u{1B}\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\)/, with: "")
        } else {
            withoutAnsi = pretrimmed
        }

        var cleaned = String()
        cleaned.reserveCapacity(min(withoutAnsi.count, maxLength ?? withoutAnsi.count))
        for scalar in withoutAnsi.unicodeScalars {
            let v = scalar.value
            // Skip ASCII/C1 control characters and Unicode BiDi override/isolate controls.
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) ||
               (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069)
            {
                continue
            }
            cleaned.unicodeScalars.append(scalar)
        }

        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        if let maxLength, trimmed.count > maxLength {
            return String(trimmed.prefix(maxLength))
        }
        return trimmed
    }

    /// Sanitizes and bounds a raw model identifier from logs or databases.
    public static func sanitizeModelName(_ raw: String) -> String {
        sanitizeDisplayText(raw, maxLength: maxModelNameLength)
    }

    /// Compact model label for the top line of the menu bar item.
    /// Removes parenthetical qualifiers like "(High)" / "(Thinking)", provider prefixes,
    /// and trailing date stamps, keeping it crisp and legible in ~12 chars.
    public static func shortModelName(_ raw: String) -> String {
        var name = sanitizeModelName(raw)
        guard !name.isEmpty else { return "tok/s" }

        // Strip provider prefix like "anthropic/claude-sonnet-4"
        if let slash = name.lastIndex(of: "/") {
            let suffix = name[name.index(after: slash)...]
            if !suffix.isEmpty {
                name = String(suffix)
            }
        }

        // Strip parenthetical suffixes like " (High)", " (Thinking)"
        name = name.replacing(/\s*\([^)]*\)/, with: "")

        // Strip trailing date/version stamps like -20250514, -2025-05-14, @20250514
        name = name.replacing(
            /(?i)[-@](?:20\d{2}-?\d{2}-?\d{2}|preview(?:-\d{2}-\d{2})?|latest|exp)$/,
            with: ""
        )

        name = name.trimmingCharacters(in: .whitespacesAndNewlines)

        // Trim redundant prefixes when still descriptive (e.g. "sonnet-4", "Opus 4.6", "ds-v4-flash")
        if name.count > 12 {
            let lowered = name.lowercased()
            for rule in prefixReplacements where lowered.hasPrefix(rule.prefix) {
                name = rule.replacement + name.dropFirst(rule.prefix.count)
                break
            }
        }

        // Clean up any leftover leading/trailing punctuation
        name = name.trimmingCharacters(in: trimEdgeCharacters)

        if name.isEmpty {
            return String(sanitizeModelName(raw).prefix(12))
        }

        // Cap overly long names neatly without looking broken
        if name.count > 13 {
            let words = name.split(separator: " ")
            if words.count >= 2 {
                let twoWords = "\(words[0]) \(words[1])"
                if twoWords.count <= 13 {
                    return twoWords
                }
            }
            return String(name.prefix(12)) + "…"
        }

        return name
    }
}

public enum RateAggregator {
    private struct Bucket {
        var out: Double = 0
        var dur: Double = 0
        var end: Double = 0
        var count: Int = 0

        mutating func add(_ sample: TokenSample, endMs: Double) {
            out += sample.outputTokens
            dur += sample.durationMs
            end = max(end, endMs)
            count += 1
        }
    }

    public static func combine(samples: [TokenSample], nowMs: Double) -> [ModelRateRow] {
        let windowCount = TokSpeedFormatting.windowsMs.count
        var perWindow: [[String: Bucket]] = Array(repeating: [:], count: windowCount)

        for sample in samples {
            let end = sample.endMs
            for (idx, windowMs) in TokSpeedFormatting.windowsMs.enumerated() where end >= nowMs - windowMs {
                perWindow[idx][sample.model, default: Bucket()].add(sample, endMs: end)
            }
        }

        var allModels = Set<String>()
        for windowMap in perWindow {
            allModels.formUnion(windowMap.keys)
        }

        var rows: [ModelRateRow] = []
        rows.reserveCapacity(allModels.count)

        for model in allModels {
            var rates: [Double?] = Array(repeating: nil, count: windowCount)
            var latestEnd: Double = 0
            for idx in 0..<windowCount {
                if let bucket = perWindow[idx][model] {
                    if bucket.dur > 0 {
                        let rate = (bucket.out / bucket.dur) * 1000.0
                        rates[idx] = rate.isFinite ? rate : nil
                    } else {
                        rates[idx] = 0
                    }
                    latestEnd = max(latestEnd, bucket.end)
                }
            }
            let bucket15m = perWindow.last?[model]
            rows.append(
                ModelRateRow(
                    model: model,
                    rates: rates,
                    lastEndMs: latestEnd,
                    totalTokens15m: clampToNonNegativeInt((bucket15m?.out ?? 0).rounded()),
                    requestCount15m: bucket15m?.count ?? 0
                )
            )
        }

        return rows.sorted { lhs, rhs in
            if lhs.lastEndMs != rhs.lastEndMs {
                return lhs.lastEndMs > rhs.lastEndMs
            }
            return lhs.totalTokens15m > rhs.totalTokens15m
        }
    }

    private static func clampToNonNegativeInt(_ value: Double) -> Int {
        guard value.isFinite, value > 0 else { return 0 }
        // Double(Int.max) rounds up to 2^63, which cannot be represented as Int;
        // compare against nextDown so Int(value) can never trap.
        let maxSafe = Double(Int.max).nextDown
        if value >= maxSafe {
            return Int.max
        }
        return Int(value)
    }
}
