import XCTest
import AthenaCore
@testable import AthenaData

/// Header-based CSV parsing and `PriceBasis` support (apl9000/hq#847).
final class CSVPriceBasisTests: XCTestCase {

    private let symbol = Symbol("SPY")
    private let from = Date(timeIntervalSince1970: 0)
    private let to = Date(timeIntervalSince1970: 9_999_999_999)

    private var yahooFixture: URL {
        get throws {
            try XCTUnwrap(Bundle.module.url(
                forResource: "yahoo-7col", withExtension: "csv", subdirectory: "Fixtures"
            ))
        }
    }

    private func writeTempCSV(_ contents: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("athena-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("test.csv")
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func load(_ url: URL, prices: PriceBasis = .raw) async throws -> [Bar] {
        try await CSVDataSource(path: url, symbol: symbol, prices: prices)
            .bars(for: symbol, from: from, to: to)
    }

    private func assertMissingColumn(
        _ url: URL, prices: PriceBasis = .raw, expected: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await load(url, prices: prices)
            XCTFail("Expected missingColumn(\(expected))", file: file, line: line)
        } catch DataSourceError.missingColumn(let name) {
            XCTAssertEqual(name, expected, file: file, line: line)
        } catch {
            XCTFail("Wrong error: \(error)", file: file, line: line)
        }
    }

    func testSixColumnFileIsUnchangedAndRaw() async throws {
        let url = try writeTempCSV("""
        Date,Open,High,Low,Close,Volume
        2024-01-02,100.00,101.00,99.50,100.50,1000000
        """)
        let bars = try await load(url)
        XCTAssertEqual(bars.count, 1)
        XCTAssertEqual(bars[0].open, 100)
        XCTAssertEqual(bars[0].high, 101)
        XCTAssertEqual(bars[0].low, Decimal(string: "99.5"))
        XCTAssertEqual(bars[0].close, Decimal(string: "100.5"))
        XCTAssertEqual(bars[0].volume, 1_000_000)
        XCTAssertEqual(bars[0].priceBasis, .raw)
    }

    func testDefaultPricesIsRaw() throws {
        let source = CSVDataSource(path: URL(fileURLWithPath: "/dev/null"), symbol: symbol)
        XCTAssertEqual(source.prices, .raw)
    }

    func testYahooSevenColumnRawModeIgnoresAdjClose() async throws {
        let bars = try await load(try yahooFixture, prices: .raw)
        XCTAssertEqual(bars.count, 3)
        XCTAssertEqual(bars.map(\.open), [100, 200, 40])
        XCTAssertEqual(bars.map(\.high), [110, 220, 44])
        XCTAssertEqual(bars.map(\.low), [90, 180, 36])
        XCTAssertEqual(bars.map(\.close), [100, 200, 40])
        XCTAssertEqual(bars.map(\.volume), [1000, 2000, 3000])
        XCTAssertTrue(bars.allSatisfy { $0.priceBasis == .raw })
    }

    func testYahooSevenColumnAdjustedModeScalesOHLC() async throws {
        // Hand-computed: f = AdjClose / Close
        //   row 1: f = 50/100  = 0.5  → O 50,  H 55,  L 45,  C 50
        //   row 2: f = 150/200 = 0.75 → O 150, H 165, L 135, C 150
        //   row 3: f = 40/40   = 1    → O 40,  H 44,  L 36,  C 40
        let bars = try await load(try yahooFixture, prices: .adjusted)
        XCTAssertEqual(bars.count, 3)
        XCTAssertEqual(bars.map(\.open), [50, 150, 40])
        XCTAssertEqual(bars.map(\.high), [55, 165, 44])
        XCTAssertEqual(bars.map(\.low), [45, 135, 36])
        XCTAssertEqual(bars.map(\.close), [50, 150, 40])
        XCTAssertEqual(bars.map(\.volume), [1000, 2000, 3000])  // volume untouched
        XCTAssertTrue(bars.allSatisfy { $0.priceBasis == .adjusted })
    }

    func testReorderedColumnsAndCaseInsensitiveHeader() async throws {
        let url = try writeTempCSV("""
         volume , CLOSE ,adj close,low,High,open,date
        1000,100,80,90,110,95,2024-01-02
        """)
        let raw = try await load(url)
        XCTAssertEqual(raw.count, 1)
        XCTAssertEqual(raw[0].open, 95)
        XCTAssertEqual(raw[0].high, 110)
        XCTAssertEqual(raw[0].low, 90)
        XCTAssertEqual(raw[0].close, 100)
        XCTAssertEqual(raw[0].volume, 1000)

        let adjusted = try await load(url, prices: .adjusted)
        XCTAssertEqual(adjusted[0].open, 76)    // 95 × 0.8
        XCTAssertEqual(adjusted[0].high, 88)    // 110 × 0.8
        XCTAssertEqual(adjusted[0].low, 72)     // 90 × 0.8
        XCTAssertEqual(adjusted[0].close, 80)
        XCTAssertEqual(adjusted[0].priceBasis, .adjusted)
    }

    func testMissingRequiredColumnThrows() async throws {
        let url = try writeTempCSV("""
        Date,Open,High,Low,Volume
        2024-01-02,100,101,99,1000
        """)
        await assertMissingColumn(url, expected: "Close")
    }

    func testAdjustedModeWithoutAdjCloseThrows() async throws {
        let url = try writeTempCSV("""
        Date,Open,High,Low,Close,Volume
        2024-01-02,100,101,99,100,1000
        """)
        await assertMissingColumn(url, prices: .adjusted, expected: "Adj Close")
    }

    func testAdjustedModeZeroCloseThrowsMalformedRow() async throws {
        let url = try writeTempCSV("""
        Date,Open,High,Low,Close,Adj Close,Volume
        2024-01-02,100,101,99,100,50,1000
        2024-01-03,1,1,0,0,0,1000
        """)
        do {
            _ = try await load(url, prices: .adjusted)
            XCTFail("Expected malformedRow")
        } catch DataSourceError.malformedRow(let row) {
            XCTAssertEqual(row, 3)
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }

    func testAdjustedModeUnparsableAdjCloseThrowsMalformedRow() async throws {
        let url = try writeTempCSV("""
        Date,Open,High,Low,Close,Adj Close,Volume
        2024-01-02,100,101,99,100,null,1000
        """)
        do {
            _ = try await load(url, prices: .adjusted)
            XCTFail("Expected malformedRow")
        } catch DataSourceError.malformedRow(let row) {
            XCTAssertEqual(row, 2)
        } catch {
            XCTFail("Wrong error: \(error)")
        }
    }
}
