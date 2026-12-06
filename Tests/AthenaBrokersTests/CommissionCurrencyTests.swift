import XCTest
import AthenaCore
@testable import AthenaBrokers

/// A non-zero commission in a currency other than the portfolio's base
/// currency is an error; a zero commission in any currency is allowed
/// (apl9000/hq#935).
final class CommissionCurrencyTests: XCTestCase {

    private func buy(_ qty: Decimal = 10) -> Order {
        Order(symbol: Symbol("SPY"), side: .buy, quantity: qty, type: .market, createdAt: Date())
    }

    private func bar(open: Decimal = 100) -> Bar {
        Bar(symbol: Symbol("SPY"), timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            open: open, high: open + 1, low: open - 1, close: open, volume: 1_000_000)
    }

    private func fillOnce(
        base: Currency, commission: (any CommissionModel)?
    ) async throws -> (Portfolio, [Fill]) {
        let portfolio = Portfolio(baseCurrency: base, initialCash: Money(10_000, base))
        let broker = commission.map {
            SimulatedBroker(portfolio: portfolio, commissionModel: $0, slippageModel: NoSlippage())
        } ?? SimulatedBroker(portfolio: portfolio, slippageModel: NoSlippage())
        _ = try await broker.submit(buy())
        let fills = try await broker.processBarOpen(bar())
        return (portfolio, fills)
    }

    private func assertMismatch(
        base: Currency, commission: any CommissionModel, expected: Currency,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        let portfolio = Portfolio(baseCurrency: base, initialCash: Money(10_000, base))
        let broker = SimulatedBroker(portfolio: portfolio, commissionModel: commission,
                                     slippageModel: NoSlippage())
        do {
            _ = try await broker.submit(buy())
            _ = try await broker.processBarOpen(bar())
            XCTFail("expected commissionCurrencyMismatch", file: file, line: line)
        } catch let error as BrokerError {
            XCTAssertEqual(error, .commissionCurrencyMismatch(commission: expected, base: base),
                           file: file, line: line)
        } catch {
            XCTFail("unexpected error \(error)", file: file, line: line)
        }
        // The fill is not booked.
        let pos = await portfolio.position(for: Symbol("SPY"))
        XCTAssertNil(pos, file: file, line: line)
        let fills = await portfolio.fills
        XCTAssertTrue(fills.isEmpty, file: file, line: line)
        let cash = await portfolio.cashBalance(in: base)
        XCTAssertEqual(cash, Money(10_000, base), file: file, line: line)
    }

    func testFixedCADCommissionOnUSDPortfolioThrows() async {
        await assertMismatch(base: .usd, commission: FixedCommission(amount: 5), expected: .cad)
    }

    func testQuestradeCommissionOnUSDPortfolioThrows() async {
        await assertMismatch(base: .usd, commission: QuestradeStockCommission(), expected: .cad)
    }

    func testPerShareUSDCommissionOnCADPortfolioThrows() async {
        await assertMismatch(base: .cad, commission: PerShareCommission(), expected: .usd)
    }

    func testZeroCommissionInOtherCurrencyIsAllowed() async throws {
        let (portfolio, fills) = try await fillOnce(base: .usd, commission: FreeCommission())
        XCTAssertEqual(fills.count, 1)
        let cash = await portfolio.cashBalance(in: .usd)
        XCTAssertEqual(cash, .usd(9_000))
    }

    func testMatchingCommissionIsCharged() async throws {
        let (portfolio, fills) = try await fillOnce(
            base: .usd, commission: FixedCommission(amount: 5, currency: .usd)
        )
        XCTAssertEqual(fills.first?.commission, .usd(5))
        let cash = await portfolio.cashBalance(in: .usd)
        XCTAssertEqual(cash, .usd(8_995))
    }

    func testDefaultCommissionIsFreeInBaseCurrency() async throws {
        for base in [Currency.usd, .cad] {
            let (_, fills) = try await fillOnce(base: base, commission: nil)
            XCTAssertEqual(fills.first?.commission, Money(0, base))
        }
    }
}
