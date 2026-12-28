#!/bin/bash
# ════════════════════════════════════════════════════════════════
#  ORBY — double-click to launch.
#  First launch compiles Sources/*.swift (~1 min). After that it opens instantly.
#  Brain: your local Ollama.  No API keys anywhere.
#  Hold Fn = talk.  Fn + Space = type mode.  First launch: one setup window for every permission.
# ════════════════════════════════════════════════════════════════
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
VH="$HOME/.orby"; APP="$VH/Orby.app"
mkdir -p "$VH"

HASH=$( (cat "$0"; cat "$SCRIPT_DIR"/Sources/*.swift "$SCRIPT_DIR"/Resources/*.html 2>/dev/null) | shasum -a 256 | cut -c1-16 )

say_() { printf "\033[1;33m● Orby\033[0m  %s\n" "$1"; }

build() {
  FINAL="$APP"; APP="$VH/Orby.building.app"     # build in a staging folder; the working app is only replaced on success
  say_ "Building Orby (one time, ~1 minute)…"
  if ! xcrun --find swiftc >/dev/null 2>&1; then
    say_ "I need Apple's Command Line Tools once. A window will pop up — install, then double-click me again."
    xcode-select --install 2>/dev/null
    read -n 1 -s -r -p "Press any key to close…"; exit 1
  fi
  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cat > "$APP/Contents/Info.plist" <<'ORBY_PLIST_EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Orby</string>
<key>CFBundleDisplayName</key><string>Orby</string>
<key>CFBundleIdentifier</key><string>com.orby.assistant</string>
<key>CFBundleExecutable</key><string>Orby</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>3</string>
<key>CFBundleShortVersionString</key><string>3.0</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSMicrophoneUsageDescription</key><string>Orby listens so you can talk to it.</string>
<key>NSSpeechRecognitionUsageDescription</key><string>Orby turns your voice into text on your Mac.</string>
<key>NSCameraUsageDescription</key><string>Orby can look at you when you ask it to.</string>
<key>NSAppleEventsUsageDescription</key><string>Orby controls Safari and other apps when you ask it to.</string>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
</dict></plist>
ORBY_PLIST_EOF

  # Copy HTML resources
  cp "$SCRIPT_DIR"/Resources/*.html "$APP/Contents/Resources/"

  say_ "Compiling… (this is the slow part, only happens once)"
  if ! swiftc -O -swift-version 5 -o "$APP/Contents/MacOS/Orby" "$SCRIPT_DIR"/Sources/*.swift 2> "$VH/build.log"; then
    rm -rf "$APP"; APP="$FINAL"
    tail -n 25 "$VH/build.log"
    if [ -x "$APP/Contents/MacOS/Orby" ]; then
      echo "$HASH" > "$VH/.failed"
      say_ "The update failed to compile, so I'm opening your previous version instead. Details: $VH/build.log (send it to me and I'll fix it)."
      return 0
    fi
    say_ "Build failed. Details saved to $VH/build.log — send me that file and I'll fix it."
    read -n 1 -s -r -p "Press any key to close…"; exit 1
  fi
  xattr -cr "$APP" 2>/dev/null
  rm -rf "$FINAL"; mv "$APP" "$FINAL"; APP="$FINAL"
  codesign --force --deep --sign - -r='designated => identifier "com.orby.assistant"' "$APP" >/dev/null 2>&1
  echo "$HASH" > "$VH/.hash"; rm -f "$VH/.failed"
  say_ "Built."
}

if [ ! -x "$APP/Contents/MacOS/Orby" ] || { [ "$(cat "$VH/.hash" 2>/dev/null)" != "$HASH" ] && [ "$(cat "$VH/.failed" 2>/dev/null)" != "$HASH" ]; }; then
  build
fi

# make sure Ollama is awake
if ! curl -s -m 2 http://localhost:11434/api/tags >/dev/null 2>&1; then
  say_ "Waking Ollama…"
  open -a Ollama 2>/dev/null || (OLLAMA_ORIGINS="*" nohup ollama serve >/dev/null 2>&1 &)
  for i in $(seq 1 20); do
    curl -s -m 1 http://localhost:11434/api/tags >/dev/null 2>&1 && break
    sleep 1
  done
fi

say_ "Orby is awake. You can close this window."
open "$APP"
sleep 1
osascript -e 'tell application "Terminal" to close (every window whose name contains "Orby")' >/dev/null 2>&1 &
exit 0
