import Foundation
import AthenaCore
import AthenaIndicators
import AthenaBrokers

// MARK: - Config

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
        commission: any CommissionModel = FreeCommission(),
        slippage: any SlippageModel = FixedBpsSlippage(bps: 2),
        corporateActions: any CorporateActionSource = NoCorporateActions(),
        taxRegime: any TaxRegime = NoTaxes()
    ) {
        self.startDate = startDate
        self.endDate = endDate
        self.initialCash = initialCash
        self.commission = commission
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

    /// Annualized Sharpe with 0% risk-free rate. Assumes daily bars.
    /// For other frequencies, scale by sqrt(periods_per_year) manually.
    public var sharpe: Double {
        guard snapshots.count > 1 else { return 0 }
        let values = snapshots.map { NSDecimalNumber(decimal: $0.totalValue.amount).doubleValue }
        var returns: [Double] = []
        returns.reserveCapacity(values.count - 1)
        for i in 1..<values.count {
            guard values[i - 1] > 0 else { continue }
            returns.append((values[i] - values[i - 1]) / values[i - 1])
        }
        guard !returns.isEmpty else { return 0 }
        let mean = returns.reduce(0, +) / Double(returns.count)
        let variance = returns.map { pow($0 - mean, 2) }.reduce(0, +) / Double(returns.count)
        let stdev = Foundation.sqrt(variance)
        guard stdev > 0 else { return 0 }
        return (mean / stdev) * Foundation.sqrt(252)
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
            _ = await broker.processBarOpen(bar)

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
        let provisional = await broker.recordedDispositions()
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
