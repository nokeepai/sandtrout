#!/bin/sh
# Generates Sources/Runner/main.swift calling every test method of the given test files.
out=Sources/Runner/main.swift
{
  echo 'import Foundation'
  echo 'import AppKit'
  echo 'import XCTest'
  echo '@testable import Sandtrout'
  echo 'if ProcessInfo.processInfo.environment["TAKO_CAPTURE_UI"] != nil { _ = NSApplication.shared }'
  echo 'var passed = 0, failed = 0'
  echo '@MainActor func run<T: XCTestCase>(_ name: String, _ make: @MainActor () -> T, _ body: @MainActor (T) async throws -> Void) async {'
  echo '  let before = XCTestShim.failures.count; let t = make(); t.setUp()'
  echo '  do { try await body(t) } catch { XCTestShim.failures.append("\(name): threw \(error)") }'
  echo '  t.runTeardownBlocks()'
  echo '  t.tearDown()'
  echo '  if XCTestShim.failures.count == before { passed += 1; print("PASS \(name)") } else { failed += 1; print("FAIL \(name)"); for f in XCTestShim.failures[before...] { print("   \(f)") } }'
  echo '  fflush(stdout)'
  echo '}'
  # A single async main with hundreds of suspension points takes several GB
  # to compile. Keep the same order and isolate the work for each test file.
  n=0
  for f in "$@"; do
    n=$((n+1))
    echo "@MainActor func runSuite$n() async {"
    awk '/final class [A-Za-z]+: XCTestCase/ { match($0, /class [A-Za-z]+/); cls = substr($0, RSTART+6, RLENGTH-6) }
         /^    (@MainActor )?func test[A-Za-z0-9_]*\(\)/ {
           match($0, /test[A-Za-z0-9_]*/)
           m = substr($0, RSTART, RLENGTH)
           call = ($0 ~ / throws/ ? "try " : "") ($0 ~ / async/ ? "await " : "")
           printf "  await run(\"%s.%s\", { %s() }) { %s$0.%s() }\n", cls, m, cls, call, m
         }' "$f"
    echo '}'
    echo "await runSuite$n()"
  done
  echo 'print("\(passed) passed, \(failed) failed")'
  echo 'exit(failed == 0 ? 0 : 1)'
} > "$out"
