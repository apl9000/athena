// Argument checks for Athena's public API.
//
// `precondition(cond, "message")` compiles the message into a closure at
// every call site, and that closure only runs when the check fails. A
// failing precondition kills the test process before it can write its
// coverage profile, so those closures can never show as covered.
//
// Call sites use `athenaPrecondition` instead: it takes the message as a
// plain value, so callers have no closure, and the one closure left is the
// `precondition` below. This file is on `EXCLUDED_FILES` in
// scripts/coverage.sh for that reason (apl9000/hq#934).

/// Same check as `precondition(condition, message)`: traps with `message`
/// when `condition` is false, in debug and release builds alike.
package func athenaPrecondition(
    _ condition: Bool,
    _ message: String,
    file: StaticString = #file,
    line: UInt = #line
) {
    precondition(condition, message, file: file, line: line)
}
