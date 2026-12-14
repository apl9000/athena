import XCTest
@testable import AthenaCore

final class MarketDayCountTests: XCTestCase {
    private func easternMidnight(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar.date(from: DateComponents(year: year, month: month, day: day))!
    }

    private func washSaleDisallowance(sellOn sell: Date, rebuyOn rebuy: Date) async -> Decimal? {
        let portfolio = Portfolio(baseCurrency: .usd, initialCash: .usd(100_000))
        let regime = USWashSale()
        let symbol = Symbol("X")
        await portfolio.apply(
            Fill(orderId: UUID(), symbol: symbol, side: .buy, quantity: 100, price: 100,
                 commission: .usd(0), slippageBps: 0, filledAt: easternMidnight(2024, 1, 2)),
            taxRegime: regime)
        let provisional = await portfolio.apply(
            Fill(orderId: UUID(), symbol: symbol, side: .sell, quantity: 100, price: 90,
                 commission: .usd(0), slippageBps: 0, filledAt: sell),
            taxRegime: regime)
        await portfolio.apply(
            Fill(orderId: UUID(), symbol: symbol, side: .buy, quantity: 100, price: 90,
                 commission: .usd(0), slippageBps: 0, filledAt: rebuy),
            taxRegime: regime)
        let history = await portfolio.lotHistory
        let (adjusted, _) = regime.reconcileDisallowance(dispositions: provisional, lotHistory: history)
        return adjusted[0].washSaleDisallowed?.amount
    }

    func testDaysBetweenCountsCalendarDaysAcrossSpringForward() {
        XCTAssertEqual(daysBetween(easternMidnight(2024, 3, 1), easternMidnight(2024, 4, 1)), 31)
        XCTAssertEqual(daysBetween(easternMidnight(2024, 4, 1), easternMidnight(2024, 3, 1)), -31)
    }

    func testDaysBetweenCountsCalendarDaysAcrossFallBack() {
        XCTAssertEqual(daysBetween(easternMidnight(2024, 10, 15), easternMidnight(2024, 11, 14)), 30)
    }

    func testRebuyThirtyOneDaysAfterLossAcrossSpringForwardIsNotAWashSale() async {
        let disallowed = await washSaleDisallowance(
            sellOn: easternMidnight(2024, 3, 1), rebuyOn: easternMidnight(2024, 4, 1))
        XCTAssertNil(disallowed)
    }

    func testRebuyThirtyDaysAfterLossAcrossSpringForwardIsAWashSale() async {
        let disallowed = await washSaleDisallowance(
            sellOn: easternMidnight(2024, 3, 1), rebuyOn: easternMidnight(2024, 3, 31))
        XCTAssertEqual(disallowed, 1000)
    }

    func testHoldingPeriodOf366DaysAcrossSpringForwardIsLongTerm() {
        let period = HoldingPeriod.classify(
            openDate: easternMidnight(2023, 3, 12), closeDate: easternMidnight(2024, 3, 12))
        XCTAssertEqual(period, .longTerm)
    }

    func testHoldingPeriodOf365DaysIsShortTerm() {
        let period = HoldingPeriod.classify(
            openDate: easternMidnight(2023, 6, 1), closeDate: easternMidnight(2024, 5, 31))
        XCTAssertEqual(period, .shortTerm)
    }
}
