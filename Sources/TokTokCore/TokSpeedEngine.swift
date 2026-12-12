import Foundation

/// Coordinates all scanners (Pi, Antigravity CLI, Command Code) and produces immutable snapshots for the UI.
public actor TokSpeedEngine {
    private let piScanner: PiScanner
    private let antigravityScanner: AntigravityScanner
    private let commandCodeScanner: CommandCodeScanner

    public init(
        piRoot: URL? = nil,
        antigravityRoot: URL? = nil,
        commandCodeRoot: URL? = nil
    ) {
        self.piScanner = PiScanner(rootURL: piRoot)
        self.antigravityScanner = AntigravityScanner(rootURL: antigravityRoot)
        self.commandCodeScanner = CommandCodeScanner(rootURL: commandCodeRoot)
    }

    public func tick(now: Date = Date()) async -> TokSpeedSnapshot {
        async let piResult = piScanner.scan(now: now)
        async let agyResult = antigravityScanner.scan(now: now)
        async let cmdResult = commandCodeScanner.scan(now: now)

        let (pi, agy, cmd) = await (piResult, agyResult, cmdResult)
        let allSamples = pi.samples + agy.samples + cmd.samples
        let nowMs = now.timeIntervalSince1970 * 1000.0
        let rows = RateAggregator.combine(samples: allSamples, nowMs: nowMs)
        let errors = [pi.error, agy.error, cmd.error].compactMap { $0 }

        return TokSpeedSnapshot(rows: rows, errors: errors, updatedAt: now)
    }
}
