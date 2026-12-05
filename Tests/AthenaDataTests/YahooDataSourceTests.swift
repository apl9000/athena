import XCTest
import AthenaCore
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

    private func source(
        _ transport: MockTransport,
        prices: PriceBasis = .raw,
        interval: YahooDataSource.Interval = .daily,
        timeZone: TimeZone = newYork
    ) -> YahooDataSource {
        YahooDataSource(prices: prices, interval: interval, timeZone: timeZone, transport: transport)
    }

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
            // One day past `to`: Yahoo stamps a daily bar at the market open,
            // after midnight, so the bar dated `to` must still be in range.
            "period2": String(Int(sepTo.timeIntervalSince1970) + 86_400),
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
        XCTAssertEqual(weeks.first?.close, dec("111.11250305175781"))

        let monthly = MockTransport(body: try fixture("aapl-1mo"))
        let months = try await source(monthly, interval: .monthly)
            .bars(for: aapl, from: day(2020, 7, 1), to: day(2020, 9, 30))
        XCTAssertEqual(queryItems(try XCTUnwrap(monthly.requests.first?.url))["interval"], "1mo")
        XCTAssertEqual(months.map(\.timestamp), [day(2020, 7, 1), day(2020, 8, 1), day(2020, 9, 1)])
        XCTAssertEqual(months.map(\.close), [
            dec("106.26000213623047"), dec("129.0399932861328"), dec("115.80999755859375"),
        ])

        XCTAssertEqual(YahooDataSource.Interval.daily.rawValue, "1d")
    }

    // MARK: - Pricing

    func testRawBarsAreEmittedAsIs() async throws {
        let transport = MockTransport(body: try fixture("aapl-1d"))
        let bars = try await source(transport).bars(for: aapl, from: augFrom, to: sepTo)

        XCTAssertEqual(bars.count, 25)
        XCTAssertEqual(bars.map(\.timestamp), bars.map(\.timestamp).sorted())
        XCTAssertTrue(bars.allSatisfy { $0.priceBasis == .raw && $0.symbol == aapl })

        let first = try XCTUnwrap(bars.first)
        XCTAssertEqual(first.timestamp, augFrom)
        XCTAssertEqual(first.open, dec("108.19999694824219"))
        XCTAssertEqual(first.high, dec("111.63749694824219"))
        XCTAssertEqual(first.low, dec("107.89250183105469"))
        XCTAssertEqual(first.close, dec("108.9375"))
        XCTAssertEqual(first.volume, 308_151_200)

        // 2020-08-10: low is the JSON literal `110.0`.
        let aug10 = try XCTUnwrap(bars.first { $0.timestamp == day(2020, 8, 10) })
        XCTAssertEqual(aug10.low, 110)

        XCTAssertEqual(bars.last?.timestamp, sepTo)
        XCTAssertEqual(bars.last?.close, dec("120.95999908447266"))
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
                action: .cashDividend(perShare: Money(dec("0.205"), .usd))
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
            .cashDividend(perShare: Money(dec("0.25"), .usd)),
            .split(ratio: dec("0.1")),
            .cashDividend(perShare: Money(dec("0.5"), .usd)),
            .split(ratio: dec("1.5")),
        ])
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
        let zeroDenominator = #"{"splits":{"a":{"date":\#(t),"numerator":4,"denominator":0}}}"#
        await assertThrows(.unexpectedPayload("")) {
            _ = try await self.source(MockTransport(body: self.chart([], events: zeroDenominator)))
                .corporateActions(for: self.aapl, from: self.augFrom, to: self.sepTo)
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
