import AppKit
import Foundation
import TokTokCore

if CommandLine.arguments.contains("--once") {
    let semaphore = DispatchSemaphore(value: 0)
    Task.detached {
        let engine = TokSpeedEngine()
        let snapshot = await engine.tick()
        let sanitizedRows = snapshot.rows.map { row in
            (row: row, displayModel: TokSpeedFormatting.sanitizeDisplayText(row.model, maxLength: TokSpeedFormatting.maxModelNameLength))
        }
        let nameWidth = max(5, sanitizedRows.map { $0.displayModel.count }.max() ?? 5)
        let header = "tok/s".padding(toLength: nameWidth, withPad: " ", startingAt: 0)
            + "1m".leftPad(8) + "5m".leftPad(8) + "15m".leftPad(8)
        print(header)
        for item in sanitizedRows {
            let row = item.row
            let r1 = TokSpeedFormatting.formatRate(row.rate1m)
            let r5 = TokSpeedFormatting.formatRate(row.rate5m)
            let r15 = TokSpeedFormatting.formatRate(row.rate15m)
            let name = item.displayModel.padding(toLength: nameWidth, withPad: " ", startingAt: 0)
            print("\(name)\(r1.leftPad(8))\(r5.leftPad(8))\(r15.leftPad(8))  [\(TokSpeedFormatting.shortModelName(row.model))]")
        }
        if snapshot.rows.isEmpty && snapshot.errors.isEmpty {
            print("waiting for data…")
        }
        for err in snapshot.errors {
            let safeErr = TokSpeedFormatting.sanitizeDisplayText(err, maxLength: 512)
            fputs("error: \(safeErr)\n", stderr)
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
