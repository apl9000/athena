# Contributing to Athena

Thanks for your interest. Athena is a Swift backtesting engine maintained by
Rives Cloud Solutions. This guide describes how to contribute productively.

By taking part you agree to follow our [Code of Conduct](CODE_OF_CONDUCT.md).
To report a security vulnerability, do not open a public issue; follow
[SECURITY.md](SECURITY.md) instead.

## Ground rules

1. **Correctness over cleverness.** Numerical results must match a reference
   implementation (Python `pandas-ta`, `ta-lib`) within reasonable floating
   point tolerance. PRs adding indicators must include a test with a hand-
   computable or reference-pinned expected value.
2. **No new dependencies without discussion.** Open an issue first.
3. **Public API is sacred.** Breaking changes require a major version bump.
   Pre-1.0 we are more flexible, but document everything in `CHANGELOG.md`.
4. **All code is Apache-2.0.** By submitting a PR you agree your contribution
   is licensed under the project's license.

## Development workflow

```bash
# 1. Fork and clone
git clone https://github.com/<you>/athena.git
cd athena

# 2. Build
swift build

# 3. Run tests
swift test

# 4. Run the coverage gate (required before submitting a PR)
./scripts/coverage.sh

# 5. Run an example end-to-end (optional but recommended).
#    Put daily SPY history at ./data/SPY.csv first; see the README's
#    Quick start for one way to fetch it.
swift run MACrossoverExample
```

`make build`, `make test`, and `make coverage` wrap the same commands.

## Opening a pull request

1. Create a branch from `main` in your fork.
2. Make your change, with tests.
3. Run the checklist below.
4. Push the branch and open a pull request against `apl9000/athena:main`.
   The pull request template asks for a summary, how you tested the change,
   and the checklist.
5. CI builds and tests on macOS and Linux and enforces the coverage gate. All
   checks must pass before the pull request can be merged.

### Coverage gate

`./scripts/coverage.sh` requires 100% region, function and line coverage on
every file in `Sources/`. Swift's llvm-cov reports no branch data, so region
coverage is the branch metric: an untaken `guard`/`else`, early return or `??`
fallback is a missed region. On failure the script lists every file below 100%
and the metrics it missed.

- Cover a gap with a test that asserts a result or error. A test that only
  runs a line to raise the number is not accepted.
- If a branch can't be reached, remove it rather than testing it.
- Use `athenaPrecondition` (in `AthenaCore`) for argument checks, not
  `precondition`: its message closure can't be covered in-process.
- A file goes on `EXCLUDED_FILES` only with a comment giving the reason, and
  review must approve it.
- `COVERAGE_STRICT=0 ./scripts/coverage.sh` reports failures without failing,
  for local use only. CI never sets it.

## Pull request checklist

Before opening a PR:

- [ ] `swift build` is clean (no warnings introduced).
- [ ] `swift test` passes.
- [ ] `./scripts/coverage.sh` passes: every file in `Sources/` (except `EXCLUDED_FILES`) is at 100% region, function and line coverage, with tests that assert behaviour.
- [ ] New public types and functions have doc comments.
- [ ] `CHANGELOG.md` has an entry under `## [Unreleased]`.
- [ ] Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/).
- [ ] Branch name is `<type>/short-kebab-description`.

## Commit format

```
<type>[optional scope]: <description>
```

Valid types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`, `test`,
`build`, `ci`, `chore`. Examples:

```
feat(indicators): add Bollinger Bands
fix(backtest): drawdown computation off-by-one on flat curves
docs: clarify indicator warmup semantics
```

## Reporting bugs

Open an issue using the **Bug report** template, with:

- Swift version (`swift --version`)
- OS and version (macOS or Linux)
- Minimal reproducer (a small `main.swift` is best)
- Expected vs actual behavior

## Scope

See the README's Status section for what the current release covers and what
is planned.

If you're unsure whether a contribution fits, open an issue first.
