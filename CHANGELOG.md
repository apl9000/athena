# Changelog

All notable changes to Athena will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Changed

- `Package.resolved` is committed, and it is no longer listed in
  `.gitignore`. Circuitry's Swift build cache keys on that file, so Athena
  builds can reuse a warm `.build` instead of resolving from scratch
  (apl9000/hq#950). Athena currently has no external package dependencies,
  so the pins list is empty. The committed file affects only this
  repository's own builds and CI; packages that depend on Athena ignore it.

### Fixed

- Wash-sale and superficial-loss reconciliation now skips only the lots a
  sale consumed, by lot ID. Before, it skipped every lot with the same open
  date, so a second buy on the same bar was never used as a replacement
  lot and the loss stayed allowed. `Disposition` gains an additive
  `disposedLotIds: Set<UUID>`, filled by `USWashSale` and `CanadianACB`.
  Hand-built dispositions with no lot IDs keep the old open-date match, and
  JSON without the field still decodes (apl9000/hq#712).
- The wash-sale and superficial-loss window and the holding period now count
  calendar days on the America/New_York calendar. Before, they used the
  host time zone, so a span that crossed the start of daylight saving time
  was one day short on a UTC host: a rebuy 31 days after a loss was treated
  as a wash sale, and a 366-day hold as short-term (apl9000/hq#996).

## [0.6.0] - 2026-12-09

### Testing

- `scripts/coverage.sh` now requires 100% region, function and line
  coverage on every file in `Sources/`, replacing the 90% total-line
  threshold. One commented `EXCLUDED_FILES` list holds the exceptions
  (`HTTPTransport.swift`, `Precondition.swift`). On failure the script lists
  every file and metric below 100%. `COVERAGE_STRICT=0` is for local runs
  only. Coverage counters are atomic, so concurrent sweep tests can't make
  a covered region read as missed. New behaviour tests cover the remaining
  edge and error paths. Unreachable branches were removed, with no change
  to behaviour (apl9000/hq#934).

### Documentation

- Add `CODE_OF_CONDUCT.md` (Contributor Covenant 2.1), `SECURITY.md`, and
  issue and pull request templates under `.github/`. Update
  `CONTRIBUTING.md` and add a research-and-education disclaimer to the
  README (apl9000/hq#859).
- Document `.adjusted` bars with `NoCorporateActions` as the fast
  `MLXBacktestRunner` route for total-return sweeps; raw bars with a
  `CorporateActionSource` fall back to `EventDrivenRunner` (apl9000/hq#937).

### Fixed

- **AthenaData**: Yahoo `.raw` bars are now as-traded; previously splits
  were double-counted when combined with Yahoo corporate actions. OHLC is
  multiplied, and volume divided, by every split after the bar's date, using
  split events through today (`period2` is now one day past `now`, an
  injectable clock on `YahooDataSource.init`). Dividends are reported as
  paid (AAPL 2020-08-07: 0.82, not 0.205). A weekly or monthly `.raw` bar
  that contains a split throws `DataSourceError.unsupportedFormat`.
  `.adjusted` output is unchanged (apl9000/hq#932).
- **AthenaBrokers / AthenaBacktest / AthenaMLX**: a non-zero commission in a
  currency other than the portfolio's base currency no longer vanishes from
  equity (event-driven) or gets subtracted regardless of currency
  (vectorized). `BacktestEngine`, `EventDrivenRunner`, `MLXBacktestRunner`
  and `SimulatedBroker` now all throw
  `BrokerError.commissionCurrencyMismatch(commission:base:)`, and the fill is
  not booked. Zero commissions in any currency are still allowed, so
  `FreeCommission()` keeps working everywhere. In a `Sweep`, a mismatch fails
  only that cell. The default commission of `BacktestConfig` and
  `SimulatedBroker` is now free in the portfolio's base currency instead of
  CAD (apl9000/hq#935).

### Breaking changes

- **AthenaCore**: `Bar.adjustmentFactor` is removed in favour of
  `Bar.priceBasis: PriceBasis` (`.raw` | `.adjusted`, default `.raw`).
  The old field was never read and its doc comment contradicted its
  default (apl9000/hq#847).

  Migration:
  - `Bar(..., adjustmentFactor: nil)` → drop the argument (bars default to `.raw`).
  - Bars that hold split/dividend-adjusted prices →
    `Bar(..., priceBasis: .adjusted)`.
  - Previously encoded `Bar` JSON still decodes. A missing `priceBasis`
    becomes `.raw`, and a legacy `adjustmentFactor` key is ignored.
- **AthenaBrokers**: `SimulatedBroker.processBarOpen(_:)` is now
  `async throws`. `BacktestConfig(commission:)` and
  `SimulatedBroker(commissionModel:)` now take `(any CommissionModel)?`,
  defaulting to `nil` (free in the base currency). `BrokerError` is now
  `Equatable` and has a new case, `commissionCurrencyMismatch(commission:base:)`.
  `Portfolio.baseCurrency` is now `nonisolated` (apl9000/hq#935).

  Migration:
  - `await broker.processBarOpen(bar)` → `try await broker.processBarOpen(bar)`.
  - Exhaustive `switch` over `BrokerError` → add a
    `.commissionCurrencyMismatch` case.
  - A run that now throws `commissionCurrencyMismatch` was silently dropping
    (event-driven) or mixing currencies (vectorized) before. Give the
    commission model the portfolio's currency, for example
    `FixedCommission(amount: 5, currency: .usd)` on a USD backtest or
    `PerShareCommission(currency: .cad)` on a CAD one.
    `QuestradeStockCommission` is CAD-only.
  - Passing a commission model explicitly is source-compatible.
- **AthenaBacktest**: `BacktestEngine.run()` (and therefore
  `EventDrivenRunner` and `MLXBacktestRunner`) now throws
  `BacktestError.adjustedBarsWithCorporateActions(symbols:)` before any
  simulation when any bar in the configured window is `.adjusted` and
  `config.corporateActions` is not `NoCorporateActions`. Before this change,
  each split or distribution was applied twice. In a `Sweep`, the error
  appears as a per-cell `.failure`. Migration: run adjusted data with
  `NoCorporateActions`, or switch to raw bars plus a `CorporateActionSource`.
- **AthenaBacktest**: `BacktestResult.sharpe` is now `Double?`. It returns
  `nil` when the ratio is undefined instead of `0`. Undefined means fewer
  than 3 snapshots, fewer than 2 valid period returns (periods whose prior
  equity is <= 0 are skipped), or zero standard deviation. A `0` Sharpe now
  always means a genuine zero-edge result.
  **Migration:** replace `result.sharpe` with `result.sharpe ?? …`, choosing
  the fallback explicitly, or handle `nil` directly. When ranking sweep cells,
  exclude `nil` cells rather than treating them as `0`.
- **AthenaBacktest**: Sharpe now uses the sample standard deviation
  (`Σ(r − mean)² / (n − 1)`) instead of the population estimator (`/ n`).
  Values shift by a factor of `sqrt((n − 1) / n)`, which is about 0.17% for
  300 daily bars.

### Added

- **AthenaData**: `YahooDataSource` reads bars and corporate actions from
  Yahoo Finance's **unofficial** v8 chart endpoint. It is best-effort: the
  API is undocumented and may break or be rate-limited without notice.
  `prices: .raw | .adjusted` (adjusted uses the same `adjclose / close` rule
  as `CSVDataSource`), `interval: .daily | .weekly | .monthly`, and bars
  dated at the start of the trading day in `timeZone` (America/New_York),
  like `CSVDataSource`. Rows with a `null` field are skipped, and numbers are
  parsed into `Decimal` without going through `Double`.
  `corporateActions(for:from:to:)` returns the response's dividends and
  splits. The transport is the new injectable `HTTPTransport` protocol
  (default `URLSessionTransport`, using `FoundationNetworking` on Linux).
  Tests use recorded fixtures only; a live smoke test runs only with
  `ATHENA_LIVE_TESTS=1`. No new dependencies (apl9000/hq#852).
- **AthenaData**: `DataSourceError` is now `Equatable` and adds
  `.httpStatus(Int)`, `.rateLimited`, `.symbolNotFound(Symbol)` and
  `.unexpectedPayload(String)`.
- **AthenaCore**: `InMemoryCorporateActionSource` serves a fixed list of
  `CorporateActionEvent`s, matched by symbol and calendar day.
- **Examples**: `YahooFetchExample` fetches a symbol's daily history and
  writes `./data/<SYMBOL>.csv`. It needs the network, so CI builds it but
  never runs it.
- **Tooling**: `scripts/coverage.sh` also requires 100% region, function and
  line coverage of `Sources/AthenaData/YahooDataSource.swift`.
  `URLSessionTransport` is in its own file and excluded, because only the
  live test can exercise it.
- **AthenaData**: `DataSourceValidator` compares any two `DataSource`s
  over a date window and returns a `ValidationReport` of `DataDiscrepancy`
  values: missing days on either side, OHLC and volume differences beyond a
  `ValidationTolerance` (defaults: 5 bps on prices, 5% on volume, measured as
  `|a − b| / max(|a|, |b|)`), a single `priceBasisMismatch` when raw and
  adjusted bars are mixed (price comparison is then skipped), and invalid
  bars (`price <= 0`, `high < low`, close outside `[low, high]`,
  `volume < 0`, duplicate dates). Bars are matched by calendar day, and
  `suspectedSplitDates` flags mismatched closes whose ratio is close to a
  common split ratio. Errors from either source propagate. No network
  access needed (apl9000/hq#854).
- **AthenaCore**: `PriceBasis` enum.
- **AthenaData**: `CSVDataSource(prices:)`. With `.adjusted`, each row is
  scaled by `Adj Close / Close` and the source emits `.adjusted` bars; the
  file must have an `Adj Close` column. New
  `DataSourceError.missingColumn(String)`.
- **AthenaBacktest**: `BacktestResult.sharpe(riskFreeRate:periodsPerYear:)`.
  It takes an annual risk-free rate, applied per period as
  `riskFreeRate / periodsPerYear`, and an annualization factor (252 daily,
  52 weekly, 12 monthly). It returns `nil` when `periodsPerYear <= 0`. The
  `sharpe` property is shorthand for `sharpe(riskFreeRate: 0, periodsPerYear: 252)`.
- **AthenaBacktest**: `BacktestResult` reporting metrics, computed from
  `snapshots` / `fills` so the event-driven and MLX paths share them:
  `drawdownDuration` (longest time below a prior equity peak, open drawdown
  counted to the last snapshot), `currentDrawdownDuration`, `roundTripCount`
  (per-symbol net position returning to zero, flips through zero included,
  open positions excluded) and `correlation(to:)` (Pearson correlation of
  simple period returns on timestamp-joined snapshots; `nil` with fewer than
  3 overlapping returns or zero variance). (apl9000/hq#851)
- **AthenaSweep**: `ParameterSpace.grid(_:where:)` keeps only grid cells that
  satisfy a constraint such as `fast < slow`, so degenerate cells never run
  or count as trials.
- **AthenaSweep**: `ParameterSpace.random(axes:count:seed:unique:where:)`
  adds optional de-duplication and a constraint. `count` is the number of
  accepted sets. Rejection sampling stops after `max(count * 100, 10_000)`
  attempts and returns the sets found so far, which may be fewer than
  `count`. `random(axes:count:seed:)` output is unchanged for a given seed.
- **AthenaSweep**: `ParameterSpace.filter(_:)` returns a space with only the
  matching sets.
- **AthenaSweep**: `ParameterSpace.distinctCount` — the number of distinct
  sets. Use it as the trial count N in multiple-testing and deflated-Sharpe
  reporting.

### Fixed

- **AthenaData**: `CSVDataSource` now reads columns by header name
  (case-insensitive, any order), so the 7-column Yahoo Finance export
  (`Date,Open,High,Low,Close,Adj Close,Volume`) loads instead of throwing
  `malformedRow`. 6-column files behave exactly as before.

## [0.5.0] - 2026-10-15

The "MLX vectorized engine release". Adds the `AthenaMLX` module with
`MLXBacktestRunner` — a `BacktestRunner` that batches every
`VectorizableStrategy + NoTaxes + NoCorporateActions + single-symbol` cell
through a pure-Swift vectorized fill simulator instead of spinning up the
full actor-based event loop. Non-qualifying cells (non-`VectorizableStrategy`,
non-`NoTaxes`, non-`NoCorporateActions`, or multi-symbol) fall back silently
to `EventDrivenRunner` per cell. The v0.4 `Sweep` surface is unchanged;
switching to the fast path is one line.

### Added

- **AthenaCore**: `VectorizableStrategy` — opt-in protocol for strategies
  that can provide a `signals(for:) -> [Bool]` method. `true` = long
  (fully in); `false` = flat (fully out). A `false → true` transition
  triggers a buy at the next bar's open; `true → false` triggers a sell
  at the next bar's open. A transition on the final bar is not filled.
  The `Strategy` event methods remain fully available.
- **AthenaMLX**: New library product. `MLXBacktestRunner` conforming
  to `BacktestRunner` — a drop-in replacement for `EventDrivenRunner`
  in any `Sweep.init(runner:)` call. Routes `VectorizableStrategy +
  NoTaxes + NoCorporateActions + single-symbol` cells through
  `VectorizedFillSimulator`; all other cells fall back to
  `EventDrivenRunner` transparently.
- **AthenaMLX**: `VectorizedFillSimulator` — internal type that runs the
  full buy/sell/snapshot loop over a signal array without actor overhead.
  Supports `CommissionModel` and `SlippageModel` pass-through. Surfaces
  `VectorizedFillSimulatorError.signalCountMismatch` as a per-cell
  `SweepError` rather than a crash.
- **AthenaMLX**: Vectorized indicators — `VectorizedSMA`, `VectorizedEMA`,
  `VectorizedRSI` (Wilder's smoothed), `VectorizedBollingerBands`. All
  internal to `AthenaMLX`; exact `Decimal` parity with `AthenaIndicators`
  (SMA/EMA/RSI) and ≤ 1e-9 parity for BollingerBands (shared
  `Double`-bridged `sqrt`).
- **AthenaMLX**: `SignalFilter` protocol + `DebounceFilter` — post-process
  a strategy's boolean signal array before it reaches the fill simulator.
  `DebounceFilter(minBars:)` suppresses flips within `minBars` of the
  previous flip, reducing commission churn.
- **Tests/AthenaMLXTests**: Full test suite — `MLXBacktestRunnerTests`
  (conformance, single-cell, result-shape), `VectorizedFillSimulatorTests`
  (fill timing, quantity, slippage, commission, snapshots),
  `VectorizedIndicatorParityTests` (SMA/EMA/RSI/BB vs scalar),
  `MLXFallbackTests` (non-VectorizableStrategy and non-NoTaxes paths),
  `MLXRunnerValueEquivalenceTests` (cell-level and sweep-level equivalence),
  `MLXEquivalenceGateTests` (canonical golden-master CI fixture, pinned to
  `Xoshiro256**` seed `0xA1B2_C3D4`), `SignalFilterTests` (DebounceFilter),
  and signal-mismatch error-isolation tests (too few / too many signals
  throw a typed `VectorizedFillSimulatorError`, isolated as a per-cell
  `.failure` in a multi-cell `Sweep`).
- **MLXSweepExample**: Worked example demonstrating the one-line runner
  swap. Runs the same MA-crossover grid sweep twice — once with
  `EventDrivenRunner` and once with `MLXBacktestRunner` — printing
  timing and result tables side by side.
- **CI**: Linux build-and-test job (`swift:5.10` container) alongside the
  macOS build, test, and coverage gate.

### Fixed

- **AthenaBrokers**: `QuestradeStockCommission` no longer traps on
  locales that use `,` as the decimal separator (e.g. `de_DE`, `fr_FR`).
  Its constants are now built from exact integer `Decimal` arithmetic
  instead of force-unwrapped `Decimal(string:)`.
- **AthenaData**: `CSVDataSource` and `CSVCorporateActionSource` parse
  price and value fields with a cached `en_US_POSIX` locale, so valid
  rows are no longer rejected as `malformedRow` on non-US locales.

### Design notes

- **One-line swap.** Adopting `MLXBacktestRunner` requires only changing
  the `runner:` argument to `Sweep.init`. No strategy changes, no
  conditional compilation, no platform guards in user code.
- **Transparent fallback.** Cells that are not fast-path eligible
  (non-`VectorizableStrategy`, non-`NoTaxes`, non-`NoCorporateActions`,
  or multi-symbol) are silently routed to `EventDrivenRunner` per cell.
  The caller never needs to detect or handle the dispatch.
- **Platform agnostic.** `MLXBacktestRunner` is available on all platforms
  (macOS, iOS, Linux). The pure-Swift vectorized path runs everywhere; a
  future release will add MLX GPU tensor dispatch behind
  `#if canImport(MLX)` on Apple Silicon for additional throughput.
- **Tax-regime sweeps fall back.** `CanadianACB` and `USWashSale` sweeps
  always use `EventDrivenRunner` per cell; the vectorized path is for
  `NoTaxes` only and does not support retroactive reconciliation.
- **Equivalence gate.** `MLXEquivalenceGateTests` pins vectorized sweep
  results against golden values from a seeded 300-bar fixture. CI fails
  if vectorized and event-driven fill structure diverges.

### Known limitations

- MLX GPU tensor dispatch is not yet active. The current vectorized path
  is a tight pure-Swift loop — faster than the actor event-loop for large
  sweeps, but not Apple-Silicon GPU-accelerated. A future release adds
  `#if canImport(MLX)` tensor dispatch.
- Long-only / flat positions only. Short positions, leverage, and sized
  positions are out of v0.5 scope.
- Vectorized indicator coverage: SMA, EMA, RSI, Bollinger Bands only.
  Strategies using MACD, ATR, or custom indicators fall back to the
  event-driven path automatically.
- Multi-symbol strategies are not fast-path eligible in v0.5.
- Walk-forward helpers and benchmark harnesses are out of v0.5 scope.

## [0.4.0] - 2026-05-03

The "parameter sweep release". Adds `AthenaSweep` — parallel parameter
sweeps over a grid or random sample of strategy configurations.

### Added

- **AthenaSweep**: `BacktestRunner` protocol (abstraction over running
  one strategy over one set of bars), `EventDrivenRunner` (default
  implementation wrapping `BacktestEngine`), `StrategyFactory` protocol
  + `ClosureStrategyFactory`, `ParameterSet` (a single point in
  parameter space), `AnySendableValue` (type-erased Sendable value),
  `ParameterAxis` (one named axis with discrete values),
  `ParameterSpace` (enumerated `ParameterSet`s — `.grid()` for
  Cartesian products, `.random()` for seeded random sampling),
  `Sweep` (parallel execution bounded by `concurrency`), `SweepResult`,
  `SweepError`.
- **ParameterSweepExample**: Demonstrates a 3×3 MA-crossover grid sweep
  on 1 000 synthetic daily bars, printing a return/drawdown/Sharpe/fills
  table and highlighting the best Sharpe combination.
- **AthenaSweepTests**: `ParameterSpaceTests` (grid, random, empty-axis
  edge cases) and `SweepTests` (concurrency, ordering, failure isolation).

### Design notes

- **Concurrency-bounded.** `Sweep` dispatches one backtest per
  `ParameterSet` using a task-group semaphore capped at
  `ProcessInfo.activeProcessorCount` to prevent memory thrashing on
  large grids.
- **Order-preserving.** `Sweep.run()` returns results in the same order
  as `space.sets` regardless of completion order.
- **Failure-isolated.** Per-cell errors land in `SweepResult.Outcome.failure`
  without aborting the rest of the sweep.

## [0.3.0] - 2026-04-29

The "Tax Realism Release". Adds pluggable tax accounting via a
`TaxRegime` protocol with two implementations: **Canadian ACB with the
superficial-loss rule** and **US FIFO with the wash-sale rule and
short-term/long-term classification**. Additive and back-compatible —
existing v0.2 strategies that don't set `taxRegime` get the `NoTaxes`
default and behave identically.

### Added

- **AthenaCore**: `TaxLot` (per-share basis with `washSaleAdjustment`),
  `Disposition` (per-sale realized P&L with `holdingPeriod`,
  `washSaleDisallowed`, and `taxableRealizedPnL`), `HoldingPeriod`
  (`.shortTerm`/`.longTerm` with strict > 365-day classification),
  `TaxYearSummary` (per-year per-currency aggregation with gross
  gain/loss, ST/LT split, and washed amounts), `TaxRegime` protocol
  with `dispose(fill:lots:)` and `reconcileDisallowance(...)` hooks,
  `NoTaxes` default. `Portfolio` gains `lots` (live FIFO inventory) and
  `lotHistory` (immutable audit log); both are populated on buy fills
  and consumed/scaled by sells and splits — only when a tax regime is
  set.
- **AthenaCore (TaxRegimes)**: `CanadianACB` (pooled basis at sale time
  per CRA convention + superficial-loss disallowance), `USWashSale`
  (FIFO lot consumption + ST/LT classification + wash-sale
  disallowance). Both regimes share a generic ±30-day reconciliation
  helper.
- **AthenaBrokers**: `SimulatedBroker.taxRegime` init parameter and
  `recordedDispositions()` accessor; provisional dispositions are
  recorded during the run and reconciled at end-of-backtest.
- **AthenaBacktest**: `BacktestConfig.taxRegime`. `BacktestResult`
  gains `dispositions: [Disposition]`, `taxYearSummaries:
  [TaxYearSummary]`, and `finalLots: [TaxLot]` (all default-empty for
  back-compat). Engine performs end-of-run reconciliation so
  forward-looking 30-day rules can adjust earlier dispositions.
- **TaxAwareExample**: demonstrates US wash-sale triggering with full
  loss disallowance and replacement-lot basis adjustment.

### Design notes

- **Forward-looking reconciliation.** Wash-sale and superficial-loss
  rules can't be settled at the time of sale because a replacement
  purchase 20 days later would retroactively disallow the loss. The
  broker records provisional dispositions; the engine asks the regime
  to reconcile them once the run ends and the full ±30-day window has
  materialized.
- **Lot work is conditional.** When `taxRegime` is `NoTaxes`, the
  Portfolio does zero lot work — v0.2 callers see no overhead and no
  behavioral change.
- **CanadianACB uses pooled basis** at the moment of sale (matching
  CRA convention and the existing `Position.avgCost` field), but still
  walks lots FIFO to attribute open-dates for reporting.
- **A lot can't replace itself.** Reconciliation skips lots whose
  `openDate` matches the disposition's `openDate` so the lot being
  sold isn't mistakenly counted as its own replacement.

### Known limitations

- FIFO only; specific-identification deferred.
- Tax events use the disposition currency; cross-currency reporting
  (USD dispositions → CAD home currency) deferred to multi-currency
  release.
- Single-portfolio model — spousal-account ACB pooling out of scope.
- Stock dividends, DRIP, and return-of-capital still deferred.

## [0.2.0] - 2026-04-28

The "Correctness Release". Closes two known v0.1 limitations: stop/stop-limit
order fills and corporate actions (splits + cash dividends). Additive,
non-breaking — existing v0.1 strategies continue to work unchanged.

### Added

- **AthenaBrokers**: stop and stop-limit order fill semantics in
  `SimulatedBroker`. Stops trigger when bar high/low crosses the stop
  price; gap-throughs fill at the open as worst-case. Stop-limits convert
  to a limit order at the limit price on trigger; gap-through-limit
  fills at open if open is on the favorable side, otherwise fills at
  limit if reached intra-bar.
- **AthenaCore**: `CorporateAction` enum (`.split(ratio:)`,
  `.cashDividend(perShare:)`), `CorporateActionEvent`,
  `CorporateActionSource` protocol, `NoCorporateActions` default.
  `Portfolio` gains `applySplit(symbol:ratio:)` (multiplies share count,
  divides per-share ACB; total cost basis preserved) and
  `applyCashDividend(symbol:perShare:)` (credits cash, no ACB change).
- **AthenaData**: `CSVCorporateActionSource` reading
  `Date,Symbol,Type,Value` schema with `split` and `cashDividend` types.
- **AthenaBacktest**: `BacktestConfig.corporateActions` parameter; engine
  applies actions at the start of each bar before broker fills and
  indicator updates.
- **ProtectiveStopExample**: demonstrates a buy-and-hold position with a
  10% protective stop using a GTC sell stop order.

### Design notes

- **Position adjustment, not price adjustment.** Bars stay raw; positions
  and cash adjust on ex-date. Strategies see real prices (matching live
  trading). If you use pre-adjusted bars (e.g. Yahoo "Adj Close"), simply
  omit a corporate-action source.

### Known limitations

- Spin-offs not yet supported (complex ACB allocation, deferred).
- Stock dividends and DRIP reinvestment not yet supported.
- Return-of-capital tax treatment deferred to a future TaxRegime release.
- Multi-currency FX adjustments on USD dividends deferred to multi-currency
  phase.
- No tax-aware accounting (deferred to a future release).
- macOS only in CI; Linux support is best-effort.
- Real market data is not committed; users provide their own.

## [0.1.0] - 2026-04-27

Initial public release.

### Added

- **AthenaCore**: `Symbol`, `Currency`, `Money`, `Bar`, `Order`, `OrderType`,
  `TimeInForce`, `Side`, `Fill`, `Position`, `Portfolio` (actor with
  ACB-tracked positions), `Clock` protocol with `SystemClock` and
  `BacktestClock`, `Strategy` protocol, `StrategyContext`, `Broker` protocol,
  `BrokerError`, `IndicatorProvider` protocol.
- **AthenaIndicators**: incremental `SMA`, `EMA`, `RSI` (Wilder's smoothing),
  `MACD`, `BollingerBands`, `ATR` (Wilder's smoothing). `IndicatorCache`
  actor exposing all six via `IndicatorProvider` with per-symbol isolation.
- **AthenaBrokers**: `SimulatedBroker` with next-bar-open market fills and
  intra-bar limit fills. `CommissionModel` implementations: `FreeCommission`,
  `FixedCommission`, `PerShareCommission`, `QuestradeStockCommission`.
  `SlippageModel` implementations: `NoSlippage`, `FixedBpsSlippage`,
  `VolumeImpactSlippage`.
- **AthenaData**: `CSVDataSource` for Yahoo Finance-format daily OHLCV CSVs
  with date-range filtering.
- **AthenaBacktest**: `BacktestEngine` actor wiring portfolio, broker,
  indicators, strategy, and clock. `BacktestResult` with `totalReturn`,
  `maxDrawdown`, and `sharpe`.
- **MACrossoverExample**: end-to-end example running a 50/200 simple moving
  average crossover strategy on SPY daily bars.
- **BuyAndHoldExample**: baseline benchmark — buy on bar 1, hold to the end.
- **RSIMeanReversionExample**: RSI(14) oversold/overbought entries on SPY.
- **BollingerBreakoutExample**: long on close above the upper Bollinger band,
  exit on a return to the middle band.
- **MACDSignalExample**: MACD(12,26,9) signal-line crossover, with state
  tracking so trades fire only on transitions.
- **CI**: GitHub Actions workflow running build, test, and ≥90% line
  coverage gate on every push and PR.
- **CD**: GitHub Actions workflow producing a release on every `v*.*.*` tag,
  with notes auto-extracted from this changelog.
- Apache 2.0 license, README, and CONTRIBUTING guide.

### Known limitations

- macOS only in CI; Linux support is best-effort.
- Real market data (`data/SPY.csv`) is not committed; users provide their own.

[Unreleased]: https://github.com/apl9000/athena/compare/v0.6.0...HEAD
[0.6.0]: https://github.com/apl9000/athena/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/apl9000/athena/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/apl9000/athena/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/apl9000/athena/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/apl9000/athena/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/apl9000/athena/releases/tag/v0.1.0
