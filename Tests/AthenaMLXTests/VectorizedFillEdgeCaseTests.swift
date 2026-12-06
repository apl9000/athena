import XCTest
import AthenaCore
import AthenaBrokers
import AthenaBacktest
@testable import AthenaMLX

/// Entry-sizing guards and zero-open fills in VectorizedFillSimulator,
/// plus the empty-range MLX run (apl9000/hq#934).
final class VectorizedFillEdgeCaseTests: XCTestCase {
    private let sym = Symbol("AAA")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// Slippage model driven by a closure of (referencePrice, quantity).
    private struct ScriptedSlippage: SlippageModel {
        let price: @Sendable (Decimal, Decimal) -> Decimal
        func fillPrice(referencePrice: Decimal, order: Order, bar: Bar) -> Decimal {
            price(referencePrice, order.quantity)
        }
    }

    /// Commission model driven by a closure of the order quantity.
    private struct ScriptedCommission: CommissionModel {
        let fee: @Sendable (Decimal) -> Decimal
        func commission(for order: Order, fillPrice: Decimal) -> Money {
            .usd(fee(order.quantity))
        }
    }

    private func bars(opens: [Decimal]) -> [Bar] {
        opens.enumerated().map { i, open in
            Bar(symbol: sym, timestamp: t0.addingTimeInterval(Double(i) * 86_400),
                open: open, high: open, low: open, close: open, volume: 1_000_000)
        }
    }

    /// Signals "long" on bar 0, so the simulator tries to buy at bar 1's open.
    private func simulateEntry(
        cash: Decimal,
        opens: [Decimal] = [100, 100],
        commission: any CommissionModel = FreeCommission(currency: .usd),
        slippage: any SlippageModel = NoSlippage()
    ) throws -> VectorizedFillSimulator.SimulationResult {
        let b = bars(opens: opens)
        return try VectorizedFillSimulator().simulate(
            symbol: sym, signals: Array(repeating: true, count: b.count), bars: b,
            initialCash: .usd(cash), commission: commission, slippage: slippage)
    }

    func test_noCash_noEntry() throws {
        let r = try simulateEntry(cash: 0)
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(0))
    }

    func test_zeroOpenPrice_noEntry() throws {
        let r = try simulateEntry(cash: 1_000, opens: [100, 0])
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(1_000))
    }

    func test_cashBelowOneShare_noEntry() throws {
        let r = try simulateEntry(cash: 50)
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(50))
    }

    func test_slippageQuotingNonPositivePriceForFullSize_noEntry() throws {
        let slippage = ScriptedSlippage { ref, qty in qty > 1 ? 0 : ref }
        let r = try simulateEntry(cash: 1_000, slippage: slippage)
        XCTAssertTrue(r.fills.isEmpty)
    }

    func test_commissionEatingAllCash_noEntry() throws {
        let r = try simulateEntry(cash: 1_000, commission: FixedCommission(amount: 1_000, currency: .usd))
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(1_000))
    }

    func test_cashAfterCommissionBelowOneShare_noEntry() throws {
        let r = try simulateEntry(cash: 150, commission: FixedCommission(amount: 60, currency: .usd))
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(150))
    }

    func test_tieredCommissionMakingResizedOrderUnaffordable_noEntry() throws {
        // 10 shares cost 1; resized to 9 shares the fee jumps to 500,
        // so 9 × 100 + 500 exceeds the 1,000 cash.
        let commission = ScriptedCommission { qty in qty >= 10 ? 1 : 500 }
        let r = try simulateEntry(cash: 1_000, commission: commission)
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(1_000))
    }

    func test_zeroOpen_withPositiveQuotedPrice_reportsZeroSlippageBps() throws {
        // Long on bar 0, flat on bar 1: buy at bar 1's open, sell at bar 2's.
        let b = bars(opens: [100, 0, 0])
        let r = try VectorizedFillSimulator().simulate(
            symbol: sym, signals: [true, false, false], bars: b, initialCash: .usd(100),
            commission: FreeCommission(currency: .usd),
            slippage: ScriptedSlippage { _, _ in 10 })
        XCTAssertEqual(r.fills.map(\.side), [.buy, .sell])
        XCTAssertEqual(r.fills.map(\.quantity), [10, 10])
        XCTAssertEqual(r.fills.map(\.slippageBps), [0, 0])
        XCTAssertEqual(r.finalEquity, .usd(100))
    }

    private struct AlwaysLong: Strategy, VectorizableStrategy {
        func onBar(_ bar: Bar, context: StrategyContext) async throws {}
        func signals(for bars: [Bar]) -> [Bool] { bars.map { _ in true } }
    }

    func test_mlxRun_noBarsInRange_keepsInitialCash() async throws {
        let b = bars(opens: [100, 101, 102])
        let config = BacktestConfig(
            startDate: t0.addingTimeInterval(-10 * 86_400),
            endDate: t0.addingTimeInterval(-5 * 86_400),
            initialCash: .usd(1_000))
        let r = try await MLXBacktestRunner().run(strategy: AlwaysLong(), bars: b, config: config)
        XCTAssertTrue(r.fills.isEmpty)
        XCTAssertTrue(r.snapshots.isEmpty)
        XCTAssertEqual(r.finalEquity, .usd(1_000))
    }
}
