import Foundation
import AthenaCore

// MARK: - Tolerance

/// How far two sources may disagree before `DataSourceValidator` reports a
/// mismatch. Differences exactly at the tolerance are *not* mismatches.
public struct ValidationTolerance: Sendable {
    /// Relative tolerance on OHLC prices (default 0.0005 = 5 bps).
    public var priceRelative: Decimal = Decimal(string: "0.0005")!
    /// Relative tolerance on volume (default 0.05 = 5%); volume differs across vendors.
    public var volumeRelative: Decimal = Decimal(string: "0.05")!
    /// Whether to compare volume at all (default true).
    public var checkVolume: Bool = true

    public init(
        priceRelative: Decimal = Decimal(string: "0.0005")!,
        volumeRelative: Decimal = Decimal(string: "0.05")!,
        checkVolume: Bool = true
    ) {
        self.priceRelative = priceRelative
        self.volumeRelative = volumeRelative
        self.checkVolume = checkVolume
    }
}

// MARK: - Discrepancy

/// One way in which two data sources disagree, or in which one source's bar
/// is invalid on its own. Every `date` is the start of the bar's calendar day
/// in the validator's time zone.
public enum DataDiscrepancy: Sendable, Hashable {
    /// The OHLC field a `priceMismatch` refers to.
    public enum PriceField: Sendable, Hashable, CaseIterable {
        case open, high, low, close
    }

    /// Which source an `invalidBar` came from.
    public enum Side: Sendable, Hashable {
        case primary, secondary
    }

    /// The secondary source has a bar on `date`; the primary does not.
    case missingInPrimary(date: Date)
    /// The primary source has a bar on `date`; the secondary does not.
    case missingInSecondary(date: Date)
    /// `|primary − secondary| / max(|primary|, |secondary|)` exceeds the price tolerance.
    case priceMismatch(date: Date, field: PriceField, primary: Decimal, secondary: Decimal)
    /// The relative volume difference exceeds the volume tolerance.
    case volumeMismatch(date: Date, primary: Int, secondary: Int)
    /// The sources' bars carry different `PriceBasis` values (raw vs adjusted).
    /// Reported once; price comparison is skipped because every row would fail.
    case priceBasisMismatch(primary: PriceBasis, secondary: PriceBasis)
    /// A bar fails a sanity check on its own: `price <= 0`, `high < low`,
    /// `close outside [low, high]`, `volume < 0`, or `duplicate date`.
    case invalidBar(date: Date, source: Side, reason: String)
}

// MARK: - Report

/// The result of comparing two data sources over a window.
public struct ValidationReport: Sendable {
    public let symbol: Symbol
    /// Number of calendar days on which both sources have a bar.
    public let comparedDays: Int
    /// Sorted by date, then by case order. A `priceBasisMismatch` has no date
    /// and comes first.
    public let discrepancies: [DataDiscrepancy]
    public var isClean: Bool { discrepancies.isEmpty }
    /// Ratio of consecutive mismatched closes ≈ a common split ratio (2, 3, 4, 1.5, 0.1…)
    /// ⇒ likely split-date misalignment. Heuristic hint only; never changes the discrepancy list.
    ///
    /// Each date is the first day of a run of consecutive compared days whose
    /// closes mismatch by roughly a common split ratio (or its reciprocal).
    public let suspectedSplitDates: [Date]
}

// MARK: - Validator

/// Compares the bars of two `DataSource`s over a date window and reports
/// where they disagree.
///
/// Bars are matched by calendar day (in `timeZone`), not by exact timestamp,
/// so sources that stamp bars at different times of day still line up. If a
/// source has several bars on one day, the first is compared and the rest are
/// reported as `invalidBar(reason: "duplicate date")`.
///
/// Errors thrown by either source propagate unchanged.
public struct DataSourceValidator: Sendable {
    public let primary: any DataSource
    public let secondary: any DataSource
    public let tolerance: ValidationTolerance
    public let timeZone: TimeZone

    /// Common split ratios checked by the `suspectedSplitDates` heuristic.
    /// Reciprocals (reverse splits) are checked too.
    static let commonSplitRatios: [Decimal] = [
        Decimal(string: "1.5")!, 2, 3, 4, 5, 8, 10, 20,
    ]
    /// How close (relative) a close ratio must be to a split ratio.
    static let splitRatioTolerance = Decimal(string: "0.02")!

    public init(
        primary: any DataSource,
        secondary: any DataSource,
        tolerance: ValidationTolerance = .init(),
        timeZone: TimeZone = TimeZone(identifier: "America/New_York")!
    ) {
        self.primary = primary
        self.secondary = secondary
        self.tolerance = tolerance
        self.timeZone = timeZone
    }

    public func validate(symbol: Symbol, from: Date, to: Date) async throws -> ValidationReport {
        let primaryBars = try await primary.bars(for: symbol, from: from, to: to)
        let secondaryBars = try await secondary.bars(for: symbol, from: from, to: to)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let p = Self.index(primaryBars, side: .primary, calendar: calendar)
        let s = Self.index(secondaryBars, side: .secondary, calendar: calendar)

        let days = Set(p.keys).union(s.keys).sorted()
        let matchedDays = days.filter { p[$0] != nil && s[$0] != nil }

        var discrepancies: [DataDiscrepancy] = []
        let basisMismatch = matchedDays.lazy
            .map { (p[$0]!.bar.priceBasis, s[$0]!.bar.priceBasis) }
            .first { $0.0 != $0.1 }
        if let (pb, sb) = basisMismatch {
            discrepancies.append(.priceBasisMismatch(primary: pb, secondary: sb))
        }

        var splitRunStart: Date?
        var suspectedSplitDates: [Date] = []

        for day in days {
            guard let pDay = p[day] else {
                discrepancies.append(.missingInPrimary(date: day))
                discrepancies += s[day]!.invalid
                splitRunStart = nil
                continue
            }
            guard let sDay = s[day] else {
                discrepancies.append(.missingInSecondary(date: day))
                discrepancies += pDay.invalid
                splitRunStart = nil
                continue
            }
            let pBar = pDay.bar, sBar = sDay.bar

            if basisMismatch == nil {
                for field in DataDiscrepancy.PriceField.allCases {
                    let a = field.value(of: pBar), b = field.value(of: sBar)
                    if Self.exceeds(a, b, tolerance.priceRelative) {
                        discrepancies.append(.priceMismatch(
                            date: day, field: field, primary: a, secondary: b
                        ))
                    }
                }
            }
            if tolerance.checkVolume,
               Self.exceeds(Decimal(pBar.volume), Decimal(sBar.volume), tolerance.volumeRelative) {
                discrepancies.append(.volumeMismatch(
                    date: day, primary: pBar.volume, secondary: sBar.volume
                ))
            }
            discrepancies += pDay.invalid
            discrepancies += sDay.invalid

            let splitLike = basisMismatch == nil
                && Self.exceeds(pBar.close, sBar.close, tolerance.priceRelative)
                && Self.isSplitRatio(pBar.close, sBar.close)
            if splitLike {
                if splitRunStart == nil {
                    splitRunStart = day
                    suspectedSplitDates.append(day)
                }
            } else {
                splitRunStart = nil
            }
        }

        return ValidationReport(
            symbol: symbol,
            comparedDays: matchedDays.count,
            discrepancies: discrepancies,
            suspectedSplitDates: suspectedSplitDates
        )
    }

    // MARK: - Helpers

    /// One source's bars on one calendar day: the bar that is compared, plus
    /// every `invalidBar` found among that day's bars.
    private struct DayEntry {
        let bar: Bar
        var invalid: [DataDiscrepancy]
    }

    /// Groups bars by calendar day (first bar wins) and sanity-checks each bar.
    private static func index(
        _ bars: [Bar], side: DataDiscrepancy.Side, calendar: Calendar
    ) -> [Date: DayEntry] {
        var result: [Date: DayEntry] = [:]
        for bar in bars {
            let day = calendar.startOfDay(for: bar.timestamp)
            var reasons = sanityViolations(bar)
            if result[day] != nil { reasons.append("duplicate date") }
            let invalid = reasons.map { DataDiscrepancy.invalidBar(date: day, source: side, reason: $0) }
            if result[day] == nil {
                result[day] = DayEntry(bar: bar, invalid: invalid)
            } else {
                result[day]!.invalid += invalid
            }
        }
        return result
    }

    private static func sanityViolations(_ bar: Bar) -> [String] {
        var reasons: [String] = []
        if [bar.open, bar.high, bar.low, bar.close].contains(where: { $0 <= 0 }) {
            reasons.append("price <= 0")
        }
        if bar.high < bar.low { reasons.append("high < low") }
        if bar.close < bar.low || bar.close > bar.high {
            reasons.append("close outside [low, high]")
        }
        if bar.volume < 0 { reasons.append("volume < 0") }
        return reasons
    }

    /// `|a − b| / max(|a|, |b|) > tolerance`. Two zeros never exceed.
    private static func exceeds(_ a: Decimal, _ b: Decimal, _ tolerance: Decimal) -> Bool {
        let scale = max(abs(a), abs(b))
        guard scale > 0 else { return false }
        return abs(a - b) / scale > tolerance
    }

    private static func isSplitRatio(_ a: Decimal, _ b: Decimal) -> Bool {
        guard a > 0, b > 0 else { return false }
        let ratio = max(a, b) / min(a, b)
        return commonSplitRatios.contains { abs(ratio - $0) / $0 <= splitRatioTolerance }
    }
}

private extension DataDiscrepancy.PriceField {
    func value(of bar: Bar) -> Decimal {
        switch self {
        case .open: bar.open
        case .high: bar.high
        case .low: bar.low
        case .close: bar.close
        }
    }
}
