import Foundation

/// Minimal protobuf wire reader tailored to Antigravity's `steps.metadata`
/// and `gen_metadata.data` blobs.
public enum ProtobufReader {
    public enum FieldValue: Equatable {
        case varint(UInt64)
        case bytes(Data, whole: Bool)
    }

    public struct Field: Equatable {
        public let number: Int
        public let value: FieldValue
    }

    public static func readVarint(_ data: Data, from start: Int) -> (value: UInt64, nextIndex: Int)? {
        var value: UInt64 = 0
        var shift: UInt64 = 0
        var idx = start
        let count = data.count
        while idx < count {
            let byte = data[data.startIndex + idx]
            idx += 1
            if shift < 64 {
                value |= UInt64(byte & 0x7f) << shift
            }
            if (byte & 0x80) == 0 {
                return (value, idx)
            }
            shift += 7
            if shift > 70 {
                return nil
            }
        }
        return nil
    }

    public static func fields(in data: Data) -> [Field] {
        var result: [Field] = []
        var idx = 0
        let count = data.count

        while idx < count {
            guard let key = readVarint(data, from: idx) else { break }
            let number = Int(key.value >> 3)
            let wire = Int(key.value & 0x7)
            idx = key.nextIndex

            switch wire {
            case 0:
                guard let val = readVarint(data, from: idx) else { return result }
                result.append(Field(number: number, value: .varint(val.value)))
                idx = val.nextIndex
            case 2:
                guard let len = readVarint(data, from: idx) else { return result }
                idx = len.nextIndex
                let length = Int(min(len.value, UInt64(Int.max)))
                let end = idx + length
                let clampedEnd = min(end, count)
                let slice: Data
                if idx <= clampedEnd {
                    let s = data.startIndex + idx
                    let e = data.startIndex + clampedEnd
                    slice = Data(data[s..<e])
                } else {
                    slice = Data()
                }
                result.append(Field(number: number, value: .bytes(slice, whole: end <= count)))
                idx = end
            case 5:
                idx += 4
            case 1:
                idx += 8
            default:
                return result
            }
        }

        return result
    }

    public static func submessage(_ data: Data, field number: Int) -> Data? {
        for field in fields(in: data) where field.number == number {
            if case let .bytes(bytes, _) = field.value {
                return bytes
            }
        }
        return nil
    }

    /// Reads the varint value for a specific field number.
    /// (Fixes the missing `n == number` bug from the original JS script.)
    public static func varintField(_ data: Data, field number: Int) -> Double {
        for field in fields(in: data) where field.number == number {
            if case let .varint(v) = field.value {
                return Double(v)
            }
        }
        return 0
    }

    /// Reads a UTF-8 text field only if it was completely written in `data`.
    public static func wholeText(_ data: Data, field number: Int) -> String {
        for field in fields(in: data) where field.number == number {
            if case let .bytes(bytes, whole) = field.value, whole,
               let text = String(data: bytes, encoding: .utf8)
            {
                return text
            }
        }
        return ""
    }

    /// Reads a `{seconds (1), nanos (2)}` protobuf Timestamp as milliseconds.
    public static func timestampMs(_ data: Data?) -> Double {
        guard let data else { return 0 }
        let seconds = varintField(data, field: 1)
        let nanos = varintField(data, field: 2)
        return seconds * 1000.0 + nanos / 1_000_000.0
    }

    /// Parses a planning step's `metadata` blob into `(startMs, durationMs, outputTokens)`.
    public static func parseStepSample(_ metadata: Data) -> (startMs: Double, durationMs: Double, outputTokens: Double)? {
        let started = timestampMs(submessage(metadata, field: 1))
        let ended = max(
            timestampMs(submessage(metadata, field: 8)),
            timestampMs(submessage(metadata, field: 7))
        )
        guard let usage = submessage(metadata, field: 9) else { return nil }
        let out = varintField(usage, field: 3)
        guard out > 0 else { return nil }
        let dur = ended - started
        guard dur > 0, started > 0 else { return nil }
        // Ignore requests that waited (human approval, rate limit, sleep) and would skew speed.
        if dur > 120_000 && (out / (dur / 1000.0)) < 5.0 {
            return nil
        }
        return (startMs: started, durationMs: dur, outputTokens: out)
    }

    /// Scans the tail bytes of a large `gen_metadata` blob for the last complete
    /// length-delimited text field matching `number` (for field numbers 16..2047).
    public static func tailText(_ data: Data, field number: Int) -> String {
        guard data.count >= 3 else { return "" }
        let key = number * 8 + 2
        let first = UInt8((key & 0x7f) | 0x80)
        let second = UInt8(key >> 7)

        for i in stride(from: data.count - 2, through: 0, by: -1) {
            if data[data.startIndex + i] != first || data[data.startIndex + i + 1] != second {
                continue
            }
            guard let length = readVarint(data, from: i + 2) else { continue }
            let start = length.nextIndex
            let len = Int(min(length.value, UInt64(Int.max)))
            guard len >= 2, len <= 64, start + len <= data.count else { continue }
            let slice = data[(data.startIndex + start)..<(data.startIndex + start + len)]
            guard let text = String(data: slice, encoding: .utf8) else { continue }
            if isPlausibleModelName(text) {
                return text
            }
        }
        return ""
    }

    private static func isPlausibleModelName(_ value: String) -> Bool {
        guard value.count >= 2, value.count <= 64 else { return false }
        var hasAsciiLetter = false
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let printable = (v >= 0x20 && v <= 0x7e) || (v >= 0x00a0 && v <= 0xffff)
            if !printable { return false }
            if (v >= 0x41 && v <= 0x5a) || (v >= 0x61 && v <= 0x7a) {
                hasAsciiLetter = true
            }
        }
        return hasAsciiLetter
    }

    /// Extracts the model name from head and tail slices of a `gen_metadata` record.
    public static func parseGenModel(head: Data, tail: Data) -> String {
        if let inner = submessage(head, field: 1) {
            let primary = wholeText(inner, field: 21)
            if !primary.isEmpty { return primary }
            let fallback = wholeText(inner, field: 19)
            if !fallback.isEmpty { return fallback }
        }
        let tailPrimary = tailText(tail, field: 21)
        if !tailPrimary.isEmpty { return tailPrimary }
        return tailText(tail, field: 19)
    }
}
