#!/usr/bin/env bash
# Runs swift test with code coverage and requires 100% region, function and
# line coverage for every Swift file under Sources/, except the files on
# EXCLUDED_FILES below (apl9000/hq#934). Used both locally (`make coverage`)
# and by CI.
#
# Swift's llvm-cov reports no branch data, so region coverage is the branch
# metric: an untaken guard/else, early return or `??` right-hand side shows
# as a missed region.
#
# COVERAGE_STRICT=0 reports failures without failing the run. It is for
# local use only; CI must never set it.
set -euo pipefail

STRICT="${COVERAGE_STRICT:-1}"

# Files that need not reach 100%. Every entry needs a reason.
EXCLUDED_FILES=(
  # URLSessionTransport.get needs a real network, so only the opt-in live
  # test (ATHENA_LIVE_TESTS=1, never set in CI) exercises it. The transport
  # lives in its own file so that this is the only code excluded.
  Sources/AthenaData/HTTPTransport.swift
  # athenaPrecondition's message closure runs only when a precondition
  # fails, which kills the test process before it writes coverage. Call
  # sites use the helper so they carry no such closure themselves.
  Sources/AthenaCore/Precondition.swift
)

cd "$(dirname "$0")/.."

# macOS runs llvm-cov through xcrun; Linux toolchains ship it on PATH.
if command -v xcrun >/dev/null 2>&1; then
  LLVM_COV=(xcrun llvm-cov)
else
  LLVM_COV=(llvm-cov)
fi

echo "==> Running tests with coverage instrumentation..."
# Atomic counters: Sweep runs backtests concurrently, and plain counter
# increments race. llvm-cov derives an else/`:` region's count as
# parent minus then-branch, so lost parent increments can make a covered
# region read 0 on some runs (seen on Brokers.swift's makeFill).
swift test --enable-code-coverage \
  -Xswiftc -Xllvm -Xswiftc -instrprof-atomic-counter-update-all

BIN_PATH="$(swift build --show-bin-path)"
PROFDATA="${BIN_PATH}/codecov/default.profdata"
if [ ! -f "$PROFDATA" ]; then
  echo "ERROR: coverage profile not found at $PROFDATA" >&2
  exit 1
fi

XCTEST_BUNDLE="$(find "$BIN_PATH" -maxdepth 1 -name '*PackageTests.xctest' | head -n 1)"
if [ -z "$XCTEST_BUNDLE" ]; then
  echo "ERROR: no *PackageTests.xctest bundle found in $BIN_PATH" >&2
  exit 1
fi
if [ -d "$XCTEST_BUNDLE" ]; then
  TEST_BIN="${XCTEST_BUNDLE}/Contents/MacOS/$(basename "$XCTEST_BUNDLE" .xctest)"
else
  TEST_BIN="$XCTEST_BUNDLE"  # Linux: the .xctest is the executable itself
fi
if [ ! -x "$TEST_BIN" ]; then
  echo "ERROR: test binary not executable: $TEST_BIN" >&2
  exit 1
fi

SOURCE_FILES=$(find Sources -name '*.swift' -type f | sort)

echo "==> Generating LCOV report..."
"${LLVM_COV[@]}" export \
  -format=lcov \
  -instr-profile "$PROFDATA" \
  "$TEST_BIN" \
  $SOURCE_FILES > coverage.lcov

echo "==> Per-file coverage:"
"${LLVM_COV[@]}" report \
  -instr-profile "$PROFDATA" \
  "$TEST_BIN" \
  $SOURCE_FILES \
  -use-color=false

is_excluded() {
  local f
  for f in "${EXCLUDED_FILES[@]}"; do
    [ "$f" = "$1" ] && return 0
  done
  return 1
}

# ── Per-file 100% gate ──────────────────────────────────────────────────────
echo ""
echo "==> Per-file 100% coverage gate (regions, functions, lines):"
FAILURES=()
for f in $SOURCE_FILES; do
  if is_excluded "$f"; then
    echo "    $f: excluded"
    continue
  fi
  # A file with no executable code (only protocols or type declarations)
  # has no coverage record; a single-file report would then fall back to
  # the project total.
  if ! grep -q "^SF:.*/${f}\$" coverage.lcov; then
    echo "    $f: no executable code"
    continue
  fi
  # TOTAL columns: TOTAL Regions Missed Cover Functions Missed Cover Lines Missed Cover ...
  ROW=$("${LLVM_COV[@]}" report \
    -instr-profile "$PROFDATA" \
    "$TEST_BIN" \
    "$f" \
    -use-color=false | awk '/^TOTAL/ {print $4, $7, $10}')
  read -r REGIONS FUNCTIONS LINES <<< "$ROW"
  if [ -z "$LINES" ]; then
    FAILURES+=("$f: no coverage data (is the file compiled into a target?)")
    continue
  fi
  echo "    $f: regions ${REGIONS}, functions ${FUNCTIONS}, lines ${LINES}"
  MISSED=()
  [ "$REGIONS" != "100.00%" ] && MISSED+=("regions ${REGIONS}")
  [ "$FUNCTIONS" != "100.00%" ] && MISSED+=("functions ${FUNCTIONS}")
  [ "$LINES" != "100.00%" ] && MISSED+=("lines ${LINES}")
  if [ "${#MISSED[@]}" -gt 0 ]; then
    FAILURES+=("$f: $(IFS=,; echo "${MISSED[*]}" | sed 's/,/, /g')")
  fi
done

if [ "${#FAILURES[@]}" -gt 0 ]; then
  echo "" >&2
  echo "FAIL: ${#FAILURES[@]} file(s) below 100% coverage:" >&2
  for line in "${FAILURES[@]}"; do
    echo "    $line" >&2
  done
  if [ "$STRICT" = "0" ]; then
    echo "COVERAGE_STRICT=0: not failing the run (local use only)." >&2
    exit 0
  fi
  exit 1
fi
echo "PASS: every non-excluded file in Sources/ is at 100% coverage"
