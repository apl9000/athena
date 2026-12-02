import XCTest
@testable import AthenaSweep

final class ParameterSpaceTests: XCTestCase {

    // MARK: - grid

    func testGridCartesianProduct() {
        let axes: [ParameterAxis] = [
            .ints("fast", [5, 10]),
            .ints("slow", [50, 100, 200]),
        ]
        let space = ParameterSpace.grid(axes)
        XCTAssertEqual(space.sets.count, 6)
        // Every (fast, slow) combination present exactly once.
        var seen: Set<String> = []
        for s in space.sets {
            let key = "\(s.int("fast")!),\(s.int("slow")!)"
            XCTAssertFalse(seen.contains(key), "duplicate combo \(key)")
            seen.insert(key)
        }
        XCTAssertEqual(seen.count, 6)
    }

    func testGridSingleAxis() {
        let space = ParameterSpace.grid([.ints("p", [1, 2, 3])])
        XCTAssertEqual(space.sets.count, 3)
        XCTAssertEqual(space.sets.compactMap { $0.int("p") }.sorted(), [1, 2, 3])
    }

    func testGridEmptyAxesReturnsEmpty() {
        XCTAssertEqual(ParameterSpace.grid([]).sets.count, 0)
    }

    func testGridEmptyValuesReturnsEmpty() {
        let space = ParameterSpace.grid([.ints("p", []), .ints("q", [1])])
        XCTAssertEqual(space.sets.count, 0)
    }

    func testGridMixedTypes() {
        let space = ParameterSpace.grid([
            .ints("n", [1, 2]),
            .strings("mode", ["a", "b"]),
            .bools("flag", [true]),
        ])
        XCTAssertEqual(space.sets.count, 4)
        for s in space.sets {
            XCTAssertNotNil(s.int("n"))
            XCTAssertNotNil(s.string("mode"))
            XCTAssertEqual(s.bool("flag"), true)
        }
    }

    // MARK: - random

    func testRandomDeterministicWithSameSeed() {
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3, 4, 5]),
            .ints("b", [10, 20, 30, 40, 50]),
        ]
        let s1 = ParameterSpace.random(axes: axes, count: 20, seed: 42)
        let s2 = ParameterSpace.random(axes: axes, count: 20, seed: 42)
        XCTAssertEqual(s1.sets.count, 20)
        XCTAssertEqual(s2.sets.count, 20)
        for (a, b) in zip(s1.sets, s2.sets) {
            XCTAssertEqual(a.int("a"), b.int("a"))
            XCTAssertEqual(a.int("b"), b.int("b"))
        }
    }

    func testRandomDifferentSeedsDiffer() {
        let axes: [ParameterAxis] = [.ints("a", [1, 2, 3, 4, 5])]
        let s1 = ParameterSpace.random(axes: axes, count: 50, seed: 1)
        let s2 = ParameterSpace.random(axes: axes, count: 50, seed: 2)
        let v1 = s1.sets.map { $0.int("a")! }
        let v2 = s2.sets.map { $0.int("a")! }
        XCTAssertNotEqual(v1, v2)
    }

    func testRandomZeroCountReturnsEmpty() {
        let axes: [ParameterAxis] = [.ints("a", [1, 2, 3])]
        XCTAssertEqual(ParameterSpace.random(axes: axes, count: 0, seed: 1).sets.count, 0)
    }

    func testRandomEmptyAxesReturnsEmpty() {
        XCTAssertEqual(ParameterSpace.random(axes: [], count: 10, seed: 1).sets.count, 0)
    }

    func testRandomCoversAxisValues() {
        // With enough samples, each value should appear at least once.
        let axes: [ParameterAxis] = [.ints("a", [1, 2, 3])]
        let s = ParameterSpace.random(axes: axes, count: 100, seed: 7)
        let set = Set(s.sets.compactMap { $0.int("a") })
        XCTAssertEqual(set, [1, 2, 3])
    }

    func testRandomLegacyOutputIsPinnedForSeed() {
        // Regression: `random(axes:count:seed:)` must keep producing exactly
        // these sets for seed 42. Values cross-checked against an independent
        // xoshiro256** implementation.
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3, 4, 5]),
            .ints("b", [10, 20, 30, 40, 50]),
        ]
        let space = ParameterSpace.random(axes: axes, count: 8, seed: 42)
        let pairs = space.sets.map { [$0.int("a")!, $0.int("b")!] }
        XCTAssertEqual(pairs, [
            [3, 30], [5, 40], [2, 50], [5, 30],
            [4, 10], [5, 40], [1, 30], [4, 10],
        ])
    }

    // MARK: - constraints

    func testGridWhereKeepsOnlyFastBelowSlow() {
        let axes: [ParameterAxis] = [
            .ints("fast", [5, 10, 20]),
            .ints("slow", [10, 20, 50]),
        ]
        let space = ParameterSpace.grid(axes, where: { $0.int("fast")! < $0.int("slow")! })
        let pairs = space.sets.map { [$0.int("fast")!, $0.int("slow")!] }
        XCTAssertEqual(pairs, [
            [5, 10], [5, 20], [5, 50],
            [10, 20], [10, 50],
            [20, 50],
        ])
    }

    func testFilterKeepsMatchingSetsInOrder() {
        let space = ParameterSpace.grid([.ints("p", [1, 2, 3, 4])])
        let even = space.filter { $0.int("p")! % 2 == 0 }
        XCTAssertEqual(even.sets.map { $0.int("p")! }, [2, 4])
    }

    func testRandomUniqueHasNoDuplicatesAndIsDeterministic() {
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3]),
            .ints("b", [1, 2, 3]),
        ]
        let s1 = ParameterSpace.random(axes: axes, count: 6, seed: 42, unique: true)
        let s2 = ParameterSpace.random(axes: axes, count: 6, seed: 42, unique: true)
        XCTAssertEqual(s1.sets.count, 6)
        XCTAssertEqual(Set(s1.sets).count, 6)
        XCTAssertEqual(s1.sets, s2.sets)
    }

    func testRandomWithoutUniqueOrPredicateMatchesLegacy() {
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3, 4, 5]),
            .ints("b", [10, 20, 30, 40, 50]),
        ]
        let legacy = ParameterSpace.random(axes: axes, count: 8, seed: 42)
        let extended = ParameterSpace.random(axes: axes, count: 8, seed: 42, unique: false)
        XCTAssertEqual(extended.sets, legacy.sets)
    }

    func testRandomRespectsPredicate() {
        let axes: [ParameterAxis] = [
            .ints("fast", [5, 10, 20, 50]),
            .ints("slow", [10, 20, 50, 100]),
        ]
        let isValid: (ParameterSet) -> Bool = { $0.int("fast")! < $0.int("slow")! }
        let space = ParameterSpace.random(
            axes: axes, count: 30, seed: 7, unique: false, where: isValid
        )
        XCTAssertEqual(space.sets.count, 30)
        XCTAssertTrue(space.sets.allSatisfy(isValid))
    }

    func testRandomUniqueOnSpaceSmallerThanCountReturnsFewer() {
        // Only 3 of the 9 combinations satisfy a < b, so asking for 20
        // unique sets must stop at the attempt cap and return all 3.
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3]),
            .ints("b", [1, 2, 3]),
        ]
        let space = ParameterSpace.random(
            axes: axes, count: 20, seed: 1, unique: true,
            where: { $0.int("a")! < $0.int("b")! }
        )
        XCTAssertEqual(space.sets.count, 3)
        XCTAssertEqual(space.distinctCount, 3)
        let pairs = Set(space.sets.map { [$0.int("a")!, $0.int("b")!] })
        XCTAssertEqual(pairs, [[1, 2], [1, 3], [2, 3]])
    }

    func testRandomUnsatisfiablePredicateReturnsEmpty() {
        let space = ParameterSpace.random(
            axes: [.ints("a", [1, 2])], count: 5, seed: 1, unique: false,
            where: { _ in false }
        )
        XCTAssertTrue(space.sets.isEmpty)
    }

    func testDistinctCountIgnoresDuplicates() {
        // Seed 42 yields 8 sets with two repeats: (5,40) and (4,10).
        let axes: [ParameterAxis] = [
            .ints("a", [1, 2, 3, 4, 5]),
            .ints("b", [10, 20, 30, 40, 50]),
        ]
        let space = ParameterSpace.random(axes: axes, count: 8, seed: 42)
        XCTAssertEqual(space.sets.count, 8)
        XCTAssertEqual(space.distinctCount, 6)
        XCTAssertEqual(ParameterSpace([]).distinctCount, 0)
    }

    // MARK: - typed accessors

    func testParameterSetTypedAccessors() {
        let p = ParameterSet([
            "i": AnySendableValue(42),
            "d": AnySendableValue(1.5),
            "dec": AnySendableValue(Decimal(string: "0.25")!),
            "s": AnySendableValue("hi"),
            "b": AnySendableValue(true),
        ])
        XCTAssertEqual(p.int("i"), 42)
        XCTAssertEqual(p.double("d"), 1.5)
        XCTAssertEqual(p.decimal("dec"), Decimal(string: "0.25"))
        XCTAssertEqual(p.string("s"), "hi")
        XCTAssertEqual(p.bool("b"), true)
        // Cross-type coercions
        XCTAssertEqual(p.double("i"), 42.0)
        XCTAssertEqual(p.decimal("i"), Decimal(42))
        XCTAssertNil(p.int("s"))
    }

    func testRNGAvoidsAllZeroState() {
        // SplitMix never produces all-zero from a finite seed; spot-check
        // by drawing a few values and ensuring they're nonzero.
        var rng = Xoshiro256StarStar(seed: 0)
        let v1 = rng.next()
        let v2 = rng.next()
        XCTAssertNotEqual(v1, 0)
        XCTAssertNotEqual(v2, 0)
        XCTAssertNotEqual(v1, v2)
    }
}
