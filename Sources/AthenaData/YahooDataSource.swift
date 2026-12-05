import Foundation
import AthenaCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Bars and corporate actions from Yahoo Finance's unofficial v8 chart
/// endpoint (`https://query1.finance.yahoo.com/v8/finance/chart/{symbol}`).
///
/// **Best-effort.** This is not an official or documented API. Yahoo may
/// change it, rate-limit it, or turn it off without notice. Errors are
/// thrown as `DataSourceError` and nothing is retried; the caller decides.
///
/// - Bars are stamped at the start of their trading date in `timeZone`
///   (America/New_York by default), like `CSVDataSource`, so bars from both
///   sources line up.
/// - Rows where any of open, high, low, close or volume is `null` (halts,
///   holidays) are skipped, not read as zero.
/// - Numbers are decoded from their JSON literal into `Decimal`, never
///   through `Double`.
/// - `prices: .raw` emits OHLC as Yahoo returns it. Yahoo's `close` is
///   already **split-adjusted** (not dividend-adjusted), so pairing `.raw`
///   bars with this source's split events applies each split twice.
///   `prices: .adjusted` scales OHLC by `adjclose / close` (the same rule as
///   `CSVDataSource(prices: .adjusted)`); run those bars with
///   `NoCorporateActions`.
/// - Dividend amounts are split-adjusted by Yahoo too.
public struct YahooDataSource: DataSource {
    /// Bar size, mapped to Yahoo's `interval` query parameter.
    public enum Interval: String, Sendable, Hashable {
        case daily = "1d"
        case weekly = "1wk"
        case monthly = "1mo"
    }

    /// Generic `User-Agent` sent with every request. It carries no personal
    /// or contact details.
    public static let userAgent = "Athena"

    public let prices: PriceBasis
    public let interval: Interval
    public let timeZone: TimeZone
    public let transport: any HTTPTransport

    public init(
        prices: PriceBasis = .raw,
        interval: Interval = .daily,
        timeZone: TimeZone = TimeZone(identifier: "America/New_York")!,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.prices = prices
        self.interval = interval
        self.timeZone = timeZone
        self.transport = transport
    }

    public func bars(for symbol: Symbol, from: Date, to: Date) async throws -> [Bar] {
        let result = try await fetch(symbol, from: from, to: to)
        guard let timestamps = result.timestamp else { return [] }
        let n = timestamps.count

        func column<T>(_ values: [T?]?, _ name: String) throws -> [T?] {
            guard let values, values.count == n else {
                throw DataSourceError.unexpectedPayload(
                    "\(name) has \(values.map { String($0.count) } ?? "no") values, expected \(n)"
                )
            }
            return values
        }
        guard let quote = result.indicators?.quote.first else {
            throw DataSourceError.unexpectedPayload("missing indicators.quote[0]")
        }
        let open = try column(quote.open, "quote.open")
        let high = try column(quote.high, "quote.high")
        let low = try column(quote.low, "quote.low")
        let close = try column(quote.close, "quote.close")
        let volume = try column(quote.volume, "quote.volume")
        var adjClose: [Decimal?]?
        if prices == .adjusted {
            adjClose = try column(result.indicators?.adjclose?.first?.adjclose, "adjclose")
        }

        let calendar = tradingCalendar
        var bars: [Bar] = []
        bars.reserveCapacity(n)
        for i in 0..<n {
            guard
                var o = open[i], var h = high[i], var l = low[i], var c = close[i],
                let v = volume[i]
            else { continue }
            let date = tradingDay(timestamps[i], calendar)
            guard date >= from, date <= to else { continue }
            if let adjClose {
                guard let a = adjClose[i] else { continue }
                guard let adjusted = adjustedOHLC(open: o, high: h, low: l, close: c, adjClose: a)
                else {
                    throw DataSourceError.unexpectedPayload(
                        "close is 0 at \(timestamps[i]); cannot adjust"
                    )
                }
                (o, h, l, c) = adjusted
            }
            bars.append(Bar(
                symbol: symbol, timestamp: date,
                open: o, high: h, low: l, close: c,
                volume: v, priceBasis: prices
            ))
        }
        return bars.sorted { $0.timestamp < $1.timestamp }
    }

    /// Dividend and split events from the same response (`events=div,splits`),
    /// stamped at the start of their ex-date in `timeZone`, filtered to
    /// `[from, to]` and sorted by date (dividends before splits on the same
    /// day). Wrap them in `InMemoryCorporateActionSource` to use them in a
    /// backtest with raw bars.
    public func corporateActions(
        for symbol: Symbol, from: Date, to: Date
    ) async throws -> [CorporateActionEvent] {
        let result = try await fetch(symbol, from: from, to: to)
        let calendar = tradingCalendar
        var events: [CorporateActionEvent] = []

        let dividends = (result.events?.dividends ?? [:]).values.sorted { $0.date < $1.date }
        if !dividends.isEmpty {
            guard let code = result.meta?.currency, let currency = Currency(rawValue: code) else {
                throw DataSourceError.unexpectedPayload(
                    "unsupported dividend currency \(result.meta?.currency ?? "nil")"
                )
            }
            for dividend in dividends {
                events.append(CorporateActionEvent(
                    symbol: symbol, exDate: tradingDay(dividend.date, calendar),
                    action: .cashDividend(perShare: Money(dividend.amount, currency))
                ))
            }
        }
        for split in (result.events?.splits ?? [:]).values.sorted(by: { $0.date < $1.date }) {
            guard split.denominator != 0 else {
                throw DataSourceError.unexpectedPayload("split at \(split.date) has denominator 0")
            }
            events.append(CorporateActionEvent(
                symbol: symbol, exDate: tradingDay(split.date, calendar),
                action: .split(ratio: split.numerator / split.denominator)
            ))
        }

        // Stable by construction: tie-break on the insertion index.
        return events.enumerated()
            .filter { $0.element.exDate >= from && $0.element.exDate <= to }
            .sorted { ($0.element.exDate, $0.offset) < ($1.element.exDate, $1.offset) }
            .map(\.element)
    }

    // MARK: - Request

    static let host = "query1.finance.yahoo.com"

    /// `period2` is one day past `to`: Yahoo stamps a daily bar at the market
    /// open, after midnight, so the bar dated `to` would otherwise be cut off.
    /// Results are filtered back to `[from, to]` after parsing.
    func requestURL(for symbol: Symbol, from: Date, to: Date) -> URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = Self.host
        components.path = "/v8/finance/chart/\(symbol)"
        components.queryItems = [
            URLQueryItem(name: "period1", value: String(Int(from.timeIntervalSince1970))),
            URLQueryItem(name: "period2", value: String(Int(to.timeIntervalSince1970) + 86_400)),
            URLQueryItem(name: "interval", value: interval.rawValue),
            URLQueryItem(name: "events", value: "div,splits"),
            URLQueryItem(name: "includeAdjustedClose", value: "true"),
        ]
        return components.url!
    }

    private func fetch(_ symbol: Symbol, from: Date, to: Date) async throws -> Payload.Result {
        let (data, response) = try await transport.get(
            requestURL(for: symbol, from: from, to: to),
            headers: ["User-Agent": Self.userAgent, "Accept": "application/json"]
        )
        let status = response.statusCode
        if status == 429 { throw DataSourceError.rateLimited }

        let decoded = Result { try JSONDecoder().decode(Payload.self, from: data) }
        let chartError = (try? decoded.get())?.chart.error
        if chartError?.code == "Not Found" { throw DataSourceError.symbolNotFound(symbol) }
        guard (200..<300).contains(status) else { throw DataSourceError.httpStatus(status) }

        let payload: Payload
        do {
            payload = try decoded.get()
        } catch {
            throw DataSourceError.unexpectedPayload("not a v8 chart response: \(error)")
        }
        if let chartError {
            throw DataSourceError.unexpectedPayload("chart.error \(chartError.code)")
        }
        guard let result = payload.chart.result?.first else {
            throw DataSourceError.unexpectedPayload("missing chart.result[0]")
        }
        return result
    }

    // MARK: - Dates

    private var tradingCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    /// UTC epoch seconds → start of that trading date in `timeZone`.
    private func tradingDay(_ epochSeconds: Int, _ calendar: Calendar) -> Date {
        calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(epochSeconds)))
    }

    // MARK: - Payload

    /// The parts of the v8 chart response Athena reads. `Decimal` fields are
    /// decoded from the JSON number literal, which keeps float noise out.
    struct Payload: Decodable {
        let chart: Chart

        struct Chart: Decodable {
            let result: [Result]?
            let error: ChartError?
        }

        struct ChartError: Decodable {
            let code: String
        }

        struct Result: Decodable {
            let meta: Meta?
            let timestamp: [Int]?
            let events: Events?
            let indicators: Indicators?
        }

        struct Meta: Decodable {
            let currency: String?
        }

        struct Events: Decodable {
            let dividends: [String: Dividend]?
            let splits: [String: Split]?
        }

        /// Events are keyed by bar start; `date` is the actual ex-date.
        struct Dividend: Decodable {
            let amount: Decimal
            let date: Int
        }

        struct Split: Decodable {
            let date: Int
            let numerator: Decimal
            let denominator: Decimal
        }

        struct Indicators: Decodable {
            let quote: [Quote]
            let adjclose: [AdjClose]?
        }

        struct Quote: Decodable {
            let open, high, low, close: [Decimal?]?
            let volume: [Int?]?
        }

        struct AdjClose: Decodable {
            let adjclose: [Decimal?]?
        }
    }
}
