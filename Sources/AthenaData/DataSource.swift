import Foundation
import AthenaCore

public protocol DataSource: Sendable {
    func bars(for symbol: Symbol, from: Date, to: Date) async throws -> [Bar]
}

/// Parse a decimal string pinned to the US-POSIX locale so that values using
/// '.' as the decimal separator (standard CSV / Yahoo Finance format) are
/// interpreted correctly on any device locale.
///
/// `Decimal(string:)` without a locale uses the system locale's decimal
/// separator; on locales that use ',' (e.g. de_DE, fr_FR) it returns nil for
/// every standard OHLC field, turning every data row into a `malformedRow`
/// error.  Using `NSDecimalNumber(string:locale:)` with a fixed locale is the
/// canonical workaround on Apple platforms.
private let posixLocale: Locale = Locale(identifier: "en_US_POSIX")

private func parseCSVDecimal(_ string: String) -> Decimal? {
    let n = NSDecimalNumber(string: string, locale: posixLocale)
    guard n != NSDecimalNumber.notANumber else { return nil }
    return n.decimalValue
}

/// Back-adjusts one bar's OHLC by `f = adjClose / close`, giving
/// `open·f, high·f, low·f, adjClose`. Volume is not touched.
///
/// Shared by every source that offers `PriceBasis.adjusted`, so CSV and
/// vendor bars are adjusted by the same rule. Returns `nil` when `close` is
/// zero, because the factor is then undefined.
func adjustedOHLC(
    open: Decimal, high: Decimal, low: Decimal, close: Decimal, adjClose: Decimal
) -> (open: Decimal, high: Decimal, low: Decimal, close: Decimal)? {
    guard close != 0 else { return nil }
    let f = adjClose / close
    return (open * f, high * f, low * f, adjClose)
}

public enum DataSourceError: Error, Sendable, Equatable {
    case fileNotFound(URL)
    case malformedRow(Int)
    case unsupportedFormat(String)
    /// A column required by the requested `PriceBasis` is not in the header.
    case missingColumn(String)
    /// The server answered with a non-2xx HTTP status other than 429.
    case httpStatus(Int)
    /// The server answered HTTP 429 Too Many Requests. Nothing is retried;
    /// the caller decides whether and when to try again.
    case rateLimited
    /// The vendor does not know the symbol.
    case symbolNotFound(Symbol)
    /// The response does not have the expected shape (schema drift). The
    /// message says what was wrong and is meant for humans.
    case unexpectedPayload(String)
}

/// Reads daily bars from a CSV whose first row is a header.
///
/// Columns are looked up by name (case-insensitive, surrounding whitespace
/// ignored), so their order does not matter. Both common layouts work:
///   - `Date,Open,High,Low,Close,Volume`
///   - `Date,Open,High,Low,Close,Adj Close,Volume` (the Yahoo Finance export)
///
/// `prices` selects the `PriceBasis` of the emitted bars:
///   - `.raw` (default): OHLC as published; any `Adj Close` column is ignored.
///   - `.adjusted`: requires `Adj Close`. Each row is scaled by
///     `f = Adj Close / Close`, giving `Open·f, High·f, Low·f, Adj Close`;
///     volume is unchanged. Run adjusted bars with `NoCorporateActions`.
///
/// Timestamps are parsed in the supplied time zone (default:
/// America/New_York, US market close).
public struct CSVDataSource: DataSource {
    public let path: URL
    public let symbol: Symbol
    public let dateFormat: String
    public let timeZone: TimeZone
    public let prices: PriceBasis

    public init(
        path: URL,
        symbol: Symbol,
        dateFormat: String = "yyyy-MM-dd",
        timeZone: TimeZone = TimeZone(identifier: "America/New_York")!,
        prices: PriceBasis = .raw
    ) {
        self.path = path
        self.symbol = symbol
        self.dateFormat = dateFormat
        self.timeZone = timeZone
        self.prices = prices
    }

    /// Column indices resolved from the header row.
    private struct Columns {
        let date, open, high, low, close, volume: Int
        let adjClose: Int?

        init(header: String, prices: PriceBasis) throws {
            let names = Self.split(header).map { $0.lowercased() }
            func index(_ name: String) throws -> Int {
                guard let i = names.firstIndex(of: name.lowercased()) else {
                    throw DataSourceError.missingColumn(name)
                }
                return i
            }
            date = try index("Date")
            open = try index("Open")
            high = try index("High")
            low = try index("Low")
            close = try index("Close")
            volume = try index("Volume")
            adjClose = prices == .adjusted ? try index("Adj Close") : nil
        }

        var maxIndex: Int { [date, open, high, low, close, volume, adjClose ?? 0].max()! }

        static func split(_ line: String) -> [String] {
            line.split(separator: ",", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
        }
    }

    public func bars(for symbol: Symbol, from: Date, to: Date) async throws -> [Bar] {
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw DataSourceError.fileNotFound(path)
        }
        let text = try String(contentsOf: path, encoding: .utf8)
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
        guard lines.count > 1 else { return [] }

        let columns = try Columns(header: lines[0], prices: prices)

        let formatter = DateFormatter()
        formatter.dateFormat = dateFormat
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")

        var bars: [Bar] = []
        bars.reserveCapacity(lines.count)

        for (i, line) in lines.dropFirst().enumerated() {
            let row = i + 2  // +2 for header + 1-indexed
            let fields = Columns.split(line)
            guard fields.count > columns.maxIndex else {
                throw DataSourceError.malformedRow(row)
            }
            guard
                let date   = formatter.date(from: fields[columns.date]),
                var open   = parseCSVDecimal(fields[columns.open]),
                var high   = parseCSVDecimal(fields[columns.high]),
                var low    = parseCSVDecimal(fields[columns.low]),
                var close  = parseCSVDecimal(fields[columns.close]),
                let volume = Int(fields[columns.volume])
            else {
                throw DataSourceError.malformedRow(row)
            }
            if let adjIndex = columns.adjClose {
                guard
                    let adjClose = parseCSVDecimal(fields[adjIndex]),
                    let adjusted = adjustedOHLC(
                        open: open, high: high, low: low, close: close, adjClose: adjClose
                    )
                else {
                    throw DataSourceError.malformedRow(row)
                }
                (open, high, low, close) = adjusted
            }
            guard date >= from, date <= to else { continue }
            bars.append(Bar(
                symbol: symbol, timestamp: date,
                open: open, high: high, low: low, close: close,
                volume: volume, priceBasis: prices
            ))
        }
        return bars.sorted { $0.timestamp < $1.timestamp }
    }
}

// MARK: - Corporate actions CSV

/// Reads corporate actions from a CSV with header `Date,Symbol,Type,Value`.
///
/// `Type` is one of:
///   - `split` — `Value` is the new-shares-for-one ratio (e.g. `4` for a 4-for-1).
///   - `cashDividend` — `Value` is the per-share amount in the supplied
///     `dividendCurrency`.
///
/// Rows for symbols other than the requested symbol are ignored. Date matching
/// is exact (calendar-day), using the supplied `dateFormat` and `timeZone`.
public struct CSVCorporateActionSource: CorporateActionSource {
    public let path: URL
    public let dividendCurrency: Currency
    public let dateFormat: String
    public let timeZone: TimeZone

    public init(
        path: URL,
        dividendCurrency: Currency = .usd,
        dateFormat: String = "yyyy-MM-dd",
        timeZone: TimeZone = TimeZone(identifier: "America/New_York")!
    ) {
        self.path = path
        self.dividendCurrency = dividendCurrency
        self.dateFormat = dateFormat
        self.timeZone = timeZone
    }

    public func actions(for symbol: Symbol, on date: Date) async -> [CorporateActionEvent] {
        guard FileManager.default.fileExists(atPath: path.path) else { return [] }
        guard let text = try? String(contentsOf: path, encoding: .utf8) else { return [] }

        let formatter = DateFormatter()
        formatter.dateFormat = dateFormat
        formatter.timeZone = timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")

        let calendar: Calendar = {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = timeZone
            return c
        }()
        let targetDay = calendar.startOfDay(for: date)

        var events: [CorporateActionEvent] = []
        for line in text.split(whereSeparator: \.isNewline).dropFirst() {
            let fields = line.split(separator: ",").map {
                String($0).trimmingCharacters(in: .whitespaces)
            }
            guard fields.count >= 4 else { continue }
            guard
                let rowDate = formatter.date(from: fields[0]),
                Symbol(fields[1]) == symbol,
                let value = parseCSVDecimal(fields[3])
            else { continue }
            guard calendar.startOfDay(for: rowDate) == targetDay else { continue }

            switch fields[2] {
            case "split":
                events.append(CorporateActionEvent(
                    symbol: symbol, exDate: rowDate, action: .split(ratio: value)
                ))
            case "cashDividend":
                events.append(CorporateActionEvent(
                    symbol: symbol, exDate: rowDate,
                    action: .cashDividend(perShare: Money(value, dividendCurrency))
                ))
            default:
                continue  // unknown type — skip silently for forward compatibility
            }
        }
        return events
    }
}
