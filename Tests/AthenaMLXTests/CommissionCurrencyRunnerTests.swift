import XCTest
import AthenaCore
import AthenaBrokers
import AthenaBacktest
import AthenaSweep
@testable import AthenaMLX

// MARK: - Fixture

/// Long/flat fixture that both runners trade identically: long on bars
/// 0–2, flat from bar 3. Each runner buys at bar 1's open and sells at
/// bar 3's open. The event-driven path buys a fixed `quantity`. The
/// vectorized path buys all-in, and the cash is chosen so that all-in is
/// the same `quantity` with or without a 5-unit commission.
private struct HoldWindowFixture: Strategy, VectorizableStrategy {
    let symbol: Symbol
    let buyAt: Date
    let sellAt: Date
    let quantity: Decimal

    func signals(for bars: [Bar]) -> [Bool] {
        bars.map { $0.timestamp < sellAt }
    }

    func onBar(_ bar: Bar, context: StrategyContext) async throws {
        if bar.timestamp == buyAt {
            try await context.buy(symbol, quantity: quantity)
        } else if bar.timestamp == sellAt {
            let qty = await context.portfolio.position(for: symbol)?.quantity ?? 0
            if qty > 0 { try await context.sell(symbol, quantity: qty) }
        }
    }
}

private let symbol = Symbol("CCY")

/// Six bars, open == close: 100, 100, 110, 120, 120, 120.
private func fixtureBars() -> [Bar] {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let prices: [Decimal] = [100, 100, 110, 120, 120, 120]
    return prices.enumerated().map { i, p in
        Bar(symbol: symbol, timestamp: start.addingTimeInterval(Double(i) * 86_400),
            open: p, high: p + 1, low: p - 1, close: p, volume: 1_000_000)
    }
}

private func fixture(_ bars: [Bar]) -> HoldWindowFixture {
    // Long decided on bar 0 (fills bar 1), flat decided on bar 2 (fills bar 3).
    HoldWindowFixture(symbol: symbol, buyAt: bars[0].timestamp,
                      sellAt: bars[2].timestamp, quantity: 100)
}

private func config(
    _ bars: [Bar], cash: Money, commission: (any CommissionModel)? = nil
) -> BacktestConfig {
    if let commission {
        return BacktestConfig(startDate: bars.first!.timestamp, endDate: bars.last!.timestamp,
                              initialCash: cash, commission: commission, slippage: NoSlippage())
    }
    return BacktestConfig(startDate: bars.first!.timestamp, endDate: bars.last!.timestamp,
                          initialCash: cash, slippage: NoSlippage())
}

private enum Runner: CaseIterable {
    case engine, eventDriven, mlx

    func run(_ strategy: any Strategy, _ bars: [Bar], _ config: BacktestConfig)
        async throws -> BacktestResult {
        switch self {
        case .engine:
            return try await BacktestEngine(config: config, strategy: strategy, bars: bars).run()
        case .eventDriven:
            return try await EventDrivenRunner().run(strategy: strategy, bars: bars, config: config)
        case .mlx:
            return try await MLXBacktestRunner().run(strategy: strategy, bars: bars, config: config)
        }
    }
}

// MARK: - Tests

/// A non-zero commission in a currency other than the portfolio's base
/// currency throws the same typed error from every runner
/// (apl9000/hq#935).
final class CommissionCurrencyRunnerTests: XCTestCase {

    private func assertMismatch(
        cash: Money, commission: any CommissionModel, expected: Currency,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let bars = fixtureBars()
        let cfg = config(bars, cash: cash, commission: commission)
        for runner in Runner.allCases {
            do {
                _ = try await runner.run(fixture(bars), bars, cfg)
                XCTFail("\(runner): expected commissionCurrencyMismatch", file: file, line: line)
            } catch let error as BrokerError {
                XCTAssertEqual(
                    error, .commissionCurrencyMismatch(commission: expected, base: cash.currency),
                    "\(runner)", file: file, line: line
                )
            } catch {
                XCTFail("\(runner): unexpected error \(error)", file: file, line: line)
            }
        }
    }

    func testFixedCADCommissionOnUSDThrowsFromEveryRunner() async {
        await assertMismatch(cash: .usd(10_050), commission: FixedCommission(amount: 5),
                             expected: .cad)
    }

    func testQuestradeCommissionOnUSDThrowsFromEveryRunner() async {
        await assertMismatch(cash: .usd(10_050), commission: QuestradeStockCommission(),
                             expected: .cad)
    }

    func testPerShareUSDCommissionOnCADThrowsFromEveryRunner() async {
        await assertMismatch(cash: .cad(10_050), commission: PerShareCommission(),
                             expected: .usd)
    }

    func testMatchingCommissionReducesEquityByFivePerFillOnBothRunners() async throws {
        let bars = fixtureBars()
        let cash = Money.usd(10_050)
        for runner in Runner.allCases {
            let free = try await runner.run(fixture(bars), bars, config(bars, cash: cash))
            let charged = try await runner.run(
                fixture(bars), bars,
                config(bars, cash: cash, commission: FixedCommission(amount: 5, currency: .usd))
            )
            XCTAssertEqual(charged.fills.count, 2, "\(runner)")
            XCTAssertEqual(
                charged.finalEquity.amount,
                free.finalEquity.amount - 5 * Decimal(charged.fills.count),
                "\(runner)"
            )
            // 10_050 + 100 × (120 − 100) − 2 × 5
            XCTAssertEqual(charged.finalEquity, .usd(12_040), "\(runner)")
        }
    }

    func testDefaultCommissionIsFreeInBaseCurrency() async throws {
        let bars = fixtureBars()
        for cash in [Money.usd(10_050), .cad(10_050)] {
            let cfg = config(bars, cash: cash)
            for runner in Runner.allCases {
                let result = try await runner.run(fixture(bars), bars, cfg)
                XCTAssertEqual(result.fills.count, 2, "\(runner)")
                XCTAssertEqual(result.fills.map(\.commission),
                               [Money(0, cash.currency), Money(0, cash.currency)], "\(runner)")
                XCTAssertEqual(result.finalEquity, Money(12_050, cash.currency), "\(runner)")
            }
        }
    }

    func testZeroCommissionInOtherCurrencyStillRuns() async throws {
        let bars = fixtureBars()
        let cfg = config(bars, cash: .usd(10_050), commission: FreeCommission())
        for runner in Runner.allCases {
            let result = try await runner.run(fixture(bars), bars, cfg)
            XCTAssertEqual(result.fills.count, 2, "\(runner)")
            XCTAssertEqual(result.finalEquity, .usd(12_050), "\(runner)")
        }
    }

    func testSweepWithMismatchedCommissionYieldsFailureCells() async {
        let bars = fixtureBars()
        let cfg = config(bars, cash: .usd(10_050), commission: FixedCommission(amount: 5))
        let space = ParameterSpace.grid([.ints("qty", [10, 20])])
        let factory = ClosureStrategyFactory { params in
            HoldWindowFixture(symbol: symbol, buyAt: bars[0].timestamp,
                              sellAt: bars[2].timestamp,
                              quantity: Decimal(params.int("qty") ?? 0))
        }
        let runners: [any BacktestRunner] = [EventDrivenRunner(), MLXBacktestRunner()]
        for runner in runners {
            let results = await Sweep(factory: factory, runner: runner, bars: bars,
                                      config: cfg, space: space).run()
            XCTAssertEqual(results.count, 2)
            for r in results {
                guard case .failure(let error) = r.outcome else {
                    XCTFail("expected failure for \(r.params)"); continue
                }
                XCTAssertTrue(error.message.contains("commissionCurrencyMismatch"), error.message)
            }
        }
    }
}
