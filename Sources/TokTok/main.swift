import AppKit
import Foundation
import TokTokCore

if CommandLine.arguments.contains("--once") {
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let engine = TokSpeedEngine()
        let snapshot = await engine.tick()
        let nameWidth = max(5, snapshot.rows.map { $0.model.count }.max() ?? 5)
        let header = "tok/s".padding(toLength: nameWidth, withPad: " ", startingAt: 0)
            + "1m".leftPad(8) + "5m".leftPad(8) + "15m".leftPad(8)
        print(header)
        for row in snapshot.rows {
            let r1 = TokSpeedFormatting.formatRate(row.rate1m)
            let r5 = TokSpeedFormatting.formatRate(row.rate5m)
            let r15 = TokSpeedFormatting.formatRate(row.rate15m)
            let name = row.model.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
            print("\(name)\(r1.leftPad(8))\(r5.leftPad(8))\(r15.leftPad(8))  [\(TokSpeedFormatting.shortModelName(row.model))]")
        }
        if snapshot.rows.isEmpty && snapshot.errors.isEmpty {
            print("waiting for data…")
        }
        for err in snapshot.errors {
            fputs("error: \(err)\n", stderr)
        }
        semaphore.signal()
    }
    semaphore.wait()
    exit(0)
}

private extension String {
    func leftPad(_ width: Int) -> String {
        count >= width ? self : String(repeating: " ", count: width - count) + self
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
