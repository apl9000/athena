import XCTest
import AthenaCore
import AthenaBacktest

/// Edge paths in BacktestResult statistics (apl9000/hq#934).
final class BacktestResultEdgeCaseTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    private func result(_ points: [(Int, Decimal)]) -> BacktestResult {
        let snaps = points.map { day, value in
            PortfolioSnapshot(timestamp: t0.addingTimeInterval(Double(day) * 86_400),
                              totalValue: .usd(value), cash: [.usd: value], positions: [:])
        }
        return BacktestResult(initialEquity: .usd(points.first?.1 ?? 0),
                              finalEquity: .usd(points.last?.1 ?? 0),
                              snapshots: snaps, fills: [])
    }

    func test_maxDrawdown_ignoresZeroEquityBeforeFirstPeak() {
        XCTAssertEqual(result([(0, 0), (1, 100), (2, 50)]).maxDrawdown, Decimal(string: "0.5"))
    }

    func test_maxDrawdown_allZeroEquity_isZero() {
        XCTAssertEqual(result([(0, 0), (1, 0)]).maxDrawdown, 0)
    }

    func test_correlation_duplicateTimestamp_usesLastValue() throws {
        let series: [(Int, Decimal)] = [(0, 100), (1, 110), (2, 105), (3, 120), (4, 118)]
        let withDuplicate = result([(0, 999)] + series)
        let corr = try XCTUnwrap(withDuplicate.correlation(to: result(series)))
        XCTAssertEqual(corr, 1, accuracy: 1e-12)
    }

    func test_correlation_skipsReturnFromZeroEquity() throws {
        let tail: [(Int, Decimal)] = [(1, 100), (2, 110), (3, 105), (4, 120), (5, 118)]
        let lhs = result([(0, 0)] + tail)
        let rhs = result([(0, 50)] + tail)
        let corr = try XCTUnwrap(lhs.correlation(to: rhs))
        XCTAssertEqual(corr, 1, accuracy: 1e-12)
    }
}
