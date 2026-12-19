#!/bin/zsh
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
testdir=$(mktemp -d "$PWD/build/test.XXXXXX")
swiftc -j 4 -O -swift-version 5 -target arm64-apple-macos13.0 -D TESTING Sources/{Models,SystemProbe,Maintenance,Cleanup,Actions,Monitoring,SmartOptimizer,Optimizer}.swift Tests/main.swift -o "$testdir/checks" -framework AppKit
(cd "$testdir" && ./checks)
