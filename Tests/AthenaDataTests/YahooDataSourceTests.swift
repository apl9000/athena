import XCTest
import AthenaCore
import AthenaBrokers
import AthenaBacktest
@testable import AthenaData
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// `YahooDataSource` against recorded v8 chart fixtures (apl9000/hq#852).
///
/// The fixtures in `Fixtures/yahoo/` were recorded once from
/// `query1.finance.yahoo.com` (AAPL, August–September 2020, covering the
/// 2020-08-07 dividend and the 2020-08-31 4:1 split) and trimmed to the
/// fields Athena reads. No test here touches the network except
/// `testLiveSmokeSPY`, which runs only when `ATHENA_LIVE_TESTS=1`.
final class YahooDataSourceTests: XCTestCase {

    // MARK: - Mock transport

    /// Returns a canned response and records every request it receives.
    private final class MockTransport: HTTPTransport, @unchecked Sendable {
        struct Request { let url: URL; let headers: [String: String] }

        private let lock = NSLock()
        private var _requests: [Request] = []
        private let status: Int
        private let body: Data
        private let error: (any Error)?

        init(status: Int = 200, body: Data, error: (any Error)? = nil) {
            self.status = status
            self.body = body
            self.error = error
        }

        var requests: [Request] {
            lock.lock(); defer { lock.unlock() }
            return _requests
        }

        private func record(_ request: Request) {
            lock.lock(); defer { lock.unlock() }
            _requests.append(request)
        }

        func get(_ url: URL, headers: [String: String]) async throws -> (Data, HTTPURLResponse) {
            record(Request(url: url, headers: headers))
            if let error { throw error }
            let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil
            )!
            return (body, response)
        }
    }

    private struct TransportFailure: Error, Equatable {}

    // MARK: - Helpers

    private static let newYork = TimeZone(identifier: "America/New_York")!
    private static let utc = TimeZone(identifier: "UTC")!
    private let aapl = Symbol("AAPL")

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: name, withExtension: "json", subdirectory: "Fixtures/yahoo"
        ))
        return try Data(contentsOf: url)
    }

    /// Midnight on `y-m-d` in `tz`.
    private func day(_ y: Int, _ m: Int, _ d: Int, in tz: TimeZone = newYork) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = tz
        return c.date(from: DateComponents(year: y, month: m, day: d))!
    }

    private func dec(_ s: String) -> Decimal { Decimal(string: s)! }

    private func pinned20(_ value: Decimal) -> String {
        var value = value
        var result = Decimal()
        NSDecimalRound(&result, &value, 20, .plain)
        return "\(result)"
    }

    private func source(
        _ transport: MockTransport,
        prices: PriceBasis = .raw,
        interval: YahooDataSource.Interval = .daily,
        timeZone: TimeZone = newYork,
        now: Date = pinnedNow
    ) -> YahooDataSource {
        YahooDataSource(
            prices: prices, interval: interval, timeZone: timeZone, transport: transport,
            now: { now }
        )
    }

    /// The clock every test source reads, so request URLs stay deterministic.
    private static let pinnedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private var augFrom: Date { day(2020, 8, 3) }
    private var sepTo: Date { day(2020, 9, 4) }

    private func queryItems(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    /// Minimal one-result chart payload. `rows` are
    /// `(timestamp, open, high, low, close, volume, adjclose)` JSON literals.
    private func chart(
        _ rows: [(Int, String, String, String, String, String, String)],
        adjclose: Bool = true,
        events: String = "{}",
        currency: String = "\"USD\""
    ) -> Data {
        func col(_ f: ((Int, String, String, String, String, String, String)) -> String) -> String {
            "[" + rows.map(f).joined(separator: ",") + "]"
        }
        let adj = adjclose ? ",\"adjclose\":[{\"adjclose\":\(col { $0.6 })}]" : ""
        let json = """
        {"chart":{"result":[{"meta":{"currency":\(currency)},\
        "timestamp":\(col { String($0.0) }),"events":\(events),\
        "indicators":{"quote":[{"open":\(col { $0.1 }),"high":\(col { $0.2 }),\
        "low":\(col { $0.3 }),"close":\(col { $0.4 }),"volume":\(col { $0.5 })}]\(adj)}}],\
        "error":null}}
        """
        return Data(json.utf8)
    }

    private func assertThrows(
        _ expected: DataSourceError,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as DataSourceError {
            switch (error, expected) {
            case (.unexpectedPayload, .unexpectedPayload):
                break  // message text is diagnostic only
            default:
                XCTAssertEqual(error, expected, file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }

    // MARK: - Request

    func testDailyRequestURLQueryAndHeaders() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        _ = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)

        XCTAssertEqual(transport.requests.count, 1)
        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url.scheme, "https")
        XCTAssertEqual(request.url.host, "query1.finance.yahoo.com")
        XCTAssertEqual(request.url.path, "/v8/finance/chart/AAPL")
        XCTAssertEqual(queryItems(request.url), [
            "period1": String(Int(augFrom.timeIntervalSince1970)),
            // One day past `now`, not `to`: splits after `to` still change
            // Yahoo's bars inside the window, so they must be in the response.
            "period2": String(1_800_000_000 + 86_400),
            "interval": "1d",
            "events": "div,splits",
            "includeAdjustedClose": "true",
        ])

        let userAgent = try XCTUnwrap(request.headers["User-Agent"])
        XCTAssertTrue(userAgent.hasPrefix("Athena"), userAgent)
        XCTAssertEqual(userAgent, YahooDataSource.userAgent)
        for value in request.headers.values {
            XCTAssertFalse(value.contains("@"), "no contact details in headers: \(value)")
        }
    }

    func testSymbolWithExchangeSuffixIsPercentEncodedInPath() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        _ = try await source(transport).bars(
            for: Symbol("^gspc"), from: augFrom, to: sepTo
        )
        let url = try XCTUnwrap(transport.requests.first?.url)
        XCTAssertTrue(url.absoluteString.contains("/v8/finance/chart/%5EGSPC?"), url.absoluteString)

        _ = try await source(transport).bars(
            for: Symbol("shop", exchange: "TO"), from: augFrom, to: sepTo
        )
        XCTAssertEqual(transport.requests.last?.url.path, "/v8/finance/chart/SHOP.TO")
    }

    func testWeeklyAndMonthlyIntervalMapping() async throws {
        let weekly = MockTransport(body: try fixture("aapl-1wk"))
        let weeks = try await source(weekly, interval: .weekly)
            .bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(queryItems(try XCTUnwrap(weekly.requests.first?.url))["interval"], "1wk")
        XCTAssertEqual(weeks.map(\.timestamp), [
            day(2020, 8, 3), day(2020, 8, 10), day(2020, 8, 17),
            day(2020, 8, 24), day(2020, 8, 31),
        ])
        // Weeks before the 2020-08-31 split are un-adjusted (x4); the week
        // that starts on the ex-date is already post-split.
        XCTAssertEqual(weeks.first?.close, dec("111.11250305175781") * 4)
        XCTAssertEqual(weeks.first?.volume, 1_003_474_000 / 4)
        XCTAssertEqual(weeks.last?.close, dec("120.95999908447266"))

        // August 2020 straddles the split, so the raw window stops at July.
        let monthly = MockTransport(body: try fixture("aapl-1mo"))
        let months = try await source(monthly, interval: .monthly)
            .bars(for: aapl, from: day(2020, 7, 1), to: day(2020, 7, 31))
        XCTAssertEqual(queryItems(try XCTUnwrap(monthly.requests.first?.url))["interval"], "1mo")
        XCTAssertEqual(months.map(\.timestamp), [day(2020, 7, 1)])
        XCTAssertEqual(months.map(\.close), [dec("106.26000213623047") * 4])

        XCTAssertEqual(YahooDataSource.Interval.daily.rawValue, "1d")
    }

    // MARK: - Pricing

    func testRawBarsAreAsTraded() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let bars = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)

        XCTAssertEqual(bars.count, 25)
        XCTAssertEqual(bars.map(\.timestamp), bars.map(\.timestamp).sorted())
        XCTAssertTrue(bars.allSatisfy { $0.priceBasis == .raw && $0.symbol == aapl })

        // Before the 2020-08-31 4:1 split Yahoo's bars are divided by 4 and
        // its volume multiplied by 4; `.raw` undoes both.
        let first = try XCTUnwrap(bars.first)
        XCTAssertEqual(first.timestamp, augFrom)
        XCTAssertEqual(first.open, dec("108.19999694824219") * 4)
        XCTAssertEqual(first.high, dec("111.63749694824219") * 4)
        XCTAssertEqual(first.low, dec("107.89250183105469") * 4)
        XCTAssertEqual(first.close, dec("108.9375") * 4)
        XCTAssertLessThanOrEqual(abs(first.close - dec("435.75")), dec("0.05"))
        XCTAssertEqual(first.volume, 308_151_200 / 4)

        // 2020-08-10: low is the JSON literal `110.0`.
        let aug10 = try XCTUnwrap(bars.first { $0.timestamp == day(2020, 8, 10) })
        XCTAssertEqual(aug10.low, 440)

        // The last pre-split bar is scaled; the bar on the ex-date is not.
        let aug28 = try XCTUnwrap(bars.first { $0.timestamp == day(2020, 8, 28) })
        XCTAssertEqual(aug28.close, dec("124.80750274658203") * 4)
        let aug31 = try XCTUnwrap(bars.first { $0.timestamp == day(2020, 8, 31) })
        XCTAssertEqual(aug31.close, dec("129.0399932861328"))

        XCTAssertEqual(bars.last?.timestamp, sepTo)
        XCTAssertEqual(bars.last?.close, dec("120.95999908447266"))
    }

    func testRawBarsApplySplitsAfterTo() async throws {
        // The window ends 2020-08-21; the split on 2020-08-31 is past `to`
        // but Yahoo's bars inside the window are still divided by 4.
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let bars = try await source(transport).bars(for: aapl, from: augFrom, to: day(2020, 8, 21))
        XCTAssertEqual(bars.last?.timestamp, day(2020, 8, 21))
        XCTAssertEqual(bars.last?.close, dec("124.37000274658203") * 4)
        XCTAssertEqual(bars.first?.close, dec("108.9375") * 4)
    }

    func testRawSplitFactorsCompoundAndReverse() async throws {
        let t0 = 1_596_461_400  // 2020-08-03 09:30 New York
        let d = 86_400
        // 2:1 on day 2, 3:2 on day 4 (in reverse key order to prove sorting).
        let events = """
        {"splits":{"b":{"date":\(t0 + 4 * d),"numerator":3,"denominator":2},\
        "a":{"date":\(t0 + 2 * d),"numerator":2,"denominator":1}}}
        """
        let transport = MockTransport(body: chart([
            (t0,         "10", "12", "9", "11", "6", "1"),
            (t0 + 2 * d, "10", "12", "9", "11", "6", "1"),
            (t0 + 3 * d, "10", "12", "9", "11", "5", "1"),
            (t0 + 4 * d, "10", "12", "9", "11", "6", "1"),
        ], events: events))
        let bars = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(bars.map(\.open), [30, 15, 15, 10])
        XCTAssertEqual(bars.map(\.high), [36, 18, 18, 12])
        XCTAssertEqual(bars.map(\.low), [27, dec("13.5"), dec("13.5"), 9])
        XCTAssertEqual(bars.map(\.close), [33, dec("16.5"), dec("16.5"), 11])
        // 6/3 = 2, 6/1.5 = 4, 5/1.5 = 3.33 -> 3, 6/1 = 6.
        XCTAssertEqual(bars.map(\.volume), [2, 4, 3, 6])

        // A 1:10 reverse split scales earlier prices down and volume up.
        let reverse = MockTransport(body: chart([
            (t0,     "10", "12", "9", "11", "7", "1"),
            (t0 + d, "100", "120", "90", "110", "1", "1"),
        ], events: #"{"splits":{"a":{"date":\#(t0 + d),"numerator":1,"denominator":10}}}"#))
        let reversed = try await source(reverse).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(reversed.map(\.close), [dec("1.1"), 110])
        XCTAssertEqual(reversed.map(\.volume), [70, 1])

        // Volume rounds to the nearest share: 5 / 2 = 2.5 -> 3.
        let half = MockTransport(body: chart([
            (t0, "1", "1", "1", "1", "5", "1"),
        ], events: #"{"splits":{"a":{"date":\#(t0 + d),"numerator":2,"denominator":1}}}"#))
        let halves = try await source(half).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(halves.map(\.volume), [3])
    }

    func testRawWeeklyOrMonthlyBarStraddlingASplitThrows() async throws {
        // AAPL's 2020-08-31 split falls inside the August monthly bar.
        let monthly = MockTransport(body: try fixture("aapl-1mo"))
        await assertThrows(.unsupportedFormat(
            "split on 2020-08-31 falls inside a monthly bar; use .daily or prices: .adjusted"
        )) {
            _ = try await self.source(monthly, interval: .monthly)
                .bars(for: self.aapl, from: self.day(2020, 7, 1), to: self.day(2020, 9, 30))
        }

        // A split on a Wednesday inside a weekly bar.
        let monday = 1_596_461_400  // 2020-08-03
        let d = 86_400
        let midWeek = #"{"splits":{"a":{"date":\#(monday + 2 * d),"numerator":2,"denominator":1}}}"#
        let weekly = MockTransport(body: chart([
            (monday,         "1", "1", "1", "1", "1", "1"),
            (monday + 7 * d, "1", "1", "1", "1", "1", "1"),
        ], events: midWeek))
        await assertThrows(.unsupportedFormat(
            "split on 2020-08-05 falls inside a weekly bar; use .daily or prices: .adjusted"
        )) {
            _ = try await self.source(weekly, interval: .weekly)
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }

        // The last bar in the response runs up to now, so a later split
        // inside it straddles it too.
        let lastWeek = MockTransport(body: chart([
            (monday, "1", "1", "1", "1", "1", "1"),
        ], events: midWeek))
        await assertThrows(.unsupportedFormat(
            "split on 2020-08-05 falls inside a weekly bar; use .daily or prices: .adjusted"
        )) {
            _ = try await self.source(lastWeek, interval: .weekly)
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }

        // Adjusted weekly and monthly bars, and daily raw bars, never throw.
        let adjusted = try await source(monthly, prices: .adjusted, interval: .monthly)
            .bars(for: aapl, from: day(2020, 7, 1), to: day(2020, 9, 30))
        XCTAssertEqual(adjusted.count, 3)
        let adjustedWeeks = try await source(weekly, prices: .adjusted, interval: .weekly)
            .bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(adjustedWeeks.count, 2)
        let daily = try await source(weekly).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(daily.map(\.close), [2, 1])
    }

    func testAdjustedOutputIsPinned() async throws {
        // Recorded from the pre-hq#932 implementation: un-adjusting `.raw`
        // bars must not move `.adjusted` output by a single digit.
        // Rows are `epoch open high low close volume`.
        let pinned: [(String, YahooDataSource.Interval, [String])] = [
            ("aapl-1d", .daily, Self.pinnedAdjustedDaily),
            ("aapl-1wk", .weekly, Self.pinnedAdjustedWeekly),
            ("aapl-1mo", .monthly, Self.pinnedAdjustedMonthly),
        ]
        for (name, interval, expected) in pinned {
            let bars = try await source(
                MockTransport(body: try fixture(name)), prices: .adjusted, interval: interval
            ).bars(
                for: aapl,
                from: Date(timeIntervalSince1970: 0), to: Date(timeIntervalSince1970: 2_000_000_000)
            )
            // Decimal division and multiplication differ in the last of 38
            // digits across Foundation builds, so pin 20 decimal places.
            let rows = bars.map {
                "\(Int($0.timestamp.timeIntervalSince1970)) \(pinned20($0.open)) \(pinned20($0.high)) \(pinned20($0.low)) \(pinned20($0.close)) \($0.volume)"
            }
            let expectedRows = expected.map { row -> String in
                let f = row.split(separator: " ").map(String.init)
                return ([f[0]] + f[1...4].map { pinned20(dec($0)) } + [f[5]]).joined(separator: " ")
            }
            XCTAssertEqual(rows, expectedRows, name)
        }
    }

    func testAdjustedBarsScaleOHLCByAdjCloseOverClose() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let bars = try await source(transport, prices: .adjusted)
            .bars(for: aapl, from: augFrom, to: sepTo)

        XCTAssertEqual(bars.count, 25)
        XCTAssertTrue(bars.allSatisfy { $0.priceBasis == .adjusted })

        let first = try XCTUnwrap(bars.first)
        let f = dec("105.305419921875") / dec("108.9375")
        XCTAssertEqual(first.close, dec("105.305419921875"))
        XCTAssertEqual(first.open, dec("108.19999694824219") * f)
        XCTAssertEqual(first.high, dec("111.63749694824219") * f)
        XCTAssertEqual(first.low, dec("107.89250183105469") * f)
        XCTAssertEqual(first.volume, 308_151_200, "volume is not adjusted")
    }

    func testNumbersAreParsedFromTheirDecimalLiteralNotDouble() async throws {
        // 0.1 and 0.3 have no exact binary representation; via Double they
        // would pick up noise such as 0.1000000000000000055.
        let transport = MockTransport(body: chart([
            (1_596_461_400, "0.1", "0.3", "0.1", "0.3", "100", "0.1"),
        ]))
        let bar = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo).first
        XCTAssertEqual(bar?.open, dec("0.1"))
        XCTAssertEqual(bar?.close, dec("0.3"))
    }

    func testRowsWithAnyNullFieldAreSkipped() async throws {
        let t0 = 1_596_461_400  // 2020-08-03 09:30 New York
        let d = 86_400
        let transport = MockTransport(body: chart([
            (t0,         "10", "11", "9", "10", "100", "10"),
            (t0 + d,     "null", "11", "9", "10", "100", "10"),
            (t0 + 2 * d, "10", "null", "9", "10", "100", "10"),
            (t0 + 3 * d, "10", "11", "null", "10", "100", "10"),
            (t0 + 4 * d, "10", "11", "9", "null", "100", "10"),
            (t0 + 5 * d, "10", "11", "9", "10", "null", "10"),
            (t0 + 6 * d, "10", "11", "9", "10", "0", "null"),
            (t0 + 7 * d, "12", "13", "11", "12", "200", "6"),
        ]))
        let raw = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(raw.map(\.timestamp), [day(2020, 8, 3), day(2020, 8, 9), day(2020, 8, 10)])
        XCTAssertEqual(raw[1].volume, 0, "zero volume is kept; only null is skipped")

        // In adjusted mode a null adjclose also skips the row.
        let adjusted = try await source(transport, prices: .adjusted)
            .bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(adjusted.map(\.timestamp), [day(2020, 8, 3), day(2020, 8, 10)])
        XCTAssertEqual(adjusted.last?.close, 6)
        XCTAssertEqual(adjusted.last?.open, 6)
    }

    // MARK: - Dates

    func testTimestampsNormalizeToTradingDateInTimeZone() async throws {
        // 2020-08-04 02:00 UTC is 2020-08-03 22:00 in New York.
        let lateEvening = 1_596_506_400
        let transport = MockTransport(body: chart([
            (lateEvening, "1", "1", "1", "1", "1", "1"),
        ]))

        let ny = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(ny.map(\.timestamp), [day(2020, 8, 3)])

        let utc = try await source(transport, timeZone: Self.utc).bars(
            for: aapl, from: day(2020, 8, 1, in: Self.utc), to: day(2020, 8, 31, in: Self.utc)
        )
        XCTAssertEqual(utc.map(\.timestamp), [day(2020, 8, 4, in: Self.utc)])
    }

    func testBarsAlignWithCSVDataSourceDates() async throws {
        let csv = try writeTempCSV("Date,Open,High,Low,Close,Volume\n2020-08-03,1,1,1,1,1\n")
        let csvBar = try await CSVDataSource(path: csv, symbol: aapl)
            .bars(for: aapl, from: augFrom, to: sepTo).first
        let yahooBar = try await source(MockTransport(body: try fixture("aapl-1d")))
            .bars(for: aapl, from: augFrom, to: sepTo).first
        XCTAssertEqual(yahooBar?.timestamp, csvBar?.timestamp)
    }

    func testBarsAreFilteredToInclusiveWindowAndSorted() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let bars = try await source(transport)
            .bars(for: aapl, from: day(2020, 8, 10), to: day(2020, 8, 14))
        XCTAssertEqual(bars.map(\.timestamp), (10...14).map { day(2020, 8, $0) })

        let unsorted = MockTransport(body: chart([
            (1_596_634_200, "3", "3", "3", "3", "3", "3"),
            (1_596_461_400, "1", "1", "1", "1", "1", "1"),
        ]))
        let sorted = try await source(unsorted).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(sorted.map(\.close), [1, 3])
    }

    func testResultWithoutTimestampsYieldsNoBars() async throws {
        let json = #"{"chart":{"result":[{"meta":{"currency":"USD"},"indicators":{"quote":[{}],"adjclose":[{}]}}],"error":null}}"#
        let bars = try await source(MockTransport(body: Data(json.utf8)))
            .bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(bars, [])
    }

    // MARK: - Corporate actions

    func testCorporateActionsParseDividendAndSplit() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let events = try await source(transport)
            .corporateActions(for: aapl, from: augFrom, to: sepTo)

        XCTAssertEqual(events, [
            CorporateActionEvent(
                symbol: aapl, exDate: day(2020, 8, 7),
                // Yahoo reports 0.205, divided by the later 4:1 split;
                // AAPL actually paid 0.82.
                action: .cashDividend(perShare: Money(dec("0.82"), .usd))
            ),
            CorporateActionEvent(symbol: aapl, exDate: day(2020, 8, 31), action: .split(ratio: 4)),
        ])
        XCTAssertEqual(queryItems(try XCTUnwrap(transport.requests.first?.url))["events"], "div,splits")
    }

    func testCorporateActionsUseEventDateNotDictionaryKey() async throws {
        // Weekly responses key events by the bar's start, not the ex-date.
        let transport = MockTransport(body: try fixture("aapl-1wk"))
        let events = try await source(transport, interval: .weekly)
            .corporateActions(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(events.map(\.exDate), [day(2020, 8, 7), day(2020, 8, 31)])
    }

    func testCorporateActionsAreFilteredAndSorted() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let onlySplit = try await source(transport)
            .corporateActions(for: aapl, from: day(2020, 8, 8), to: day(2020, 8, 31))
        XCTAssertEqual(onlySplit.map(\.action), [.split(ratio: 4)])

        let none = try await source(transport)
            .corporateActions(for: aapl, from: augFrom, to: day(2020, 8, 6))
        XCTAssertEqual(none, [])

        // Same-day dividend and split: dividends first, then splits; each kind by date.
        let t = 1_596_807_000
        let events = """
        {"splits":{"b":{"date":\(t),"numerator":3,"denominator":2},\
        "a":{"date":\(t - 86_400),"numerator":1,"denominator":10}},\
        "dividends":{"z":{"amount":0.5,"date":\(t)},"y":{"amount":0.25,"date":\(t - 2 * 86_400)}}}
        """
        let mixed = try await source(MockTransport(body: chart([], events: events)))
            .corporateActions(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(mixed.map(\.action), [
            // Un-adjusted by both later splits (0.1 x 1.5); the same-day
            // split does not touch the 0.5 dividend.
            .cashDividend(perShare: Money(dec("0.0375"), .usd)),
            .split(ratio: dec("0.1")),
            .cashDividend(perShare: Money(dec("0.5"), .usd)),
            .split(ratio: dec("1.5")),
        ])
    }

    func testCorporateActionsApplySplitsAfterTo() async throws {
        // The window ends before the split, but the dividend is still as paid.
        let events = try await source(MockTransport(body: try fixture("aapl-1d")))
            .corporateActions(for: aapl, from: augFrom, to: day(2020, 8, 21))
        XCTAssertEqual(events.map(\.action), [.cashDividend(perShare: Money(dec("0.82"), .usd))])
    }

    func testRawBarsWithYahooCorporateActionsDoNotDoubleCountTheSplit() async throws {
        let yahoo = source(MockTransport(body: try fixture("aapl-1d")))
        let bars = try await yahoo.bars(for: aapl, from: augFrom, to: sepTo)
        let events = try await yahoo.corporateActions(for: aapl, from: augFrom, to: sepTo)

        /// Buys 100 shares on the first bar (2020-08-03) and holds.
        struct BuyOnce: Strategy {
            actor Flag { var done = false; func set() { done = true } }
            let symbol: Symbol
            let bought = Flag()
            func onBar(_ bar: Bar, context: StrategyContext) async throws {
                guard await !bought.done else { return }
                _ = try await context.buy(symbol, quantity: 100)
                await bought.set()
            }
        }
        let config = BacktestConfig(
            startDate: augFrom, endDate: sepTo, initialCash: .usd(100_000),
            commission: FreeCommission(currency: .usd), slippage: NoSlippage(),
            corporateActions: InMemoryCorporateActionSource(events)
        )
        let result = try await BacktestEngine(
            config: config, strategy: BuyOnce(symbol: aapl), bars: bars
        ).run()

        XCTAssertEqual(result.snapshots.last?.positions[aapl], 400)

        // Across the ex-date, equity may move by at most that day's price
        // move. Yahoo's own split-adjusted closes are continuous, so they
        // give the day's move independently of the bars under test:
        // 124.8075 -> 129.04, about +3.4%. Double-counting gives about +38%.
        let before = try XCTUnwrap(result.snapshots.first { $0.timestamp == day(2020, 8, 28) })
        let after = try XCTUnwrap(result.snapshots.first { $0.timestamp == day(2020, 8, 31) })
        let priceMove = abs(dec("129.0399932861328") / dec("124.80750274658203") - 1)
        let equityMove = abs(after.totalValue.amount / before.totalValue.amount - 1)
        XCTAssertLessThanOrEqual(equityMove, priceMove, "equity moved \(equityMove) on the ex-date")
    }

    func testCorporateActionsWithoutEventsAreEmpty() async throws {
        let transport = MockTransport(body: chart([(1_596_461_400, "1", "1", "1", "1", "1", "1")]))
        let events = try await source(transport).corporateActions(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(events, [])
    }

    func testCorporateActionsWrapIntoInMemorySource() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let events = try await source(transport)
            .corporateActions(for: aapl, from: augFrom, to: sepTo)
        let actions: any CorporateActionSource = InMemoryCorporateActionSource(events)

        // Any time on the ex-date matches; other days and symbols do not.
        let splitDay = day(2020, 8, 31).addingTimeInterval(16 * 3600)
        let onSplit = await actions.actions(for: aapl, on: splitDay)
        XCTAssertEqual(onSplit.map(\.action), [.split(ratio: 4)])
        let otherDay = await actions.actions(for: aapl, on: day(2020, 8, 30))
        XCTAssertEqual(otherDay, [])
        let otherSymbol = await actions.actions(for: Symbol("MSFT"), on: splitDay)
        XCTAssertEqual(otherSymbol, [])
    }

    // MARK: - Errors

    func testSymbolNotFound() async throws {
        let transport = MockTransport(status: 404, body: try fixture("not-found"))
        let missing = Symbol("ZZZZNOTREAL")
        await assertThrows(.symbolNotFound(missing)) {
            _ = try await self.source(transport).bars(for: missing, from: self.augFrom, to: self.sepTo)
        }
        await assertThrows(.symbolNotFound(missing)) {
            _ = try await self.source(transport)
                .corporateActions(for: missing, from: self.augFrom, to: self.sepTo)
        }
    }

    func testRateLimited() async throws {
        let transport = MockTransport(status: 429, body: Data("Too Many Requests".utf8))
        await assertThrows(.rateLimited) {
            _ = try await self.source(transport).bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
        XCTAssertEqual(transport.requests.count, 1, "no silent retries")
    }

    func testHTTPStatus() async throws {
        let transport = MockTransport(status: 500, body: Data("<html>oops</html>".utf8))
        await assertThrows(.httpStatus(500)) {
            _ = try await self.source(transport).bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
        XCTAssertEqual(transport.requests.count, 1, "no silent retries")

        // A chart error other than "Not Found" on a non-2xx status.
        let badRequest = #"{"chart":{"result":null,"error":{"code":"Bad Request","description":"x"}}}"#
        await assertThrows(.httpStatus(400)) {
            _ = try await self.source(MockTransport(status: 400, body: Data(badRequest.utf8)))
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
    }

    func testTransportErrorsPropagate() async throws {
        let transport = MockTransport(body: Data(), error: TransportFailure())
        do {
            _ = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)
            XCTFail("Expected TransportFailure")
        } catch {
            XCTAssertEqual(error as? TransportFailure, TransportFailure())
        }
    }

    func testMalformedJSON() async throws {
        let transport = MockTransport(body: Data("{\"chart\": [".utf8))
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(transport).bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
    }

    func testMismatchedArrayLengths() async throws {
        let json = """
        {"chart":{"result":[{"timestamp":[1596461400,1596547800],"indicators":{"quote":[\
        {"open":[1,2],"high":[1,2],"low":[1,2],"close":[1],"volume":[1,2]}],\
        "adjclose":[{"adjclose":[1,2]}]}}],"error":null}}
        """
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(MockTransport(body: Data(json.utf8)))
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }

        let shortAdj = chart([
            (1_596_461_400, "1", "1", "1", "1", "1", "1"),
            (1_596_547_800, "1", "1", "1", "1", "1", "1"),
        ]).replacingAdjClose(with: "[1]")
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(MockTransport(body: shortAdj), prices: .adjusted)
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
    }

    func testSchemaDrift() async throws {
        let cases: [(String, PriceBasis)] = [
            // `result` missing or empty, no error.
            (#"{"chart":{"result":null,"error":null}}"#, .raw),
            (#"{"chart":{"result":[],"error":null}}"#, .raw),
            // A chart error on HTTP 200.
            (#"{"chart":{"result":null,"error":{"code":"Internal","description":"x"}}}"#, .raw),
            // Timestamps but no quote block.
            (#"{"chart":{"result":[{"timestamp":[1596461400],"indicators":{"quote":[]}}],"error":null}}"#, .raw),
            (#"{"chart":{"result":[{"timestamp":[1596461400]}],"error":null}}"#, .raw),
        ]
        for (json, prices) in cases {
            await assertThrows(.unexpectedPayload("")) {
                _ = try await self.source(MockTransport(body: Data(json.utf8)), prices: prices)
                    .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
            }
        }

        // Adjusted pricing needs the adjclose block; raw pricing does not.
        let noAdj = chart([(1_596_461_400, "1", "1", "1", "1", "1", "1")], adjclose: false)
        let raw = try await source(MockTransport(body: noAdj)).bars(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(raw.count, 1)
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(MockTransport(body: noAdj), prices: .adjusted)
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }

        // A zero close cannot be adjusted.
        let zeroClose = chart([(1_596_461_400, "1", "1", "1", "0", "1", "1")])
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(MockTransport(body: zeroClose), prices: .adjusted)
                .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
        }
    }

    func testCorporateActionSchemaDrift() async throws {
        let t = 1_596_807_000
        for (numerator, denominator) in [(4, 0), (0, 1)] {
            let badSplit = #"{"splits":{"a":{"date":\#(t),"numerator":\#(numerator),"denominator":\#(denominator)}}}"#
            let body = chart([(t - 86_400, "1", "1", "1", "1", "1", "1")], events: badSplit)
            await assertThrows(.unexpectedPayload("")) {
                _ = try await self.source(MockTransport(body: body))
                    .corporateActions(for: self.aapl, from: self.augFrom, to: self.sepTo)
            }
            await assertThrows(.unexpectedPayload("")) {
                _ = try await self.source(MockTransport(body: body))
                    .bars(for: self.aapl, from: self.augFrom, to: self.sepTo)
            }
        }

        let dividend = #"{"dividends":{"a":{"amount":1,"date":\#(t)}}}"#
        for currency in ["\"JPY\"", "null"] {
            await assertThrows(.unexpectedPayload("")) {
                _ = try await self.source(MockTransport(
                    body: self.chart([], events: dividend, currency: currency)
                )).corporateActions(for: self.aapl, from: self.augFrom, to: self.sepTo)
            }
        }

        // A split-only response needs no currency.
        let split = #"{"splits":{"a":{"date":\#(t),"numerator":2,"denominator":1}}}"#
        let events = try await source(MockTransport(body: chart([], events: split, currency: "null")))
            .corporateActions(for: aapl, from: augFrom, to: sepTo)
        XCTAssertEqual(events.map(\.action), [.split(ratio: 2)])
    }

    func testDefaultInitializer() {
        let source = YahooDataSource()
        XCTAssertEqual(source.prices, .raw)
        XCTAssertEqual(source.interval, .daily)
        XCTAssertEqual(source.timeZone, Self.newYork)
        XCTAssertTrue(source.transport is URLSessionTransport)
        XCTAssertLessThan(abs(source.now().timeIntervalSinceNow), 60, "defaults to the system clock")
    }

    // MARK: - Live smoke test (opt-in, never in CI)

    func testLiveSmokeSPY() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["ATHENA_LIVE_TESTS"] == "1",
            "Set ATHENA_LIVE_TESTS=1 to hit the live Yahoo endpoint."
        )
        let spy = Symbol("SPY")
        let to = Date()
        let from = to.addingTimeInterval(-31 * 86_400)
        let bars = try await YahooDataSource().bars(for: spy, from: from, to: to)

        XCTAssertGreaterThan(bars.count, 10)
        XCTAssertEqual(bars.map(\.timestamp), bars.map(\.timestamp).sorted())
        for bar in bars {
            XCTAssertEqual(bar.symbol, spy)
            XCTAssertEqual(bar.priceBasis, .raw)
            XCTAssertTrue(bar.low <= bar.high && bar.low > 0, "\(bar)")
            XCTAssertTrue(bar.timestamp >= from.addingTimeInterval(-86_400) && bar.timestamp <= to)
        }
    }

    // MARK: - Pinned `.adjusted` output

    private static let pinnedAdjustedDaily: [String] = [
        "1596427200 104.592505924775557710507207401032702236 107.915396398500815886066587779690189327 104.295262987868102975271622203098106711 105.305419921875 308151200",
        "1596513600 105.493904676617684211137832484692307042 107.096143022364338307936714279161073155 104.773741123583349726972119129704915141 106.00865173339844 173071600",
        "1596600000 105.730739552051689548901325596252129471 106.711897776704884378152963182318228278 105.266740020308464918494151438724361157 106.39289855957031 121776800",
        "1596686400 106.724000941175900589323399182409060374 110.597887141357478966699616151404683394 106.136757284900069500517719381620728285 110.10488891601562 202428800",
        "1596772800 109.62796567745043594463037533269006201 110.083115863910367599935394765145267453 106.807495931483921524700527902153727648 107.6015853881836 198045600",
        "1597032000 109.042091839621407705962195116816476583 110.17996743835915034250103806208720743 106.524247468041353441550328656783678593 109.16556549072266 212403600",
        "1597118400 108.431964749374552546098632812500114284 108.928267780723311336832798549107199999 105.659911283094963199689941406250057142 105.91896057128906 187902400",
        "1597204800 107.005987935314620936555515552430500223 109.695728088533939721593563168502905968 106.812310508191393651886555026183241922 109.43910217285156 165598000",
        "1597291200 110.814248187896896912007916294045564136 112.375799467322612121280455653746241343 110.327623787752613727529381633943632147 111.37592315673828 210082000",
        "1597377600 111.201591289964334547359104957881363857 111.366217838790063499678545446940196034 109.47299036233380214819957803100122024 111.27664184570312 165565200",
        "1597636800 112.395187340307448397998206322340181036 112.419398874480437178458776950254656164 110.361544071265330422652670857115417524 110.98616027832031 119561600",
        "1597723200 110.739191790340033267897280439807030827 112.334633216012032276906435911303407247 110.405091914592090147405431488515738236 111.91095733642578 105633600",
        "1597809600 112.317688382745667634148495266702600524 113.460403091090911934228838668520006181 111.956960985336765852904612384802635174 112.05137634277344 145538000",
        "1597896000 112.09254113567576752221778986719588448 114.65154541384938632286142658970671353 112.075592326021793557391187256144141364 114.53775787353516 126907200",
        "1597982400 115.494036378656352118265300136586732107 120.921932642551573441215994562171649006 115.4819343094238753404834311881328004 120.44015502929688 338054800",
        "1598241600 124.630919326425168749857371549382253791 124.715663373020640031940227304913120047 120.021330820844851301468047100138422643 121.88066101074219 345937600",
        "1598328000 120.757301600386019486263936386617709506 121.2245537578936239789747893268430933 119.164276289851164323506930377842911032 120.88076782226562 211495600",
        "1598414400 122.192974045374340588561347075154257262 122.979800730837537642509360011168490158 121.13014922230819408297178369218831764 122.52465057373047 163022400",
        "1598500800 123.125069019403318348271429932636585451 123.456745565268553090494395046050763444 119.919652959813887964832132820920801797 121.05995178222656 155552400",
        "1598587200 122.030733909713742998820415140497458709 122.447146996453496626461200344533338472 120.641079633552798232108387077370631099 120.86381530761719 187630000",
        "1598846400 123.548741914374135469441550788663438911 126.860675329159564261419730789198356931 122.01866482041301600716706930869460285 124.96260070800781 225702700",
        "1598932800 128.56504125281041702164267957905850032 130.540589562436627151938848847232192429 126.405508979781528075804390000932587397 129.94017028808594 151948100",
        "1599019200 133.24245903182963394493957733501461162 133.620135309762351940041788843092476209 122.987082981572161615387066793602626 127.248046875 200119000",
        "1599105600 122.899886746848966040569316149623880757 124.768895291733125427467903455996128673 116.692427118862725403317634261885478538 117.06041717529297 257599600",
        "1599192000 116.276031717901349033328072357209171895 119.791328435208803672528941052908833293 107.386100766223538828733636641240260603 117.13790893554688 332607200",
    ]

    private static let pinnedAdjustedWeekly: [String] = [
        "1596427200 104.781123112717343856842997421075582642 110.797323718826859649273990385242335578 104.483344141928691507685369540923824778 107.60160064697266 1003474000",
        "1597032000 109.04204433873956365632312206555496522 112.375772359652825788552015769711237884 105.659900659425339611975667482694457188 111.2766342163086 941551200",
        "1597636800 112.395153046436130244904471549456294729 120.921932642551573441215994562171649006 110.361510397896564255143023606302454635 120.44015502929688 835695200",
        "1598241600 124.630898353081919945293187168847617655 124.715642385416355626055105272689927033 119.164272871976467026289430295435075388 120.86382293701172 1063638000",
        "1598846400 123.548716955017189050831008106922434206 133.620090867930007100310198758157320137 107.386086777738721815550910409289811851 117.13789367675781 1167976600",
    ]

    private static let pinnedAdjustedMonthly: [String] = [
        "1593576000 88.236624556989406787171376013104662609 102.867009296506891847184486873708972604 86.172805709024361637372789587136797807 102.71717834472656 3020283200",
        "1596254400 104.781078864966223603479262599863042849 126.860644348045632743404818499625133652 104.483300019925887333425591975570719197 124.96257019042969 4070061100",
        "1598932800 128.565028439212943404162984055810252071 133.620087441628515387097409602773380216 99.842232482358793566828484145141644675 112.15061950683594 3885245100",
    ]

    // MARK: - Utilities

    private func writeTempCSV(_ contents: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("athena-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.csv")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}

private extension Data {
    /// Replaces the `adjclose` array of a `chart(...)` payload.
    func replacingAdjClose(with array: String) -> Data {
        let text = String(decoding: self, as: UTF8.self)
        guard let range = text.range(of: #""adjclose":[{"adjclose":"#) else { return self }
        let tail = text[range.upperBound...]
        let end = tail.firstIndex(of: "]")!
        let head = String(text[..<range.upperBound])
        let rest = String(tail[tail.index(after: end)...])
        return Data((head + array + rest).utf8)
    }
}
