#!/bin/zsh
# Runs every test in Tests/ without launching the app or an XCTest host.
#
# Sources + tests are compiled together with a tiny XCTest shim into one binary that runs with an isolated
# HOME, so the real ~/Library settings, credentials file and macOS permissions are never touched.
# Usage: scripts/run-tests.sh [-v]     (-v prints every test name)
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
WORK="$ROOT/build/test-harness"
DD="$ROOT/build/test-dd"
PRODUCTS="$DD/Build/Products/Debug"

# KeyboardShortcuts (the one SPM dependency) is needed as an object file; a Debug build produces it.
if [[ ! -f "$PRODUCTS/KeyboardShortcuts.o" ]]; then
  xcodegen generate >/dev/null
  xcodebuild -project OpticCue.xcodeproj -scheme OpticCue -configuration Debug -derivedDataPath "$DD" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build | grep -E "error:|BUILD (SUCCEEDED|FAILED)"
fi

rm -rf "$WORK"; mkdir -p "$WORK/src" "$WORK/home"
find "$ROOT/Sources" -name "*.swift" -exec cp {} "$WORK/src/" \;
for f in "$ROOT"/Tests/*.swift; do cp "$f" "$WORK/src/T_$(basename "$f")"; done
sed -i '' 's/^@main$//' "$WORK/src/OpticCueApp.swift"
sed -i '' -e '/^import XCTest$/d' -e '/^@testable import OpticCue$/d' "$WORK"/src/T_*.swift
for f in "$WORK"/src/T_*.swift; do sed -i '' '1s/^/import Foundation\nimport AppKit\n/' "$f"; done
cp "$ROOT/scripts/testing/XCTestShim.swift" "$WORK/src/ZZ_XCTShim.swift"
python3 "$ROOT/scripts/testing/generate_runner.py" "$WORK/src"

if ! xcrun swiftc -swift-version 6 -parse-as-library -Onone -target arm64-apple-macos14.0 \
    -I "$PRODUCTS" "$PRODUCTS/KeyboardShortcuts.o" "$WORK"/src/*.swift -o "$WORK/runner" 2> "$WORK/compile.log"; then
  grep -E "error:" "$WORK/compile.log" | head -40
  exit 1
fi

cd "$WORK"
if [[ "${1:-}" == "-v" ]]; then
  HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" ./runner
else
  HOME="$WORK/home" CFFIXED_USER_HOME="$WORK/home" ./runner | grep -vE "^  ✓ "
fi
