#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
root=$(pwd)
mkdir -p .build/module-cache
./scripts/build.sh
./scripts/build-app.sh .build/app
swiftc -swift-version 5 -D TESTING -module-cache-path .build/module-cache -o .build/test-recorder "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" "$root/Sources/Main.swift" "$root/Tests/TestSource.swift"
swiftc -swift-version 5 -D TESTING -module-cache-path .build/module-cache -o .build/tests "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" "$root/Tests/TestSource.swift" "$root/Sources/MenuModel.swift" "$root/Tests/AppStandins.swift" "$root/Tests/AppTests.swift" "$root/Tests/Tests.swift"
.build/tests
swiftc -swift-version 5 -D TESTING -module-cache-path .build/module-cache -o .build/app-main-tests \
    "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" \
    "$root/Tests/TestSource.swift" "$root/Sources/MenuModel.swift" "$root/Tests/AppStandins.swift" \
    "$root/Sources/AppMain.swift" "$root/Tests/AppMainStandins.swift" "$root/Tests/AppMainTests.swift"
.build/app-main-tests
