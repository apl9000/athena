import XCTest
@testable import AthenaCore

/// Edge and error paths in the portfolio, clocks and tax regimes
/// (apl9000/hq#934).
final class PortfolioEdgeCaseTests: XCTestCase {
    private let sym = Symbol("AAA")
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func buy(_ qty: Decimal, at price: Decimal, side: Side = .buy) -> Fill {
        Fill(orderId: UUID(), symbol: sym, side: side, quantity: qty, price: price,
             commission: .cad(0), slippageBps: 0, filledAt: t0)
    }

    func test_cashBalance_inUnheldCurrency_isZeroInThatCurrency() async {
        let p = Portfolio(baseCurrency: .cad, initialCash: .cad(1_000))
        let usd = await p.cashBalance(in: .usd)
        XCTAssertEqual(usd, Money(0, .usd))
        let cad = await p.cashBalance(in: .cad)
        XCTAssertEqual(cad, .cad(1_000))
    }

    func test_cashDividend_inForeignCurrency_opensThatCashBalance() async {
        let p = Portfolio(baseCurrency: .cad, initialCash: .cad(1_000))
        await p.apply(buy(10, at: 10))
        await p.applyCashDividend(symbol: sym, perShare: .usd(Decimal(string: "0.5")!))
        let usd = await p.cashBalance(in: .usd)
        XCTAssertEqual(usd, .usd(5))
        let cad = await p.cashBalance(in: .cad)
        XCTAssertEqual(cad, .cad(900))
    }

    func test_snapshot_positionWithoutMark_isLeftOutOfTotal() async {
        let p = Portfolio(baseCurrency: .cad, initialCash: .cad(1_000))
        await p.apply(buy(10, at: 10))
        let snap = await p.snapshot(at: t0, marks: [:])
        XCTAssertEqual(snap.totalValue, .cad(900))
        XCTAssertEqual(snap.positions[sym], 10)
    }

    func test_shortSale_withTaxRegime_andNoLots_hasNoDispositions() async {
        let p = Portfolio(baseCurrency: .cad, initialCash: .cad(1_000))
        let dispositions = await p.apply(buy(5, at: 10, side: .sell), taxRegime: USWashSale())
        XCTAssertEqual(dispositions, [])
        let qty = await p.position(for: sym)?.quantity
        XCTAssertEqual(qty, -5)
        let cad = await p.cashBalance(in: .cad)
        XCTAssertEqual(cad, .cad(1_050))
    }

    func test_systemClock_sleep_waitsUntilFutureDate() async throws {
        let start = Date()
        try await SystemClock().sleep(until: start.addingTimeInterval(0.05))
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.04)
    }

    func test_systemClock_sleep_returnsAtOnceForPastDate() async throws {
        let start = Date()
        try await SystemClock().sleep(until: start.addingTimeInterval(-60))
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }
}

final class TaxRegimeEdgeCaseTests: XCTestCase {
    private let aaa = Symbol("AAA")
    private let bbb = Symbol("BBB")
    private let jan1 = Date(timeIntervalSince1970: 1_704_067_200)  // 2024-01-01 UTC

    private func day(_ n: Int) -> Date { jan1.addingTimeInterval(Double(n) * 86_400) }

    private func sell(_ qty: Decimal, at price: Decimal, on date: Date) -> Fill {
        Fill(orderId: UUID(), symbol: aaa, side: .sell, quantity: qty, price: price,
             commission: .usd(0), slippageBps: 0, filledAt: date)
    }

    private func loss(_ pnl: Decimal, closedOn close: Date) -> Disposition {
        Disposition(symbol: aaa, openDate: jan1, closeDate: close, quantity: 10,
                    proceeds: .usd(100 + pnl), costBasis: .usd(100),
                    realizedPnL: .usd(pnl), holdingPeriod: .shortTerm)
    }

    func test_noTaxes_dispose_returnsNothingAndKeepsLots() {
        let lots = [TaxLot(symbol: aaa, openDate: jan1, quantity: 10, costBasis: 10)]
        var mutable = lots
        XCTAssertEqual(NoTaxes().dispose(fill: sell(5, at: 12, on: day(5)), lots: &mutable), [])
        XCTAssertEqual(mutable, lots)
    }

    func test_canadianACB_dispose_withNoLots_returnsNothing() {
        var lots: [TaxLot] = []
        XCTAssertEqual(CanadianACB().dispose(fill: sell(5, at: 12, on: day(5)), lots: &lots), [])
    }

    func test_usWashSale_dispose_skipsEmptyLots() {
        let empty = TaxLot(symbol: aaa, openDate: jan1, quantity: 0, costBasis: 5)
        let held = TaxLot(symbol: aaa, openDate: day(2), quantity: 10, costBasis: 10)
        var lots = [empty, held]
        let d = USWashSale().dispose(fill: sell(5, at: 12, on: day(5)), lots: &lots)
        XCTAssertEqual(d.count, 1)
        XCTAssertEqual(d.first?.openDate, day(2))
        XCTAssertEqual(d.first?.costBasis, .usd(50))
        XCTAssertEqual(d.first?.realizedPnL, .usd(10))
        XCTAssertEqual(lots.map(\.quantity), [0, 5])
    }

    func test_summarize_totalsDisallowedLoss_andDeductsOnlyTheRest() {
        var d = loss(-100, closedOn: day(10))
        d.washSaleDisallowed = .usd(40)
        let summary = TaxYearSummary.summarize([d])
        XCTAssertEqual(summary.count, 1)
        XCTAssertEqual(summary.first?.washSaleDisallowed, 40)
        // Only the allowed part of the loss is deductible.
        XCTAssertEqual(summary.first?.grossLoss, -60)
    }

    /// Two losses compete for replacement lots. The earlier close claims
    /// the first replacement in full, so the later one must skip it, skip
    /// the other symbol's lot, and take the next replacement.
    func test_reconcile_earlierLossClaimsReplacementFirst() {
        let original = TaxLot(symbol: aaa, openDate: jan1, quantity: 10, costBasis: 10)
        let otherSymbol = TaxLot(symbol: bbb, openDate: day(19), quantity: 10, costBasis: 8)
        let first = TaxLot(symbol: aaa, openDate: day(19), quantity: 10, costBasis: 8)
        let second = TaxLot(symbol: aaa, openDate: day(24), quantity: 10, costBasis: 8)
        // Listed later-close first, to show processing is chronological.
        let later = loss(-30, closedOn: day(15))
        let earlier = loss(-20, closedOn: day(14))

        let (dispositions, lots) = USWashSale().reconcileDisallowance(
            dispositions: [later, earlier],
            lotHistory: [original, otherSymbol, first, second]
        )

        XCTAssertEqual(dispositions[1].washSaleDisallowed, .usd(20))
        XCTAssertEqual(dispositions[0].washSaleDisallowed, .usd(30))
        let byId = Dictionary(uniqueKeysWithValues: lots.map { ($0.id, $0) })
        XCTAssertEqual(byId[original.id]?.costBasis, 10)
        XCTAssertEqual(byId[otherSymbol.id]?.costBasis, 8)
        XCTAssertEqual(byId[first.id]?.costBasis, 10)   // 8 + 20/10
        XCTAssertEqual(byId[second.id]?.costBasis, 11)  // 8 + 30/10
        XCTAssertEqual(lots.count, 4)
    }
}
