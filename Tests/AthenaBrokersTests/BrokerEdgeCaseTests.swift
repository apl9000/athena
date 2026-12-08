import XCTest
import AthenaCore
@testable import AthenaBrokers

/// Untriggered stops, stop-limit gaps and zero-size impact (apl9000/hq#934).
final class BrokerEdgeCaseTests: XCTestCase {
    private let sym = Symbol("AAA")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func bar(open: Decimal, high: Decimal, low: Decimal) -> Bar {
        Bar(symbol: sym, timestamp: t0, open: open, high: high, low: low, close: open, volume: 1_000)
    }

    func test_sellStop_notTriggeredWhenLowStaysAboveStop() {
        XCTAssertNil(SimulatedBroker.stopTriggerRef(
            side: .sell, stopPrice: 90, bar: bar(open: 100, high: 105, low: 95)))
    }

    func test_buyStopLimit_notTriggeredWhenHighStaysBelowStop() {
        XCTAssertNil(SimulatedBroker.stopLimitFillPrice(
            side: .buy, stop: 110, limit: 112, bar: bar(open: 100, high: 105, low: 95)))
    }

    func test_sellStopLimit_notTriggeredWhenLowStaysAboveStop() {
        XCTAssertNil(SimulatedBroker.stopLimitFillPrice(
            side: .sell, stop: 90, limit: 88, bar: bar(open: 100, high: 105, low: 95)))
    }

    func test_sellStopLimit_gapIntoTriggerZone_fillsAtOpen() {
        XCTAssertEqual(SimulatedBroker.stopLimitFillPrice(
            side: .sell, stop: 90, limit: 85, bar: bar(open: 88, high: 89, low: 80)), 88)
    }

    func test_sellStopLimit_triggeredButNeverBackToLimit_doesNotFill() {
        // Opens above the stop, trades through it, but never rises to the limit.
        XCTAssertNil(SimulatedBroker.stopLimitFillPrice(
            side: .sell, stop: 90, limit: 95, bar: bar(open: 100, high: 94, low: 85)))
    }

    func test_sellStopLimit_triggeredAndBackAtLimit_fillsAtLimit() {
        XCTAssertEqual(SimulatedBroker.stopLimitFillPrice(
            side: .sell, stop: 90, limit: 92, bar: bar(open: 95, high: 96, low: 85)), 92)
    }

    func test_volumeImpact_zeroQuantity_chargesBaseSpreadOnly() {
        let order = Order(symbol: sym, side: .buy, quantity: 0, createdAt: t0)
        let price = VolumeImpactSlippage(baseBps: 10, impactFactor: 50)
            .fillPrice(referencePrice: 100, order: order, bar: bar(open: 100, high: 100, low: 100))
        XCTAssertEqual(price, Decimal(string: "100.1"))
    }

    func test_marketFill_atZeroOpen_reportsZeroSlippageBps() async throws {
        let portfolio = Portfolio(baseCurrency: .usd, initialCash: .usd(1_000))
        let broker = SimulatedBroker(portfolio: portfolio, slippageModel: NoSlippage())
        _ = try await broker.submit(Order(symbol: sym, side: .buy, quantity: 1, createdAt: t0))
        let fills = try await broker.processBarOpen(bar(open: 0, high: 1, low: 0))
        XCTAssertEqual(fills.count, 1)
        XCTAssertEqual(fills.first?.price, 0)
        XCTAssertEqual(fills.first?.slippageBps, 0)
    }
}
