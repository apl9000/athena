import XCTest
import AthenaCore
import AthenaData

/// Unreadable files and short rows in CSVCorporateActionSource (apl9000/hq#934).
final class CSVCorporateActionEdgeCaseTests: XCTestCase {
    private let sym = Symbol("AAA")
    private let utc = TimeZone(identifier: "UTC")!

    private func write(_ data: Data) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("athena-actions-\(UUID().uuidString).csv")
        try data.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func date(_ s: String) -> Date {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = utc
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)!
    }

    func test_nonUTF8File_yieldsNoActions() async throws {
        let url = try write(Data([0xFF, 0xFE, 0xC3, 0x28]))
        let source = CSVCorporateActionSource(path: url, timeZone: utc)
        let events = await source.actions(for: sym, on: date("2024-01-02"))
        XCTAssertTrue(events.isEmpty)
    }

    func test_shortRow_isSkipped_andLaterRowsStillParse() async throws {
        let csv = "date,symbol,type,value\n2024-01-02,AAA,split\n2024-01-02,AAA,split,2\n"
        let source = CSVCorporateActionSource(path: try write(Data(csv.utf8)), timeZone: utc)
        let events = await source.actions(for: sym, on: date("2024-01-02"))
        XCTAssertEqual(events.count, 1)
        guard case .split(let ratio)? = events.first?.action else {
            return XCTFail("expected a split, got \(String(describing: events.first))")
        }
        XCTAssertEqual(ratio, 2)
    }
}
