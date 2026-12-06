import Foundation
import AthenaCore

// MARK: - Commission

/// Computes the commission charged on a fill.
///
/// Currency rule: the commission's currency must equal the portfolio's base
/// currency unless the amount is 0. A non-zero commission in another
/// currency fails the run with
/// ``BrokerError/commissionCurrencyMismatch(commission:base:)``.
/// There is no FX conversion in v0.x.
public protocol CommissionModel: Sendable {
    func commission(for order: Order, fillPrice: Decimal) -> Money
}

/// Zero commission. A zero amount is allowed in any currency, so
/// `FreeCommission()` (CAD) also works on a USD portfolio.
public struct FreeCommission: CommissionModel {
    public let currency: Currency
    public init(currency: Currency = .cad) { self.currency = currency }
    public func commission(for order: Order, fillPrice: Decimal) -> Money {
        Money(0, currency)
    }
}

/// A flat `amount` per fill.
///
/// Currency rule: the commission's currency must equal the portfolio's base
/// currency unless the amount is 0. A non-zero commission in another
/// currency fails the run with
/// ``BrokerError/commissionCurrencyMismatch(commission:base:)``.
/// `currency` defaults to CAD, so pass `currency: .usd` for a USD portfolio.
public struct FixedCommission: CommissionModel {
    public let amount: Decimal
    public let currency: Currency
    public init(amount: Decimal, currency: Currency = .cad) {
        self.amount = amount
        self.currency = currency
    }
    public func commission(for order: Order, fillPrice: Decimal) -> Money {
        Money(amount, currency)
    }
}

/// Per-share commission with floor and percent cap — models IBKR Pro "tiered" pricing.
///
/// Currency rule: the commission's currency must equal the portfolio's base
/// currency unless the amount is 0. A non-zero commission in another
/// currency fails the run with
/// ``BrokerError/commissionCurrencyMismatch(commission:base:)``.
/// `currency` defaults to USD, so pass `currency: .cad` for a CAD portfolio.
public struct PerShareCommission: CommissionModel {
    public let perShare: Decimal
    public let minimum: Decimal
    public let maxPercent: Decimal  // 0.01 = 1% of trade value cap
    public let currency: Currency

    public init(
        perShare: Decimal = 0.005,
        minimum: Decimal = 1.0,
        maxPercent: Decimal = 0.01,
        currency: Currency = .usd
    ) {
        self.perShare = perShare
        self.minimum = minimum
        self.maxPercent = maxPercent
        self.currency = currency
    }

    public func commission(for order: Order, fillPrice: Decimal) -> Money {
        let raw = order.quantity * perShare
        let cap = order.quantity * fillPrice * maxPercent
        return Money(min(max(raw, minimum), cap), currency)
    }
}

/// Questrade-style stocks: $0.01/share, min $4.95, max $9.95. ETF buys are free.
///
/// Always charged in CAD, so it can only be used on a CAD portfolio.
/// Currency rule: the commission's currency must equal the portfolio's base
/// currency unless the amount is 0. A non-zero commission in another
/// currency fails the run with
/// ``BrokerError/commissionCurrencyMismatch(commission:base:)``.
public struct QuestradeStockCommission: CommissionModel {
    public init() {}
    public func commission(for order: Order, fillPrice: Decimal) -> Money {
        // Use Decimal arithmetic instead of Decimal(string:)! to avoid a locale-dependent
        // crash.  Decimal(string: "4.95") uses the system locale's decimal separator; on
        // non-US locales (e.g. de_DE, fr_FR) it returns nil and the force-unwrap traps.
        let perShare: Decimal = Decimal(1) / Decimal(100)    // 0.01 per share
        let floorAmt: Decimal = Decimal(495) / Decimal(100)  // 4.95 minimum
        let capAmt: Decimal   = Decimal(995) / Decimal(100)  // 9.95 maximum
        let raw     = order.quantity * perShare
        let clamped = min(max(raw, floorAmt), capAmt)
        return Money(clamped, .cad)
    }
}

// MARK: - Slippage

public protocol SlippageModel: Sendable {
    func fillPrice(referencePrice: Decimal, order: Order, bar: Bar) -> Decimal
}

public struct NoSlippage: SlippageModel {
    public init() {}
    public func fillPrice(referencePrice: Decimal, order: Order, bar: Bar) -> Decimal {
        referencePrice
    }
}

/// Fixed basis-points slippage — the conservative default. 2 bps is ~typical
/// for liquid US equities. Bump to 5–10 for small-caps, 20+ for illiquid.
public struct FixedBpsSlippage: SlippageModel {
    public let bps: Decimal
    public init(bps: Decimal = 2) { self.bps = bps }

    public func fillPrice(referencePrice: Decimal, order: Order, bar: Bar) -> Decimal {
        let adj = referencePrice * (bps / 10_000)
        return order.side == .buy ? referencePrice + adj : referencePrice - adj
    }
}

/// Volume-impact model: slippage grows with sqrt(order_size / bar_volume).
/// Use this when backtesting larger sizes. The sqrt law is a crude but standard
/// approximation from market microstructure literature (Almgren et al.).
public struct VolumeImpactSlippage: SlippageModel {
    public let baseBps: Decimal
    public let impactFactor: Decimal

    public init(baseBps: Decimal = 2, impactFactor: Decimal = 50) {
        self.baseBps = baseBps
        self.impactFactor = impactFactor
    }

    public func fillPrice(referencePrice: Decimal, order: Order, bar: Bar) -> Decimal {
        let volumeRatio = order.quantity / max(Decimal(bar.volume), 1)
        let sqrtImpact = Self.decimalSqrt(volumeRatio) * impactFactor
        let totalBps = baseBps + sqrtImpact
        let adj = referencePrice * (totalBps / 10_000)
        return order.side == .buy ? referencePrice + adj : referencePrice - adj
    }

    private static func decimalSqrt(_ value: Decimal) -> Decimal {
        guard value > 0 else { return 0 }
        let d = NSDecimalNumber(decimal: value).doubleValue
        return Decimal(Foundation.sqrt(d))
    }
}

// MARK: - SimulatedBroker

/// A broker implementation for backtest and paper trading.
///
/// Fill semantics:
///   - Orders submitted during bar N fill at bar N+1's open (with slippage).
///   - This avoids look-ahead bias. Some backtesters fill at bar N's close,
///     which is technically a look-ahead if the strategy decided based on close.
///   - Limit orders fill at the limit price if the bar trades through it
///     (pessimistic — no price improvement assumed).
///   - Stop orders trigger when the bar's high (buy) / low (sell) reaches the
///     stop price, then fill as market-on-trigger. On a gap-through the open
///     (open beyond the stop), the fill is at the open — realistic worst case.
///     Slippage is applied on top of the trigger reference.
///   - Stop-limit orders trigger like stops, then fill within the bar only if
///     the limit is reachable. If the bar opens beyond the limit (gap through),
///     no fill — the order stays open if GTC, otherwise expires with the day.
public actor SimulatedBroker: Broker {
    private let portfolio: Portfolio
    private let commissionModel: CommissionModel
    private let slippageModel: SlippageModel
    private let taxRegime: any TaxRegime
    private var pendingOrders: [Order] = []
    private var dispositions: [Disposition] = []

    /// - Parameter commissionModel: defaults to `nil`, which means
    ///   `FreeCommission(currency: portfolio.baseCurrency)`. A non-zero
    ///   commission must be in the portfolio's base currency (see
    ///   ``CommissionModel``).
    public init(
        portfolio: Portfolio,
        commissionModel: (any CommissionModel)? = nil,
        slippageModel: SlippageModel = FixedBpsSlippage(bps: 2),
        taxRegime: any TaxRegime = NoTaxes()
    ) {
        self.portfolio = portfolio
        self.commissionModel = commissionModel ?? FreeCommission(currency: portfolio.baseCurrency)
        self.slippageModel = slippageModel
        self.taxRegime = taxRegime
    }

    /// Provisional dispositions recorded so far (pre-reconciliation).
    public func recordedDispositions() -> [Disposition] { dispositions }

    public func submit(_ order: Order) async throws -> Order {
        pendingOrders.append(order)
        return order
    }

    public func cancel(_ orderId: UUID) async throws {
        pendingOrders.removeAll { $0.id == orderId }
    }

    public func openOrders() async throws -> [Order] { pendingOrders }

    /// Called by the engine at the start of each bar — BEFORE the strategy runs.
    /// This is where pending orders fill.
    ///
    /// - Throws: ``BrokerError/commissionCurrencyMismatch(commission:base:)``
    ///   when a fill's commission is non-zero and not in the portfolio's base
    ///   currency. That fill is not booked.
    @discardableResult
    public func processBarOpen(_ bar: Bar) async throws -> [Fill] {
        var fills: [Fill] = []
        var keep: [Order] = []

        for order in pendingOrders where order.symbol == bar.symbol {
            if let fill = try await tryFill(order: order, bar: bar) {
                fills.append(fill)
            } else if order.tif == .gtc {
                keep.append(order)
            }
            // day orders that don't fill are implicitly cancelled at bar end
        }

        // Preserve orders for other symbols (they may fill when their bar arrives)
        pendingOrders = pendingOrders.filter { $0.symbol != bar.symbol } + keep
        return fills
    }

    private func tryFill(order: Order, bar: Bar) async throws -> Fill? {
        switch order.type {
        case .market:
            let fillPrice = slippageModel.fillPrice(
                referencePrice: bar.open, order: order, bar: bar
            )
            return try await makeFill(order: order, fillPrice: fillPrice, bar: bar,
                                  referenceForSlippage: bar.open)

        case .limit(let limitPrice):
            let eligible = order.side == .buy
                ? bar.low <= limitPrice
                : bar.high >= limitPrice
            guard eligible else { return nil }
            // Pessimistic assumption: we get exactly the limit price, not better.
            return try await makeFill(order: order, fillPrice: limitPrice, bar: bar,
                                  referenceForSlippage: limitPrice)

        case .stop(let stopPrice):
            guard let triggerRef = Self.stopTriggerRef(
                side: order.side, stopPrice: stopPrice, bar: bar
            ) else { return nil }
            let fillPrice = slippageModel.fillPrice(
                referencePrice: triggerRef, order: order, bar: bar
            )
            return try await makeFill(order: order, fillPrice: fillPrice, bar: bar,
                                  referenceForSlippage: triggerRef)

        case .stopLimit(let stopPrice, let limitPrice):
            guard let fillPrice = Self.stopLimitFillPrice(
                side: order.side, stop: stopPrice, limit: limitPrice, bar: bar
            ) else { return nil }
            return try await makeFill(order: order, fillPrice: fillPrice, bar: bar,
                                  referenceForSlippage: fillPrice)
        }
    }

    /// Reference price for a triggered stop. Returns nil if the stop did not trigger.
    /// Buy stop triggers when bar.high reaches the stop; gap-up through the stop
    /// fills at the open. Sell stop is symmetric.
    static func stopTriggerRef(side: Side, stopPrice: Decimal, bar: Bar) -> Decimal? {
        switch side {
        case .buy:
            guard bar.high >= stopPrice else { return nil }
            return Swift.max(stopPrice, bar.open)
        case .sell:
            guard bar.low <= stopPrice else { return nil }
            return Swift.min(stopPrice, bar.open)
        }
    }

    /// Fill price for a stop-limit order, or nil if it did not trigger or could not fill.
    /// Pessimistic: fills at the limit price unless the bar opens between stop and
    /// limit (then fills at open, which is worse than the limit for the trader).
    static func stopLimitFillPrice(
        side: Side, stop: Decimal, limit: Decimal, bar: Bar
    ) -> Decimal? {
        switch side {
        case .buy:
            guard bar.high >= stop else { return nil }
            if bar.open > limit { return nil }       // gapped above limit — unfillable
            if bar.open >= stop { return bar.open }  // gap into trigger zone
            return bar.low <= limit ? limit : nil    // triggered intra-bar
        case .sell:
            guard bar.low <= stop else { return nil }
            if bar.open < limit { return nil }
            if bar.open <= stop { return bar.open }
            return bar.high >= limit ? limit : nil
        }
    }

    private func makeFill(
        order: Order, fillPrice: Decimal, bar: Bar, referenceForSlippage: Decimal
    ) async throws -> Fill {
        let commission = commissionModel.commission(for: order, fillPrice: fillPrice)
        try BrokerError.validate(commission: commission, base: portfolio.baseCurrency)
        let slippageBps = referenceForSlippage > 0
            ? ((fillPrice - referenceForSlippage) / referenceForSlippage) * 10_000
            : 0
        let fill = Fill(
            orderId: order.id,
            symbol: order.symbol,
            side: order.side,
            quantity: order.quantity,
            price: fillPrice,
            commission: commission,
            slippageBps: slippageBps,
            filledAt: bar.timestamp
        )
        await portfolio.apply(fill, taxRegime: taxRegime).forEach { dispositions.append($0) }
        return fill
    }
}
