import XCTest
import AthenaCore
@testable import AthenaData

/// Cross-source bar validation (apl9000/hq#854).
final class DataSourceValidatorTests: XCTestCase {

    // MARK: - Fixtures

    private struct StubSource: DataSource {
        let bars: [Bar]
        func bars(for symbol: Symbol, from: Date, to: Date) async throws -> [Bar] {
            bars.filter { $0.timestamp >= from && $0.timestamp <= to }
        }
    }

    private struct StubError: Error, Equatable { let tag: String }

    private struct ThrowingSource: DataSource {
        let error: StubError
        func bars(for symbol: Symbol, from: Date, to: Date) async throws -> [Bar] {
            throw error
        }
    }

    private static let newYork = TimeZone(identifier: "America/New_York")!
    private let symbol = Symbol("SPY")

    /// 2024-01-`d` at `hour`:00 New York time.
    private func date(_d d: Int, hour: Int = 0) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = Self.newYork
        return c.date(from: DateComponents(year: 2024, month: 1, day: d, hour: hour))!
    }

    private func day(_ d: Int) -> Date { date(_d: d) }

    private func bar(
        _ d: Int, hour: Int = 16,
        open: Decimal = 100, high: Decimal = 110, low: Decimal = 90, close: Decimal = 100,
        volume: Int = 1_000, basis: PriceBasis = .raw
    ) -> Bar {
        Bar(symbol: symbol, timestamp: date(_d: d, hour: hour),
            open: open, high: high, low: low, close: close,
            volume: volume, priceBasis: basis)
    }

    private var windowFrom: Date { day(1) }
    private var windowTo: Date { day(31) }

    private func validate(
        _ primary: [Bar], _ secondary: [Bar],
        tolerance: ValidationTolerance = .init()
    ) async throws -> ValidationReport {
        try await DataSourceValidator(
            primary: StubSource(bars: primary),
            secondary: StubSource(bars: secondary),
            tolerance: tolerance
        ).validate(symbol: symbol, from: windowFrom, to: windowTo)
    }

    private var threeDays: [Bar] { [bar(2), bar(3), bar(4)] }

    // MARK: - Clean

    func testIdenticalSourcesAreClean() async throws {
        let report = try await validate(threeDays, threeDays)
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.discrepancies, [])
        XCTAssertEqual(report.comparedDays, 3)
        XCTAssertEqual(report.symbol, symbol)
        XCTAssertEqual(report.suspectedSplitDates, [])
    }

    func testBarsMatchByCalendarDateNotExactTimestamp() async throws {
        let secondary = [bar(2, hour: 0), bar(3, hour: 9), bar(4, hour: 23)]
        let report = try await validate(threeDays, secondary)
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.comparedDays, 3)
    }

    func testEmptyWindowIsClean() async throws {
        let report = try await validate([], [])
        XCTAssertTrue(report.isClean)
        XCTAssertEqual(report.comparedDays, 0)
        XCTAssertEqual(report.suspectedSplitDates, [])
    }

    // MARK: - Missing dates

    func testMissingInPrimaryAndSecondary() async throws {
        let report = try await validate([bar(2), bar(3)], [bar(3), bar(4)])
        XCTAssertEqual(report.comparedDays, 1)
        XCTAssertEqual(report.discrepancies, [
            .missingInSecondary(date: day(2)),
            .missingInPrimary(date: day(4)),
        ])
        XCTAssertFalse(report.isClean)
    }

    // MARK: - Prices

    func testPriceMismatchOnEachField() async throws {
        let secondary = [bar(2, open: 101, high: 111, low: 91, close: 101)]
        let report = try await validate([bar(2)], secondary)
        XCTAssertEqual(report.discrepancies, [
            .priceMismatch(date: day(2), field: .open, primary: 100, secondary: 101),
            .priceMismatch(date: day(2), field: .high, primary: 110, secondary: 111),
            .priceMismatch(date: day(2), field: .low, primary: 90, secondary: 91),
            .priceMismatch(date: day(2), field: .close, primary: 100, secondary: 101),
        ])
    }

    func testPriceExactlyAtToleranceIsNotAMismatch() async throws {
        // |100 − 99.95| / 100 = 0.0005 exactly.
        let atTolerance = Decimal(string: "99.95")!
        let report = try await validate([bar(2)], [bar(2, close: atTolerance)])
        XCTAssertTrue(report.isClean)

        // Just beyond tolerance is a mismatch.
        let beyond = Decimal(string: "99.9499")!
        let report2 = try await validate([bar(2)], [bar(2, close: beyond)])
        XCTAssertEqual(report2.discrepancies, [
            .priceMismatch(date: day(2), field: .close, primary: 100, secondary: beyond),
        ])
    }

    func testCustomPriceTolerance() async throws {
        let tolerance = ValidationTolerance(priceRelative: Decimal(string: "0.02")!)
        let report = try await validate([bar(2)], [bar(2, close: 101)], tolerance: tolerance)
        XCTAssertTrue(report.isClean)
    }

    // MARK: - Volume

    func testVolumeMismatch() async throws {
        let report = try await validate([bar(2, volume: 1_000)], [bar(2, volume: 900)])
        XCTAssertEqual(report.discrepancies, [
            .volumeMismatch(date: day(2), primary: 1_000, secondary: 900),
        ])
    }

    func testVolumeExactlyAtToleranceIsNotAMismatch() async throws {
        // |1000 − 950| / 1000 = 0.05 exactly.
        let report = try await validate([bar(2, volume: 1_000)], [bar(2, volume: 950)])
        XCTAssertTrue(report.isClean)
    }

    func testZeroVolumeOnBothSidesIsNotAMismatch() async throws {
        let report = try await validate([bar(2, volume: 0)], [bar(2, volume: 0)])
        XCTAssertTrue(report.isClean)
    }

    func testCheckVolumeFalseSkipsVolumeComparison() async throws {
        let tolerance = ValidationTolerance(checkVolume: false)
        let report = try await validate(
            [bar(2, volume: 1_000)], [bar(2, volume: 1)], tolerance: tolerance
        )
        XCTAssertTrue(report.isClean)
    }

    func testCustomVolumeTolerance() async throws {
        let tolerance = ValidationTolerance(volumeRelative: Decimal(string: "0.5")!)
        let report = try await validate(
            [bar(2, volume: 1_000)], [bar(2, volume: 600)], tolerance: tolerance
        )
        XCTAssertTrue(report.isClean)
    }

    // MARK: - Price basis

    func testBasisMismatchSuppressesPriceDiffsButKeepsOtherChecks() async throws {
        let primary = [bar(2), bar(3), bar(4)]
        let secondary = [
            bar(2, open: 50, high: 55, low: 45, close: 50, volume: 1, basis: .adjusted),
            bar(3, open: 50, high: 55, low: 45, close: 60, basis: .adjusted),  // close > high
            bar(5, open: 50, high: 55, low: 45, close: 50, basis: .adjusted),
        ]
        let report = try await validate(primary, secondary)
        XCTAssertEqual(report.discrepancies, [
            .priceBasisMismatch(primary: .raw, secondary: .adjusted),
            .volumeMismatch(date: day(2), primary: 1_000, secondary: 1),
            .invalidBar(date: day(3), source: .secondary, reason: "close outside [low, high]"),
            .missingInSecondary(date: day(4)),
            .missingInPrimary(date: day(5)),
        ])
        XCTAssertEqual(report.suspectedSplitDates, [])
    }

    func testBasisCheckedOnlyOnMatchedDays() async throws {
        // Different bases but no overlapping day: nothing to compare.
        let report = try await validate([bar(2)], [bar(3, basis: .adjusted)])
        XCTAssertEqual(report.discrepancies, [
            .missingInSecondary(date: day(2)),
            .missingInPrimary(date: day(3)),
        ])
    }

    // MARK: - Invalid bars

    func testInvalidBarsAreReportedPerSource() async throws {
        let primary = [
            bar(2, high: 80, low: 90, close: 85),   // high < low (+ close outside)
            bar(3, close: 0, volume: -1),           // price <= 0, volume < 0, close outside
            bar(4, close: 120),                     // close > high
        ]
        let secondary = primary.map { b in
            Bar(symbol: b.symbol, timestamp: b.timestamp, open: b.open, high: b.high,
                low: b.low, close: b.close, volume: b.volume, priceBasis: b.priceBasis)
        }
        let report = try await validate(primary, secondary)
        let expectedPerSide: [(Int, String)] = [
            (2, "high < low"),
            (2, "close outside [low, high]"),
            (3, "price <= 0"),
            (3, "close outside [low, high]"),
            (3, "volume < 0"),
            (4, "close outside [low, high]"),
        ]
        var expected: [DataDiscrepancy] = []
        for d in 2...4 {
            for side in [DataDiscrepancy.Side.primary, .secondary] {
                for (day, reason) in expectedPerSide where day == d {
                    expected.append(.invalidBar(date: self.day(d), source: side, reason: reason))
                }
            }
        }
        XCTAssertEqual(report.discrepancies, expected)
    }

    func testInvalidBarsOnUnmatchedDaysAreStillReported() async throws {
        let report = try await validate([bar(2, close: 120)], [bar(3, high: 80)])
        XCTAssertEqual(report.discrepancies, [
            .missingInSecondary(date: day(2)),
            .invalidBar(date: day(2), source: .primary, reason: "close outside [low, high]"),
            .missingInPrimary(date: day(3)),
            .invalidBar(date: day(3), source: .secondary, reason: "high < low"),
            .invalidBar(date: day(3), source: .secondary, reason: "close outside [low, high]"),
        ])
    }

    func testDuplicateCalendarDateIsReportedAsInvalidBar() async throws {
        let primary = [bar(2, hour: 9), bar(2, hour: 16, close: 105)]
        let report = try await validate(primary, [bar(2)])
        // The first bar of the day is the one compared.
        XCTAssertEqual(report.discrepancies, [
            .invalidBar(date: day(2), source: .primary, reason: "duplicate date"),
        ])
        XCTAssertEqual(report.comparedDays, 1)
    }

    // MARK: - Ordering

    func testDiscrepanciesAreSortedByDateThenCaseOrder() async throws {
        let primary = [bar(3, close: 101, volume: 2_000), bar(5), bar(6, close: 200)]
        let secondary = [bar(2), bar(3), bar(4), bar(6)]
        let report = try await validate(primary, secondary)
        XCTAssertEqual(report.discrepancies, [
            .missingInPrimary(date: day(2)),
            .priceMismatch(date: day(3), field: .close, primary: 101, secondary: 100),
            .volumeMismatch(date: day(3), primary: 2_000, secondary: 1_000),
            .missingInPrimary(date: day(4)),
            .missingInSecondary(date: day(5)),
            .priceMismatch(date: day(6), field: .close, primary: 200, secondary: 100),
            .invalidBar(date: day(6), source: .primary, reason: "close outside [low, high]"),
        ])
        // 200 / 100 = 2, a common split ratio.
        XCTAssertEqual(report.suspectedSplitDates, [day(6)])
    }

    // MARK: - Split heuristic

    func testFourForOneSplitAppliedOneDayLateIsSuspected() async throws {
        // Primary applies the 4:1 split on Jan 4; secondary applies it a day late.
        let pre = bar(0, open: 400, high: 440, low: 360, close: 400)
        let post = bar(0, open: 100, high: 110, low: 90, close: 100)
        func on(_ d: Int, _ b: Bar) -> Bar {
            Bar(symbol: symbol, timestamp: date(_d: d, hour: 16), open: b.open, high: b.high,
                low: b.low, close: b.close, volume: b.volume)
        }
        let primary = [on(2, pre), on(3, pre), on(4, post), on(5, post)]
        let secondary = [on(2, pre), on(3, pre), on(4, pre), on(5, post)]
        let report = try await validate(primary, secondary)
        XCTAssertEqual(report.suspectedSplitDates, [day(4)])
        XCTAssertEqual(report.discrepancies, [
            .priceMismatch(date: day(4), field: .open, primary: 100, secondary: 400),
            .priceMismatch(date: day(4), field: .high, primary: 110, secondary: 440),
            .priceMismatch(date: day(4), field: .low, primary: 90, secondary: 360),
            .priceMismatch(date: day(4), field: .close, primary: 100, secondary: 400),
        ])
    }

    func testConsecutiveSplitRatioMismatchesFlagOnlyTheFirstDay() async throws {
        let primary = [bar(2), bar(3, low: 45, close: 50), bar(4, low: 45, close: 50), bar(5)]
        let secondary = [bar(2), bar(3), bar(4), bar(5)]
        let report = try await validate(primary, secondary)
        XCTAssertEqual(report.suspectedSplitDates, [day(3)])
    }

    func testSplitRunsSeparatedByAMatchingDayAreFlaggedSeparately() async throws {
        let primary = [bar(2, low: 45, close: 50), bar(3), bar(4, low: 45, close: 50)]
        let report = try await validate(primary, threeDays)
        XCTAssertEqual(report.suspectedSplitDates, [day(2), day(4)])
    }

    func testNonSplitRatioMismatchIsNotSuspected() async throws {
        // 100 / 99 is nowhere near a common split ratio.
        let report = try await validate([bar(2)], [bar(2, close: 99)])
        XCTAssertEqual(report.discrepancies.count, 1)
        XCTAssertEqual(report.suspectedSplitDates, [])
    }

    func testReverseSplitRatioIsSuspected() async throws {
        // 10 / 100 = 0.1, a 1:10 reverse split.
        let report = try await validate([bar(2, low: 5, close: 10)], [bar(2)])
        XCTAssertEqual(report.suspectedSplitDates, [day(2)])
    }

    func testNonPositiveCloseIsNeverSuspectedAsSplit() async throws {
        let report = try await validate([bar(2, close: 0)], [bar(2)])
        XCTAssertEqual(report.discrepancies, [
            .priceMismatch(date: day(2), field: .close, primary: 0, secondary: 100),
            .invalidBar(date: day(2), source: .primary, reason: "price <= 0"),
            .invalidBar(date: day(2), source: .primary, reason: "close outside [low, high]"),
        ])
        XCTAssertEqual(report.suspectedSplitDates, [])
    }

    // MARK: - Errors

    func testPrimaryErrorPropagates() async {
        let validator = DataSourceValidator(
            primary: ThrowingSource(error: StubError(tag: "p")),
            secondary: StubSource(bars: threeDays)
        )
        do {
            _ = try await validator.validate(symbol: symbol, from: windowFrom, to: windowTo)
            XCTFail("Expected StubError")
        } catch let error as StubError {
            XCTAssertEqual(error, StubError(tag: "p"))
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testSecondaryErrorPropagates() async {
        let validator = DataSourceValidator(
            primary: StubSource(bars: threeDays),
            secondary: ThrowingSource(error: StubError(tag: "s"))
        )
        do {
            _ = try await validator.validate(symbol: symbol, from: windowFrom, to: windowTo)
            XCTFail("Expected StubError")
        } catch let error as StubError {
            XCTAssertEqual(error, StubError(tag: "s"))
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    // MARK: - Defaults

    func testDefaultTolerance() {
        let t = ValidationTolerance()
        XCTAssertEqual(t.priceRelative, Decimal(string: "0.0005"))
        XCTAssertEqual(t.volumeRelative, Decimal(string: "0.05"))
        XCTAssertTrue(t.checkVolume)
    }

    // MARK: - CSV

    func testTwoCSVFixturesThroughCSVDataSource() async throws {
        func fixture(_ name: String) throws -> URL {
            try XCTUnwrap(Bundle.module.url(
                forResource: name, withExtension: "csv", subdirectory: "Fixtures"
            ))
        }
        let validator = DataSourceValidator(
            primary: CSVDataSource(path: try fixture("validator-primary"), symbol: symbol),
            secondary: CSVDataSource(path: try fixture("validator-secondary"), symbol: symbol)
        )
        let report = try await validator.validate(symbol: symbol, from: windowFrom, to: windowTo)
        XCTAssertEqual(report.comparedDays, 3)
        XCTAssertEqual(report.discrepancies, [
            .priceMismatch(date: day(3), field: .close,
                           primary: Decimal(string: "101.5")!, secondary: Decimal(string: "101.9")!),
            .missingInSecondary(date: day(4)),
        ])
        XCTAssertEqual(report.suspectedSplitDates, [])
    }
}
