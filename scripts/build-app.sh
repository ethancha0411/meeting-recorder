#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
output=${1:-"$root/.build/app"}
mkdir -p "$output"
output=$(CDPATH= cd -- "$output" && pwd)
app="$output/Meeting Recorder.app"
mkdir -p "$app/Contents/MacOS" "$output/module-cache"
swiftc -swift-version 5 -module-cache-path "$output/module-cache" \
    -o "$app/Contents/MacOS/MeetingRecorder" \
    "$root/Sources/Core.swift" "$root/Sources/Capture.swift" "$root/Sources/Session.swift" \
    "$root/Sources/MenuModel.swift" "$root/Sources/MenuView.swift" "$root/Sources/AppMain.swift"
cat > "$app/Contents/Info.plist" <<'PLIST'
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>io.github.ethancha0411.meeting-recorder</string>
<key>CFBundleName</key><string>Meeting Recorder</string>
<key>CFBundleDisplayName</key><string>Meeting Recorder</string>
<key>CFBundleExecutable</key><string>MeetingRecorder</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSUIElement</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Record your voice into me.wav during a meeting you start.</string>
<key>NSAudioCaptureUsageDescription</key><string>Record meeting sound from other apps into them.wav.</string>
<key>NSScreenCaptureUsageDescription</key><string>Capture system sound from your meeting. No screen video is saved.</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --deep --strict --verbose=2 "$app"
plutil -lint "$app/Contents/Info.plist"
printf '%s\n' "$app"
