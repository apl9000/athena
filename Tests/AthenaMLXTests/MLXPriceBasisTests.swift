import XCTest
import AthenaCore
import AthenaBacktest
import AthenaSweep
@testable import AthenaMLX

/// `MLXBacktestRunner` must reject adjusted bars combined with a real
/// `CorporateActionSource` exactly as `EventDrivenRunner` does (apl9000/hq#847).
final class MLXPriceBasisTests: XCTestCase {

    private struct AlwaysLong: Strategy, VectorizableStrategy {
        func onBar(_ bar: Bar, context: StrategyContext) async throws {}
        func signals(for bars: [Bar]) -> [Bool] { bars.map { _ in true } }
    }

    private struct DividendEverywhere: CorporateActionSource {
        func actions(for symbol: Symbol, on date: Date) async -> [CorporateActionEvent] {
            [CorporateActionEvent(symbol: symbol, exDate: date,
                                  action: .cashDividend(perShare: .usd(1)))]
        }
    }

    private func bars(_ basis: PriceBasis) -> [Bar] {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        return (0..<5).map { i in
            Bar(symbol: Symbol("T"), timestamp: start.addingTimeInterval(Double(i) * 86_400),
                open: 100, high: 101, low: 99, close: 100,
                volume: 1_000, priceBasis: basis)
        }
    }

    private func config(_ bars: [Bar], actions: any CorporateActionSource) -> BacktestConfig {
        BacktestConfig(startDate: bars.first!.timestamp, endDate: bars.last!.timestamp,
                       initialCash: .usd(10_000), corporateActions: actions)
    }

    func testMLXRunnerRejectsAdjustedBarsWithCorporateActions() async throws {
        let bs = bars(.adjusted)
        let cfg = config(bs, actions: DividendEverywhere())
        var mlxError: BacktestError?
        var eventError: BacktestError?
        do {
            _ = try await MLXBacktestRunner().run(strategy: AlwaysLong(), bars: bs, config: cfg)
        } catch let e as BacktestError { mlxError = e }
        do {
            _ = try await EventDrivenRunner().run(strategy: AlwaysLong(), bars: bs, config: cfg)
        } catch let e as BacktestError { eventError = e }
        XCTAssertEqual(mlxError, .adjustedBarsWithCorporateActions(symbols: [Symbol("T")]))
        XCTAssertEqual(mlxError, eventError)
    }

    func testMLXRunnerAcceptsAdjustedBarsWithNoCorporateActions() async throws {
        let bs = bars(.adjusted)
        let result = try await MLXBacktestRunner().run(
            strategy: AlwaysLong(), bars: bs, config: config(bs, actions: NoCorporateActions())
        )
        XCTAssertEqual(result.snapshots.count, 5)
    }

    func testMLXRunnerAcceptsRawBarsWithCorporateActions() async throws {
        let bs = bars(.raw)
        let result = try await MLXBacktestRunner().run(
            strategy: AlwaysLong(), bars: bs, config: config(bs, actions: DividendEverywhere())
        )
        XCTAssertEqual(result.snapshots.count, 5)
    }
}
