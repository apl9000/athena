import Foundation
import AthenaCore
import AthenaIndicators
import AthenaBrokers

// MARK: - Config

/// Configuration for one backtest.
///
/// `commission` defaults to free in `initialCash.currency`. A non-zero
/// commission must be in `initialCash.currency`, which is the portfolio's
/// base currency. Otherwise every runner throws
/// ``BrokerError/commissionCurrencyMismatch(commission:base:)``.
public struct BacktestConfig: Sendable {
    public let startDate: Date
    public let endDate: Date
    public let initialCash: Money
    public let commission: any CommissionModel
    public let slippage: any SlippageModel
    public let corporateActions: any CorporateActionSource
    public let taxRegime: any TaxRegime

    public init(
        startDate: Date,
        endDate: Date,
        initialCash: Money,
        commission: (any CommissionModel)? = nil,
        slippage: any SlippageModel = FixedBpsSlippage(bps: 2),
        corporateActions: any CorporateActionSource = NoCorporateActions(),
        taxRegime: any TaxRegime = NoTaxes()
    ) {
        self.startDate = startDate
        self.endDate = endDate
        self.initialCash = initialCash
        self.commission = commission ?? FreeCommission(currency: initialCash.currency)
        self.slippage = slippage
        self.corporateActions = corporateActions
        self.taxRegime = taxRegime
    }
}

// MARK: - Errors

public enum BacktestError: Error, Sendable, Equatable {
    /// Bars with `PriceBasis.adjusted` were combined with a real
    /// `CorporateActionSource`. Each split/distribution would be applied
    /// twice: once in the price series and once to the position. `symbols`
    /// lists the symbols with adjusted bars in the configured window,
    /// sorted by description.
    case adjustedBarsWithCorporateActions(symbols: [Symbol])
}

extension BacktestConfig {
    /// Throws `BacktestError.adjustedBarsWithCorporateActions` if any bar in
    /// the configured window is `.adjusted` while `corporateActions` is not
    /// `NoCorporateActions`.
    func validatePriceBasis(of bars: [Bar]) throws {
        guard !(corporateActions is NoCorporateActions) else { return }
        let adjusted = Set(bars.lazy
            .filter { $0.priceBasis == .adjusted
                && $0.timestamp >= self.startDate && $0.timestamp <= self.endDate }
            .map(\.symbol))
        guard !adjusted.isEmpty else { return }
        throw BacktestError.adjustedBarsWithCorporateActions(
            symbols: adjusted.sorted { $0.description < $1.description }
        )
    }
}

// MARK: - Result

public struct BacktestResult: Sendable {
    public let initialEquity: Money
    public let finalEquity: Money
    public let snapshots: [PortfolioSnapshot]
    public let fills: [Fill]
    public let dispositions: [Disposition]
    public let taxYearSummaries: [TaxYearSummary]
    public let finalLots: [TaxLot]

    public init(
        initialEquity: Money,
        finalEquity: Money,
        snapshots: [PortfolioSnapshot],
        fills: [Fill],
        dispositions: [Disposition] = [],
        taxYearSummaries: [TaxYearSummary] = [],
        finalLots: [TaxLot] = []
    ) {
        self.initialEquity = initialEquity
        self.finalEquity = finalEquity
        self.snapshots = snapshots
        self.fills = fills
        self.dispositions = dispositions
        self.taxYearSummaries = taxYearSummaries
        self.finalLots = finalLots
    }

    public var totalReturn: Decimal {
        guard initialEquity.amount > 0 else { return 0 }
        return (finalEquity.amount - initialEquity.amount) / initialEquity.amount
    }

    /// Peak-to-trough drawdown as a positive fraction (0.25 = 25% drawdown).
    public var maxDrawdown: Decimal {
        var peak: Decimal = 0
        var maxDD: Decimal = 0
        for snap in snapshots {
            peak = Swift.max(peak, snap.totalValue.amount)
            guard peak > 0 else { continue }
            let dd = (peak - snap.totalValue.amount) / peak
            maxDD = Swift.max(maxDD, dd)
        }
        return maxDD
    }

    /// Annualized Sharpe ratio of simple period returns derived from `snapshots`.
    ///
    /// Standard deviation uses the sample estimator `Σ(r − mean)² / (n − 1)`.
    /// The per-period excess return is `r − riskFreeRate / periodsPerYear`,
    /// annualized as `mean_excess / stdev * sqrt(periodsPerYear)`.
    ///
    /// - Parameters:
    ///   - riskFreeRate: annual risk-free rate as a fraction (0.04 = 4%). It is
    ///     converted to a per-period rate as `riskFreeRate / periodsPerYear` and
    ///     subtracted from each period return.
    ///   - periodsPerYear: annualization factor (252 daily, 52 weekly, 12 monthly).
    /// - Returns: `nil` when undefined: `periodsPerYear` is not > 0 (including
    ///   NaN), fewer than 3 snapshots (sample stdev needs at least 2 returns),
    ///   fewer than 2 valid returns after skipping periods whose prior equity
    ///   is <= 0, or zero sample standard deviation.
    public func sharpe(riskFreeRate: Double = 0, periodsPerYear: Double = 252) -> Double? {
        guard periodsPerYear > 0 else { return nil }
        let values = snapshots.map { NSDecimalNumber(decimal: $0.totalValue.amount).doubleValue }
        let perPeriodRiskFree = riskFreeRate / periodsPerYear
        var excess: [Double] = []
        excess.reserveCapacity(Swift.max(values.count - 1, 0))
        for i in values.indices.dropFirst() where values[i - 1] > 0 {
            excess.append((values[i] - values[i - 1]) / values[i - 1] - perPeriodRiskFree)
        }
        // Covers "fewer than 3 snapshots" as well: n snapshots yield <= n - 1 returns.
        guard excess.count >= 2 else { return nil }
        let mean = excess.reduce(0, +) / Double(excess.count)
        let variance = excess.map { pow($0 - mean, 2) }.reduce(0, +) / Double(excess.count - 1)
        let stdev = Foundation.sqrt(variance)
        guard stdev > 0 else { return nil }
        return (mean / stdev) * Foundation.sqrt(periodsPerYear)
    }

    /// `sharpe(riskFreeRate: 0, periodsPerYear: 252)`: annualized Sharpe of
    /// daily bars with a 0% risk-free rate, or `nil` when undefined.
    public var sharpe: Double? { sharpe() }

    /// Longest time spent underwater, in seconds.
    ///
    /// A drawdown spans from a running equity peak (`snapshots[i].totalValue`)
    /// to the first later snapshot whose value is `>=` that peak. A drawdown
    /// still open at the last snapshot counts up to the last snapshot's
    /// timestamp. Returns `0` with fewer than 2 snapshots or no drawdown.
    public var drawdownDuration: TimeInterval {
        underwaterDurations.longest
    }

    /// Time from the most recent equity peak to the last snapshot, in seconds.
    ///
    /// Returns `0` if the last snapshot is at a peak (value `>=` every
    /// earlier value) or there are fewer than 2 snapshots.
    public var currentDrawdownDuration: TimeInterval {
        underwaterDurations.current
    }

    private var underwaterDurations: (longest: TimeInterval, current: TimeInterval) {
        guard snapshots.count > 1, let first = snapshots.first, let last = snapshots.last else {
            return (0, 0)
        }
        var peak = first.totalValue.amount
        var peakTime = first.timestamp
        var underwater = false
        var longest: TimeInterval = 0
        for snap in snapshots.dropFirst() {
            guard snap.totalValue.amount >= peak else {
                underwater = true
                continue
            }
            if underwater {
                longest = Swift.max(longest, snap.timestamp.timeIntervalSince(peakTime))
                underwater = false
            }
            peak = snap.totalValue.amount
            peakTime = snap.timestamp
        }
        let current = underwater ? last.timestamp.timeIntervalSince(peakTime) : 0
        return (Swift.max(longest, current), current)
    }

    /// Number of completed entry → exit cycles.
    ///
    /// `fills` are processed in `filledAt` order, tracking net signed quantity
    /// per `symbol` (`.buy` = +, `.sell` = −). Each time a symbol's net
    /// position goes from non-zero back to exactly zero is one round trip. A
    /// fill that flips through zero (e.g. long 10 → short 5) counts as one
    /// completed round trip and opens a new position. Positions still open at
    /// the end are not counted.
    public var roundTripCount: Int {
        let ordered = fills.enumerated().sorted {
            ($0.element.filledAt, $0.offset) < ($1.element.filledAt, $1.offset)
        }
        var net: [Symbol: Decimal] = [:]
        var count = 0
        for (_, fill) in ordered {
            let before = net[fill.symbol, default: 0]
            let after = before + fill.side.sign * fill.quantity
            if before != 0 && (after == 0 || (before > 0) != (after > 0)) {
                count += 1
            }
            net[fill.symbol] = after
        }
        return count
    }

    /// Pearson correlation of simple period returns against `other`.
    ///
    /// The two snapshot series are joined on identical `timestamp` (when a
    /// series has several snapshots at one timestamp, the last is used), then
    /// simple returns are computed between consecutive joined points. Returns
    /// `nil` if there are fewer than 3 overlapping returns or either return
    /// series has zero variance.
    public func correlation(to other: BacktestResult) -> Double? {
        func values(_ snaps: [PortfolioSnapshot]) -> [Date: Double] {
            Dictionary(
                snaps.map { ($0.timestamp, NSDecimalNumber(decimal: $0.totalValue.amount).doubleValue) },
                uniquingKeysWith: { _, last in last }
            )
        }
        let lhs = values(snapshots)
        let rhs = values(other.snapshots)
        let joined = lhs.keys.filter { rhs[$0] != nil }.sorted().map { (lhs[$0]!, rhs[$0]!) }
        guard joined.count > 1 else { return nil }

        var x: [Double] = []
        var y: [Double] = []
        for i in 1..<joined.count {
            let (prevX, prevY) = joined[i - 1]
            guard prevX != 0, prevY != 0 else { continue }
            x.append((joined[i].0 - prevX) / prevX)
            y.append((joined[i].1 - prevY) / prevY)
        }
        guard x.count >= 3 else { return nil }

        let n = Double(x.count)
        let meanX = x.reduce(0, +) / n
        let meanY = y.reduce(0, +) / n
        var cov = 0.0, varX = 0.0, varY = 0.0
        for (a, b) in zip(x, y) {
            cov += (a - meanX) * (b - meanY)
            varX += (a - meanX) * (a - meanX)
            varY += (b - meanY) * (b - meanY)
        }
        guard varX > 0, varY > 0 else { return nil }
        return Swift.min(1, Swift.max(-1, cov / (varX * varY).squareRoot()))
    }
}

// MARK: - Engine

/// Event-driven backtest engine.
///
/// Loop per bar:
///   1. Advance the clock to the bar's timestamp
///   2. Apply corporate actions effective on this date (splits, dividends)
///      — BEFORE fills and indicators, so position quantity used in fills
///      and indicator updates reflects the action
///   3. Pending orders fill at this bar's open (with slippage + commission)
///   4. Indicators update with this bar's close
///   5. Strategy reacts (submits new orders for the next bar)
///   6. Portfolio snapshots with mark-to-market at close
///
/// This ordering ensures:
///   - No look-ahead bias: strategy sees the close but can only act on the next bar
///   - ACB is maintained correctly on every fill
///   - Equity curve is consistent (snapshot at close, after all fills for the bar)
///   - Splits adjust position quantity *before* it's marked to the post-split price
public actor BacktestEngine {
    private let config: BacktestConfig
    private let strategy: any Strategy
    private let bars: [Bar]

    public init(config: BacktestConfig, strategy: any Strategy, bars: [Bar]) {
        self.config = config
        self.strategy = strategy
        self.bars = bars.sorted { $0.timestamp < $1.timestamp }
    }

    public func run() async throws -> BacktestResult {
        try config.validatePriceBasis(of: bars)

        let portfolio = Portfolio(
            baseCurrency: config.initialCash.currency,
            initialCash: config.initialCash
        )
        let broker = SimulatedBroker(
            portfolio: portfolio,
            commissionModel: config.commission,
            slippageModel: config.slippage,
            taxRegime: config.taxRegime
        )
        let clock = BacktestClock(start: config.startDate)
        let indicators = IndicatorCache()

        let ctx = StrategyContext(
            portfolio: portfolio,
            broker: broker,
            clock: clock,
            indicators: indicators
        )

        try await strategy.onStart(context: ctx)

        var marks: [Symbol: Decimal] = [:]

        for bar in bars where bar.timestamp >= config.startDate && bar.timestamp <= config.endDate {
            await clock.advance(to: bar.timestamp)

            // Corporate actions effective today (splits / dividends) — apply
            // before fills so post-split quantity is in place for any fills
            // and post-dividend cash is reflected in subsequent snapshots.
            let events = await config.corporateActions.actions(
                for: bar.symbol, on: bar.timestamp
            )
            for event in events {
                switch event.action {
                case .split(let ratio):
                    await portfolio.applySplit(symbol: event.symbol, ratio: ratio)
                case .cashDividend(let perShare):
                    await portfolio.applyCashDividend(
                        symbol: event.symbol, perShare: perShare
                    )
                }
            }

            // Fills (orders from previous bar)
            _ = try await broker.processBarOpen(bar)

            // Update indicators with this bar's close
            await indicators.update(with: bar)

            // Strategy reacts
            try await strategy.onBar(bar, context: ctx)

            // Mark-to-market snapshot at close
            marks[bar.symbol] = bar.close
            await portfolio.snapshot(at: bar.timestamp, marks: marks)
        }

        try await strategy.onFinish(context: ctx)

        let finalEquity = await portfolio.equity(marks: marks)
        let snapshots = await portfolio.history
        let allFills = await portfolio.fills

        // Tax reconciliation: wash-sale / superficial-loss adjustments after
        // the 30-day forward window has closed (i.e., end of run).
        // Use the portfolio's split-adjusted copy so quantities share units with lotHistory.
        let provisional = await portfolio.dispositionHistory
        let lotHistory = await portfolio.lotHistory
        let (reconciled, adjustedLots) = config.taxRegime.reconcileDisallowance(
            dispositions: provisional, lotHistory: lotHistory
        )
        let summaries = TaxYearSummary.summarize(reconciled)

        return BacktestResult(
            initialEquity: config.initialCash,
            finalEquity: finalEquity,
            snapshots: snapshots,
            fills: allFills,
            dispositions: reconciled,
            taxYearSummaries: summaries,
            finalLots: adjustedLots
        )
    }
}
