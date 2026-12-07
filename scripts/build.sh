#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
mkdir -p .build/module-cache
swiftc -swift-version 5 -module-cache-path .build/module-cache -o .build/meeting-listener "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" "$root/Sources/Main.swift"
