#!/bin/sh
set -eu
if [ "$#" -ne 1 ]; then
    echo 'Usage: scripts/render-menu-previews.sh OUTPUT_DIR' >&2
    exit 15
fi
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
mkdir -p "$1"
output=$(CDPATH= cd -- "$1" && pwd)
mkdir -p "$output/module-cache"
swiftc -swift-version 5 -D TESTING -module-cache-path "$output/module-cache" \
    -o "$output/render-menu-previews" \
    "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" \
    "$root/Sources/MenuModel.swift" "$root/Sources/MenuView.swift" \
    "$root/Tests/TestSource.swift" "$root/Tests/AppStandins.swift" "$root/Tests/MenuPreviews.swift"
"$output/render-menu-previews" "$output"
# Require the quit-related states as well as the ordinary menu states.
for state in ready recording reopen-the-app quitting error needs-microphone; do
    test -s "$output/$state.png"
done
