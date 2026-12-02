import XCTest

/// Asserts two optional Sharpe ratios agree: both `nil` (undefined), or both
/// non-`nil` and within `accuracy` of each other.
func assertSharpeEqual(
    _ lhs: Double?,
    _ rhs: Double?,
    accuracy: Double,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    switch (lhs, rhs) {
    case (nil, nil):
        return
    case let (l?, r?):
        XCTAssertEqual(l, r, accuracy: accuracy, message(), file: file, line: line)
    default:
        XCTFail(
            "Sharpe definedness mismatch: \(String(describing: lhs)) vs \(String(describing: rhs)). \(message())",
            file: file, line: line
        )
    }
}
