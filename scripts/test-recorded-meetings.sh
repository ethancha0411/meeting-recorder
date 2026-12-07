#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p .build/module-cache
swiftc -swift-version 5 -D TESTING -module-cache-path .build/module-cache -o .build/recorded-test-recorder "$PWD/Sources/Core.swift" "$PWD/Sources/Capture.swift" "$PWD/Sources/Session.swift" "$PWD/Sources/Main.swift" "$PWD/Tests/TestSource.swift"
exec python3 scripts/recorded-meetings.py "$@"
