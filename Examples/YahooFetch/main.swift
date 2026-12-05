import Foundation
import AthenaCore
import AthenaData

/// Fetches daily bars and corporate actions from Yahoo Finance and writes the
/// bars to ./data/<SYMBOL>.csv, the layout the other examples read.
///
/// Opt-in: this calls Yahoo's unofficial v8 chart endpoint over the network,
/// so it is never run in CI. The endpoint is best-effort and may break or be
/// rate-limited without notice.
///
///     swift run YahooFetchExample            # SPY, 2015-01-01 to today
///     swift run YahooFetchExample AAPL 2020-01-01
@main
struct YahooFetch {
    static func main() async throws {
        let args = CommandLine.arguments.dropFirst()
        let symbol = Symbol(args.first ?? "SPY")

        let newYork = TimeZone(identifier: "America/New_York")!
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = newYork
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let start = formatter.date(from: args.dropFirst().first ?? "2015-01-01")!
        let end = Date()

        let yahoo = YahooDataSource(prices: .raw, interval: .daily, timeZone: newYork)
        let bars = try await yahoo.bars(for: symbol, from: start, to: end)
        let actions = try await yahoo.corporateActions(for: symbol, from: start, to: end)

        var csv = "Date,Open,High,Low,Close,Volume\n"
        for bar in bars {
            csv += "\(formatter.string(from: bar.timestamp)),\(bar.open),\(bar.high),"
            csv += "\(bar.low),\(bar.close),\(bar.volume)\n"
        }
        let dir = URL(fileURLWithPath: "./data", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appendingPathComponent("\(symbol.ticker).csv")
        try csv.write(to: out, atomically: true, encoding: .utf8)

        print("\(symbol): \(bars.count) daily bars written to \(out.path)")
        if let first = bars.first, let last = bars.last {
            print("  \(formatter.string(from: first.timestamp)) close \(first.close)")
            print("  \(formatter.string(from: last.timestamp)) close \(last.close)")
        }
        print("\(actions.count) corporate actions:")
        for event in actions {
            print("  \(formatter.string(from: event.exDate)) \(event.action)")
        }
    }
}
