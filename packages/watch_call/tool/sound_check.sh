#!/usr/bin/env bash
# Builds the sound check (sound_check.dart) as a Mac app of its own and opens
# it. It needs no server or account, and doesn't touch an installed Plezy.
# FLUTTER picks another flutter than the one in PATH.
set -euo pipefail

PACKAGE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FLUTTER="${FLUTTER:-flutter}"
# Outside the package: Flutter copies all of it into the app it builds.
APP="$PACKAGE/../../build/watch_call_sound_check"

mkdir -p "$APP"
cd "$APP"
APP="$PWD"
[ -d macos ] || "$FLUTTER" create --platforms=macos --org local.watchcall --project-name sound_check . >/dev/null
rm -rf test
cat > pubspec.yaml <<YAML
name: sound_check
publish_to: none
environment:
  sdk: ^3.9.0
dependencies:
  flutter:
    sdk: flutter
  flutter_webrtc: any
  logger: any
  watch_call:
    path: $PACKAGE
flutter:
  uses-material-design: true
YAML
cp "$PACKAGE/test/fakes.dart" "$PACKAGE/tool/engine_steps.dart" lib/
sed "s#'../test/fakes.dart'#'fakes.dart'#" "$PACKAGE/tool/sound_check.dart" > lib/main.dart

plutil -replace NSMicrophoneUsageDescription -string "The sound check calls itself and measures the microphone." macos/Runner/Info.plist
for entitlements in macos/Runner/DebugProfile.entitlements macos/Runner/Release.entitlements; do
  cat > "$entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>com.apple.security.app-sandbox</key>
	<false/>
	<key>com.apple.security.cs.allow-jit</key>
	<true/>
	<key>com.apple.security.device.audio-input</key>
	<true/>
</dict>
</plist>
PLIST
done
sed -i '' -E 's/MACOSX_DEPLOYMENT_TARGET = [0-9.]+;/MACOSX_DEPLOYMENT_TARGET = 14.0;/' macos/Runner.xcodeproj/project.pbxproj
if [ -f macos/Podfile ]; then sed -i '' -E "s/platform :osx, '[0-9.]+'/platform :osx, '14.0'/" macos/Podfile; fi

"$FLUTTER" pub get
"$FLUTTER" build macos --debug
# Opened by macOS, not by this shell, so that the microphone permission belongs
# to the app and not to the terminal.
: > sound_check.log
open -n --stdout "$APP/sound_check.log" --stderr "$APP/sound_check.log" build/macos/Build/Products/Debug/sound_check.app
echo "Results: $APP/sound_check.log"
