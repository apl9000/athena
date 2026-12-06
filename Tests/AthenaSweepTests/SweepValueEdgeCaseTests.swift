import XCTest
import AthenaCore
import AthenaBacktest
@testable import AthenaSweep

/// Value conversions, descriptions and RNG seeding (apl9000/hq#934).
final class SweepValueEdgeCaseTests: XCTestCase {
    func test_conversions_returnNilForIncompatibleStorage() {
        let s = AnySendableValue("x")
        XCTAssertNil(s.asInt)
        XCTAssertNil(s.asDouble)
        XCTAssertNil(s.asDecimal)
        XCTAssertNil(s.asBool)
        XCTAssertNil(AnySendableValue(true).asString)
        XCTAssertNil(AnySendableValue(1).asBool)
    }

    func test_conversions_widenNumericStorage() {
        XCTAssertEqual(AnySendableValue(1.5).asDecimal, Decimal(string: "1.5"))
        XCTAssertEqual(AnySendableValue(2).asDouble, 2)
        XCTAssertEqual(AnySendableValue(true).asBool, true)
        XCTAssertEqual(AnySendableValue("x").asString, "x")
    }

    func test_descriptions_renderEachStorageKind() {
        XCTAssertEqual(AnySendableValue(3).description, "3")
        XCTAssertEqual(AnySendableValue(0.5).description, "0.5")
        XCTAssertEqual(AnySendableValue(Decimal(string: "1.25")!).description, "1.25")
        XCTAssertEqual(AnySendableValue("ema").description, "\"ema\"")
        XCTAssertEqual(AnySendableValue(false).description, "false")
    }

    func test_parameterSet_description_isSortedByKey() {
        let set = ParameterSet(["slow": AnySendableValue(30), "fast": AnySendableValue(10),
                                "kind": AnySendableValue("sma")])
        XCTAssertEqual(set.description, "{fast=10, kind=\"sma\", slow=30}")
        XCTAssertEqual(ParameterSet([:]).description, "{}")
    }

    func test_doubleAndDecimalAxes_wrapEachValue() {
        let d = ParameterAxis.doubles("x", [0.1, 0.2])
        XCTAssertEqual(d.name, "x")
        XCTAssertEqual(d.values.map(\.asDouble), [0.1, 0.2])
        let m = ParameterAxis.decimals("y", [1, 2])
        XCTAssertEqual(m.values.map(\.asDecimal), [1, 2])
    }

    func test_failedCell_hasNoBacktest_andDescribesItsError() {
        let error = SweepError("fast must be < slow")
        let result = SweepResult(params: ParameterSet([:]), outcome: .failure(error))
        XCTAssertNil(result.backtest)
        XCTAssertEqual(error.description, "fast must be < slow")
    }

    /// For this one seed the SplitMix64 expansion gives s0 == 0 (mix(0) is
    /// 0), and the generator replaces it with 1. Expected draws come from a
    /// reference xoshiro256** run seeded with state (1, mix(g), mix(2g), mix(3g)).
    func test_rng_seedThatZeroesFirstWord_usesOneInstead() {
        var rng = Xoshiro256StarStar(seed: 0 &- 0x9E37_79B9_7F4A_7C15)
        let draws = (0..<3).map { _ in rng.next() }
        XCTAssertEqual(draws, [16_053_376_993_090_331_485, 13_890_894_242_769_529_934,
                               1_011_785_886_399_421_976])
    }
}
