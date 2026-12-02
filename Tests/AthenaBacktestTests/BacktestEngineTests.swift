import XCTest
import AthenaCore
import AthenaIndicators
import AthenaBrokers
import AthenaData
@testable import AthenaBacktest

private struct CrossStrategy: Strategy {
    let symbol: Symbol
    func onBar(_ bar: Bar, context: StrategyContext) async throws {
        guard
            let fast = await context.indicators.sma(symbol, period: 5),
            let slow = await context.indicators.sma(symbol, period: 20)
        else { return }
        let pos = await context.portfolio.position(for: symbol)
        let qty = pos?.quantity ?? 0
        if fast > slow, qty == 0 {
            _ = try? await context.buy(symbol, quantity: 1)
        } else if fast < slow, qty > 0 {
            _ = try? await context.sell(symbol, quantity: qty)
        }
    }
}

final class BacktestEngineTests: XCTestCase {

    private func snap(_ value: Decimal, ts: TimeInterval = 0) -> PortfolioSnapshot {
        PortfolioSnapshot(
            timestamp: Date(timeIntervalSince1970: ts),
            totalValue: Money(value, .usd),
            cash: [.usd: value],
            positions: [:]
        )
    }

    func testTotalReturnPositive() {
        let r = BacktestResult(initialEquity: .usd(1000), finalEquity: .usd(1500),
                               snapshots: [], fills: [])
        XCTAssertEqual(r.totalReturn, Decimal(string: "0.5"))
    }

    func testTotalReturnNegative() {
        let r = BacktestResult(initialEquity: .usd(1000), finalEquity: .usd(800),
                               snapshots: [], fills: [])
        XCTAssertEqual(r.totalReturn, Decimal(string: "-0.2"))
    }

    func testTotalReturnZeroInitialIsZero() {
        let r = BacktestResult(initialEquity: .usd(0), finalEquity: .usd(1000),
                               snapshots: [], fills: [])
        XCTAssertEqual(r.totalReturn, 0)
    }

    func testMaxDrawdownMonotonicUp() {
        let r = BacktestResult(
            initialEquity: .usd(100), finalEquity: .usd(120),
            snapshots: [snap(100, ts: 0), snap(110, ts: 1), snap(120, ts: 2)],
            fills: []
        )
        XCTAssertEqual(r.maxDrawdown, 0)
    }

    func testMaxDrawdownVShape() {
        let r = BacktestResult(
            initialEquity: .usd(100), finalEquity: .usd(100),
            snapshots: [snap(100), snap(150), snap(75), snap(100)],
            fills: []
        )
        XCTAssertEqual(r.maxDrawdown, Decimal(string: "0.5"))
    }

    private func result(_ values: [Decimal]) -> BacktestResult {
        BacktestResult(
            initialEquity: .usd(values.first ?? 100), finalEquity: .usd(values.last ?? 100),
            snapshots: values.enumerated().map { snap($0.element, ts: TimeInterval($0.offset)) },
            fills: []
        )
    }

    /// Returns 0.1, -0.1, 0.1 → mean 1/30, sample stdev sqrt(12)/30,
    /// so mean/stdev = 1/sqrt(12) and annualized (252) Sharpe = sqrt(21).
    private var handFixture: BacktestResult { result([100, 110, 99, Decimal(string: "108.9")!]) }

    func testSharpeIsNilWithNoSnapshots() {
        XCTAssertNil(result([]).sharpe)
    }

    func testSharpeIsNilWithOneSnapshot() {
        XCTAssertNil(result([100]).sharpe)
    }

    func testSharpeIsNilWithTwoSnapshots() {
        // One return: the sample standard deviation is undefined.
        XCTAssertNil(result([100, 110]).sharpe)
    }

    func testSharpeIsNilWhenFewerThanTwoValidReturns() {
        // Periods whose prior equity is <= 0 are skipped, leaving one return.
        XCTAssertNil(result([100, 0, 50]).sharpe)
        XCTAssertNil(result([0, 0, 0]).sharpe)
    }

    func testSharpeIsNilOnFlatCurve() {
        XCTAssertNil(result([100, 100, 100]).sharpe)
    }

    func testSharpeIsNilForNonPositivePeriodsPerYear() {
        XCTAssertNotNil(handFixture.sharpe(periodsPerYear: 1))
        XCTAssertNil(handFixture.sharpe(periodsPerYear: 0))
        XCTAssertNil(handFixture.sharpe(periodsPerYear: -12))
        XCTAssertNil(handFixture.sharpe(periodsPerYear: .nan))
    }

    func testSharpeHandComputedWithSampleStdev() throws {
        let sharpe = try XCTUnwrap(handFixture.sharpe)
        XCTAssertEqual(sharpe, 21.0.squareRoot(), accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(handFixture.sharpe()), sharpe)
    }

    func testSharpeRiskFreeRateLowersSharpeByExpectedAmount() throws {
        // 25.2% annual over 252 periods = 0.001 per period. Subtracting it from
        // each return lowers the mean by 0.001 and leaves stdev unchanged:
        // Δ = 0.001 / (sqrt(12)/30) * sqrt(252) = 0.03 * sqrt(21).
        let base = try XCTUnwrap(handFixture.sharpe)
        let withRf = try XCTUnwrap(handFixture.sharpe(riskFreeRate: 0.252))
        XCTAssertEqual(base - withRf, 0.03 * 21.0.squareRoot(), accuracy: 1e-9)
    }

    func testSharpeMonthlyScalesBySqrtTwelve() throws {
        let monthly = try XCTUnwrap(handFixture.sharpe(periodsPerYear: 12))
        // mean/stdev = 1/sqrt(12), annualized by sqrt(12) → 1.
        XCTAssertEqual(monthly, 1.0, accuracy: 1e-9)
        let perPeriod = try XCTUnwrap(handFixture.sharpe(periodsPerYear: 1))
        XCTAssertEqual(monthly, perPeriod * 12.0.squareRoot(), accuracy: 1e-9)
    }

    func testSharpeOnRisingCurveIsPositive() throws {
        let snaps = (0...10).map { snap(Decimal(100 + $0), ts: TimeInterval($0)) }
        let r = BacktestResult(initialEquity: .usd(100), finalEquity: .usd(110),
                               snapshots: snaps, fills: [])
        XCTAssertGreaterThan(try XCTUnwrap(r.sharpe), 0)
    }

    func testBacktestConfigDefaults() {
        let c = BacktestConfig(
            startDate: Date(timeIntervalSince1970: 0),
            endDate: Date(timeIntervalSince1970: 100),
            initialCash: .usd(1000)
        )
        XCTAssertNotNil(c.commission as? FreeCommission)
        XCTAssertNotNil(c.slippage as? FixedBpsSlippage)
    }

    private func syntheticBars(_ n: Int = 500, symbol: Symbol = Symbol("SYN")) -> [Bar] {
        var bars: [Bar] = []
        bars.reserveCapacity(n)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let oneDay: TimeInterval = 86_400
        for i in 0..<n {
            let t = start.addingTimeInterval(Double(i) * oneDay)
            let close = 100.0 + 20.0 * Foundation.sin(Double(i) * 2.0 * .pi / 50.0)
            let dec = Decimal(close)
            bars.append(Bar(
                symbol: symbol, timestamp: t,
                open: dec, high: dec + 1, low: dec - 1, close: dec,
                volume: 1_000_000
            ))
        }
        return bars
    }

    func testEndToEndSyntheticRun() async throws {
        let bars = syntheticBars(500)
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage()
        )
        let engine = BacktestEngine(
            config: config,
            strategy: CrossStrategy(symbol: Symbol("SYN")),
            bars: bars
        )
        let result = try await engine.run()

        XCTAssertEqual(result.snapshots.count, bars.count)
        XCTAssertGreaterThan(result.fills.count, 2)
        var holding: Decimal = 0
        for f in result.fills {
            holding += f.side == .buy ? f.quantity : -f.quantity
            XCTAssertGreaterThanOrEqual(holding, 0)
            XCTAssertLessThanOrEqual(holding, 1)
        }
        XCTAssertGreaterThan(result.finalEquity.amount, 0)
        XCTAssertGreaterThanOrEqual(result.maxDrawdown, 0)
        XCTAssertLessThanOrEqual(result.maxDrawdown, 1)
        XCTAssertTrue(try XCTUnwrap(result.sharpe).isFinite)
    }

    func testEngineSortsBarsAndRespectsDateRange() async throws {
        let allBars = syntheticBars(50)
        let startIdx = 15
        let endIdx = 35
        let config = BacktestConfig(
            startDate: allBars[startIdx].timestamp,
            endDate: allBars[endIdx].timestamp,
            initialCash: .usd(1000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage()
        )
        let engine = BacktestEngine(
            config: config,
            strategy: CrossStrategy(symbol: Symbol("SYN")),
            bars: allBars.shuffled()
        )
        let result = try await engine.run()
        XCTAssertEqual(result.snapshots.count, endIdx - startIdx + 1)
        for i in 1..<result.snapshots.count {
            XCTAssertLessThanOrEqual(
                result.snapshots[i - 1].timestamp,
                result.snapshots[i].timestamp
            )
        }
    }

    // MARK: - Corporate actions integration

    /// In-memory action source for tests — no file I/O needed.
    private struct InMemoryActionSource: CorporateActionSource {
        let events: [CorporateActionEvent]
        func actions(for symbol: Symbol, on date: Date) async -> [CorporateActionEvent] {
            events.filter { $0.symbol == symbol && $0.exDate == date }
        }
    }

    /// Strategy that buys once on the first bar and holds; verifies that
    /// position adjustments don't disrupt the equity curve.
    private struct BuyOnceHold: Strategy {
        let symbol: Symbol
        let quantity: Decimal
        private let bought = ActorBox()
        actor ActorBox { var done = false; func mark() { done = true } }
        func onBar(_ bar: Bar, context: StrategyContext) async throws {
            if await bought.done { return }
            try await context.buy(symbol, quantity: quantity)
            await bought.mark()
        }
    }

    func testEngineAppliesSplitToPosition() async throws {
        // Build bars where the price drops on the split day, mimicking real
        // raw market data on a 4-for-1 split. Pre-split: $100. Post-split: $25.
        var bars: [Bar] = []
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let oneDay: TimeInterval = 86_400
        for i in 0..<10 {
            let t = start.addingTimeInterval(Double(i) * oneDay)
            let price: Decimal = i < 5 ? 100 : 25
            bars.append(Bar(symbol: Symbol("SYN"), timestamp: t,
                            open: price, high: price + 1, low: price - 1, close: price,
                            volume: 1_000_000))
        }
        let splitDate = bars[5].timestamp
        let source = InMemoryActionSource(events: [
            CorporateActionEvent(symbol: Symbol("SYN"),
                                 exDate: splitDate,
                                 action: .split(ratio: 4))
        ])
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage(),
            corporateActions: source
        )
        let engine = BacktestEngine(
            config: config,
            strategy: BuyOnceHold(symbol: Symbol("SYN"), quantity: 10),
            bars: bars
        )
        let result = try await engine.run()
        // 10 shares bought day 1, split 4-for-1 on day 5 → 40 shares
        let finalQty = result.snapshots.last?.positions[Symbol("SYN")] ?? 0
        XCTAssertEqual(finalQty, 40)
        // With raw bars that drop on split day + position multiplier,
        // equity is continuous across the split: 10 × $100 = $1000 marked,
        // post-split 40 × $25 = $1000 marked. No phantom drawdown.
        let preIdx = result.snapshots.firstIndex { $0.timestamp == bars[4].timestamp }!
        let postIdx = result.snapshots.firstIndex { $0.timestamp == splitDate }!
        let preEquity = result.snapshots[preIdx].totalValue.amount
        let postEquity = result.snapshots[postIdx].totalValue.amount
        XCTAssertEqual(preEquity, postEquity)
    }

    func testEngineAppliesCashDividend() async throws {
        let bars = syntheticBars(10)
        let divDate = bars[3].timestamp
        let source = InMemoryActionSource(events: [
            CorporateActionEvent(symbol: Symbol("SYN"),
                                 exDate: divDate,
                                 action: .cashDividend(perShare: .usd(1)))
        ])
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage(),
            corporateActions: source
        )
        let engine = BacktestEngine(
            config: config,
            strategy: BuyOnceHold(symbol: Symbol("SYN"), quantity: 10),
            bars: bars
        )
        let result = try await engine.run()
        // 10 shares × $1 dividend = $10 cash credit on top of the buy-and-hold result.
        // Find the snapshot just before and at the dividend date — cash should jump $10.
        let beforeIdx = result.snapshots.firstIndex { $0.timestamp == bars[2].timestamp }!
        let atIdx = result.snapshots.firstIndex { $0.timestamp == divDate }!
        let cashBefore = result.snapshots[beforeIdx].cash[.usd] ?? 0
        let cashAt = result.snapshots[atIdx].cash[.usd] ?? 0
        XCTAssertEqual(cashAt - cashBefore, 10)
    }

    func testEngineWithoutActionSourceIsUnaffected() async throws {
        let bars = syntheticBars(10)
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage()
        )
        let engine = BacktestEngine(
            config: config,
            strategy: BuyOnceHold(symbol: Symbol("SYN"), quantity: 10),
            bars: bars
        )
        let result = try await engine.run()
        let finalQty = result.snapshots.last?.positions[Symbol("SYN")] ?? 0
        XCTAssertEqual(finalQty, 10)  // unchanged — no actions applied
    }

    // MARK: - Tax regime integration

    func testEngineEmitsDispositionsAndYearSummary() async throws {
        let cal = Calendar(identifier: .gregorian)
        let start = cal.date(from: DateComponents(year: 2024, month: 1, day: 1))!
        let oneDay: TimeInterval = 86_400
        var bars: [Bar] = []
        let prices: [Decimal] = [100, 102, 104, 106, 108]
        for (i, p) in prices.enumerated() {
            bars.append(Bar(symbol: Symbol("X"),
                            timestamp: start.addingTimeInterval(Double(i) * oneDay),
                            open: p, high: p + 1, low: p - 1, close: p, volume: 1_000_000))
        }
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage(),
            taxRegime: USWashSale()
        )
        let engine = BacktestEngine(
            config: config,
            strategy: BuyOnceSellOnceStrategy(symbol: Symbol("X"), sellOn: bars[3].timestamp),
            bars: bars
        )
        let result = try await engine.run()
        XCTAssertGreaterThanOrEqual(result.dispositions.count, 1)
        XCTAssertGreaterThan(result.dispositions[0].realizedPnL.amount, 0)
        XCTAssertEqual(result.taxYearSummaries.count, 1)
        XCTAssertEqual(result.taxYearSummaries[0].year, 2024)
        XCTAssertGreaterThan(result.taxYearSummaries[0].netRealized, 0)
    }

    func testEngineWithoutRegimeEmitsNoTaxArtifacts() async throws {
        let bars = syntheticBars(20)
        let config = BacktestConfig(
            startDate: bars.first!.timestamp,
            endDate: bars.last!.timestamp,
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage()
        )
        let engine = BacktestEngine(
            config: config,
            strategy: BuyOnceSellOnceStrategy(symbol: Symbol("SYN"), sellOn: bars[5].timestamp),
            bars: bars
        )
        let result = try await engine.run()
        XCTAssertTrue(result.dispositions.isEmpty)
        XCTAssertTrue(result.taxYearSummaries.isEmpty)
        XCTAssertTrue(result.finalLots.isEmpty)
    }
}

// MARK: - Strategy helpers

private actor BuySellFlags {
    var bought = false
    var sold = false
    func markBought() { bought = true }
    func markSold() { sold = true }
}

private struct BuyOnceSellOnceStrategy: Strategy {
    let symbol: Symbol
    let sellOn: Date
    private let flags = BuySellFlags()
    func onBar(_ bar: Bar, context: StrategyContext) async throws {
        if !(await flags.bought) {
            try await context.buy(symbol, quantity: 10)
            await flags.markBought()
        } else if !(await flags.sold) && bar.timestamp >= sellOn {
            try await context.sell(symbol, quantity: 10)
            await flags.markSold()
        }
    }
}

// MARK: - PriceBasis conflict check (apl9000/hq#847)

/// Records whether the engine started simulating.
private actor StartedFlag {
    var started = false
    func mark() { started = true }
}

private struct RecordingStrategy: Strategy {
    let flag = StartedFlag()
    func onStart(context: StrategyContext) async throws { await flag.mark() }
    func onBar(_ bar: Bar, context: StrategyContext) async throws {
        await flag.mark()
    }
}

private struct DividendEverywhere: CorporateActionSource {
    func actions(for symbol: Symbol, on date: Date) async -> [CorporateActionEvent] {
        [CorporateActionEvent(symbol: symbol, exDate: date,
                              action: .cashDividend(perShare: .usd(1)))]
    }
}

final class PriceBasisConflictTests: XCTestCase {

    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    private func bar(_ ticker: String, day: Int, basis: PriceBasis) -> Bar {
        Bar(symbol: Symbol(ticker),
            timestamp: start.addingTimeInterval(Double(day) * 86_400),
            open: 100, high: 101, low: 99, close: 100,
            volume: 1_000, priceBasis: basis)
    }

    private func config(
        days: ClosedRange<Int> = 0...4,
        actions: any CorporateActionSource
    ) -> BacktestConfig {
        BacktestConfig(
            startDate: start.addingTimeInterval(Double(days.lowerBound) * 86_400),
            endDate: start.addingTimeInterval(Double(days.upperBound) * 86_400),
            initialCash: .usd(10_000),
            commission: FreeCommission(currency: .usd),
            slippage: NoSlippage(),
            corporateActions: actions
        )
    }

    func testAdjustedBarsWithRealSourceThrowsBeforeSimulation() async throws {
        let bars = [
            bar("ZZZ", day: 0, basis: .adjusted),
            bar("AAA", day: 1, basis: .adjusted),
            bar("ZZZ", day: 2, basis: .adjusted),
            bar("MMM", day: 3, basis: .raw),
        ]
        let strategy = RecordingStrategy()
        let engine = BacktestEngine(
            config: config(actions: DividendEverywhere()), strategy: strategy, bars: bars
        )
        do {
            _ = try await engine.run()
            XCTFail("Expected adjustedBarsWithCorporateActions")
        } catch let error as BacktestError {
            XCTAssertEqual(
                error,
                .adjustedBarsWithCorporateActions(symbols: [Symbol("AAA"), Symbol("ZZZ")])
            )
        }
        let started = await strategy.flag.started
        XCTAssertFalse(started, "conflict must be detected before any simulation")
    }

    func testAdjustedBarsOutsideWindowAreIgnored() async throws {
        let bars = [
            bar("SYN", day: 0, basis: .adjusted),   // outside window
            bar("SYN", day: 1, basis: .raw),
            bar("SYN", day: 2, basis: .raw),
            bar("SYN", day: 9, basis: .adjusted),   // outside window
        ]
        let engine = BacktestEngine(
            config: config(days: 1...2, actions: DividendEverywhere()),
            strategy: RecordingStrategy(), bars: bars
        )
        let result = try await engine.run()
        XCTAssertEqual(result.snapshots.count, 2)
    }

    func testAdjustedBarsWithNoCorporateActionsRuns() async throws {
        let bars = (0..<5).map { bar("SYN", day: $0, basis: .adjusted) }
        let engine = BacktestEngine(
            config: config(actions: NoCorporateActions()),
            strategy: RecordingStrategy(), bars: bars
        )
        let result = try await engine.run()
        XCTAssertEqual(result.snapshots.count, 5)
    }

    func testRawBarsWithRealSourceRuns() async throws {
        let bars = (0..<5).map { bar("SYN", day: $0, basis: .raw) }
        let engine = BacktestEngine(
            config: config(actions: DividendEverywhere()),
            strategy: RecordingStrategy(), bars: bars
        )
        let result = try await engine.run()
        XCTAssertEqual(result.snapshots.count, 5)
    }
}

// MARK: - Reporting metrics (drawdownDuration, roundTripCount, correlation)

final class BacktestResultReportingMetricsTests: XCTestCase {

    private func snap(_ value: Decimal, ts: TimeInterval) -> PortfolioSnapshot {
        PortfolioSnapshot(
            timestamp: Date(timeIntervalSince1970: ts),
            totalValue: Money(value, .usd),
            cash: [.usd: value],
            positions: [:]
        )
    }

    private func result(_ points: [(TimeInterval, Decimal)]) -> BacktestResult {
        BacktestResult(
            initialEquity: .usd(100), finalEquity: .usd(100),
            snapshots: points.map { snap($0.1, ts: $0.0) }, fills: []
        )
    }

    private func fill(_ symbol: String, _ side: Side, _ qty: Decimal, at ts: TimeInterval) -> Fill {
        Fill(
            orderId: UUID(), symbol: Symbol(symbol), side: side, quantity: qty,
            price: 1, commission: .usd(0), slippageBps: 0,
            filledAt: Date(timeIntervalSince1970: ts)
        )
    }

    private func result(fills: [Fill]) -> BacktestResult {
        BacktestResult(initialEquity: .usd(100), finalEquity: .usd(100),
                       snapshots: [], fills: fills)
    }

    // MARK: drawdownDuration / currentDrawdownDuration

    func testDrawdownDurationEmptyAndSingleSnapshotAreZero() {
        XCTAssertEqual(result([]).drawdownDuration, 0)
        XCTAssertEqual(result([]).currentDrawdownDuration, 0)
        XCTAssertEqual(result([(0, 100)]).drawdownDuration, 0)
        XCTAssertEqual(result([(0, 100)]).currentDrawdownDuration, 0)
    }

    func testDrawdownDurationNoDrawdownIsZero() {
        let r = result([(0, 100), (10, 110), (20, 120)])
        XCTAssertEqual(r.drawdownDuration, 0)
        XCTAssertEqual(r.currentDrawdownDuration, 0)
    }

    func testDrawdownDurationRecovered() {
        // Peak 100@0 recovered at 30 (30s underwater). New peak 110@40,
        // still underwater at the last snapshot 50 (10s).
        let r = result([(0, 100), (10, 90), (20, 95), (30, 100), (40, 110), (50, 105)])
        XCTAssertEqual(r.drawdownDuration, 30)
        XCTAssertEqual(r.currentDrawdownDuration, 10)
    }

    func testDrawdownDurationRecoveryAtExactlyPeakEndsDrawdown() {
        // 100@0 -> 90@5 -> 100@15 (>= peak, recovered after 15s) -> 100@20 (at peak).
        let r = result([(0, 100), (5, 90), (15, 100), (20, 100)])
        XCTAssertEqual(r.drawdownDuration, 15)
        XCTAssertEqual(r.currentDrawdownDuration, 0)
    }

    func testDrawdownDurationNeverRecoveredCountsToLastSnapshot() {
        // Peak 120@10, never regained; open drawdown runs to 30 => 20s.
        let r = result([(0, 100), (10, 120), (20, 90), (30, 100)])
        XCTAssertEqual(r.drawdownDuration, 20)
        XCTAssertEqual(r.currentDrawdownDuration, 20)
    }

    func testDrawdownDurationOpenDrawdownShorterThanEarlierOne() {
        // Recovered 40s drawdown (0 -> 40) beats the open 5s one (50 -> 55).
        let r = result([(0, 100), (20, 80), (40, 101), (50, 102), (55, 99)])
        XCTAssertEqual(r.drawdownDuration, 40)
        XCTAssertEqual(r.currentDrawdownDuration, 5)
    }

    // MARK: roundTripCount

    func testRoundTripCountEmptyIsZero() {
        XCTAssertEqual(result(fills: []).roundTripCount, 0)
    }

    func testRoundTripCountScaleInAndPartialExits() {
        // +10, +5 (scale-in), -7 (partial), -8 (flat) => 1 round trip.
        let r = result(fills: [
            fill("A", .buy, 10, at: 1), fill("A", .buy, 5, at: 2),
            fill("A", .sell, 7, at: 3), fill("A", .sell, 8, at: 4),
        ])
        XCTAssertEqual(r.roundTripCount, 1)
    }

    func testRoundTripCountFlipThroughZero() {
        // +10, -15 (flip: closes 1 round trip, opens short 5), +5 (flat) => 2.
        let r = result(fills: [
            fill("A", .buy, 10, at: 1), fill("A", .sell, 15, at: 2),
            fill("A", .buy, 5, at: 3),
        ])
        XCTAssertEqual(r.roundTripCount, 2)
    }

    func testRoundTripCountOpenPositionAtEndNotCounted() {
        let r = result(fills: [
            fill("A", .buy, 10, at: 1), fill("A", .sell, 4, at: 2),
        ])
        XCTAssertEqual(r.roundTripCount, 0)
    }

    func testRoundTripCountMultipleSymbolsProcessedInFilledAtOrder() {
        // Fills deliberately out of order in the array.
        // A: +10@1, +5@2, -7@3, -8@4 (RT 1), +10@5, -15@6 (RT 2), +5@7 (RT 3)
        // B: +3@2, -3@8 (RT 4)
        // C: +4@9 (open, not counted)
        let r = result(fills: [
            fill("A", .buy, 5, at: 7),
            fill("B", .sell, 3, at: 8),
            fill("A", .sell, 8, at: 4),
            fill("A", .buy, 10, at: 1),
            fill("C", .buy, 4, at: 9),
            fill("A", .sell, 15, at: 6),
            fill("B", .buy, 3, at: 2),
            fill("A", .sell, 7, at: 3),
            fill("A", .buy, 10, at: 5),
            fill("A", .buy, 5, at: 2),
        ])
        XCTAssertEqual(r.roundTripCount, 4)
    }

    // MARK: correlation(to:)

    func testCorrelationIdenticalSeriesIsOne() throws {
        let a = result([(0, 100), (1, 110), (2, 99), (3, 120), (4, 115)])
        let c = try XCTUnwrap(a.correlation(to: a))
        XCTAssertEqual(c, 1.0, accuracy: 1e-12)
    }

    func testCorrelationNegatedReturnsIsMinusOne() throws {
        // Returns A: +10%, -5%, +20%, -10%; B: the negation.
        let a = result([(0, 100), (1, 110), (2, Decimal(string: "104.5")!),
                        (3, Decimal(string: "125.4")!), (4, Decimal(string: "112.86")!)])
        let b = result([(0, 100), (1, 90), (2, Decimal(string: "94.5")!),
                        (3, Decimal(string: "75.6")!), (4, Decimal(string: "83.16")!)])
        let c = try XCTUnwrap(a.correlation(to: b))
        XCTAssertEqual(c, -1.0, accuracy: 1e-12)
    }

    func testCorrelationJoinsOnlyIdenticalTimestamps() throws {
        // Joined timestamps: 0, 2, 3, 4, 5. A@1 and B@7 are dropped.
        // Joined returns A: [+.1, -.1, +.1, +.1]; B: [+.1, +.1, -.1, +.1].
        // Deviations from mean .05: A [.05,-.15,.05,.05], B [.05,.05,-.15,.05]
        // cov ∝ -0.01, var ∝ 0.03 each => r = -1/3.
        let a = result([(0, 100), (1, 500), (2, 110), (3, 99),
                        (4, Decimal(string: "108.9")!), (5, Decimal(string: "119.79")!)])
        let b = result([(0, 100), (2, 110), (3, 121),
                        (4, Decimal(string: "108.9")!), (5, Decimal(string: "119.79")!), (7, 10)])
        let c = try XCTUnwrap(a.correlation(to: b))
        XCTAssertEqual(c, -1.0 / 3.0, accuracy: 1e-12)
        let reverse = try XCTUnwrap(b.correlation(to: a))
        XCTAssertEqual(reverse, -1.0 / 3.0, accuracy: 1e-12)
    }

    func testCorrelationNilWithFewerThanThreeOverlappingReturns() {
        let a = result([(0, 100), (1, 110), (2, 99), (3, 120)])
        let b = result([(1, 100), (2, 105), (3, 95), (4, 130)])
        // Overlap at 1, 2, 3 => only 2 returns.
        XCTAssertNil(a.correlation(to: b))
        XCTAssertNil(result([]).correlation(to: a))
        // No overlap at all.
        XCTAssertNil(a.correlation(to: result([(10, 1), (11, 2), (12, 3), (13, 4)])))
    }

    func testCorrelationNilWhenEitherSeriesHasZeroVariance() {
        let a = result([(0, 100), (1, 110), (2, 99), (3, 120)])
        let flat = result([(0, 100), (1, 100), (2, 100), (3, 100)])
        XCTAssertNil(a.correlation(to: flat))
        XCTAssertNil(flat.correlation(to: a))
    }
}
