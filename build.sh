#!/bin/sh
# Собирает AgentBeacon.app.
#   sh build.sh            — собрать под этот Mac и положить в /Applications
#   sh build.sh --release  — универсальная сборка (Apple Silicon + Intel) в dist/ и архив для релиза
set -e
cd "$(dirname "$0")"
VERSION=1.0.0

if [ "$1" = "--release" ]; then
  APP="$PWD/dist/AgentBeacon.app"
  rm -rf dist
  ARCHS="arm64 x86_64"
else
  APP="/Applications/AgentBeacon.app"
  pkill -x AgentBeacon 2>/dev/null || true
  ARCHS=""
fi
mkdir -p "$APP/Contents/MacOS"

# В некоторых версиях Command Line Tools лежит старый дубликат module.modulemap,
# из-за него не собирается AppKit. Скрываем его от компилятора, не меняя системные файлы.
SWIFT_INC=/Library/Developer/CommandLineTools/usr/include/swift
set --
if [ -f "$SWIFT_INC/module.modulemap" ] && [ -f "$SWIFT_INC/bridging.modulemap" ]; then
  TMP=$(mktemp -d)
  : > "$TMP/empty"
  cat > "$TMP/overlay.yaml" <<EOF
{"version":0,"roots":[{"type":"directory","name":"$SWIFT_INC","contents":[
{"type":"file","name":"module.modulemap","external-contents":"$TMP/empty"}]}]}
EOF
  set -- -vfsoverlay "$TMP/overlay.yaml" -Xcc -ivfsoverlay -Xcc "$TMP/overlay.yaml"
fi

BIN="$APP/Contents/MacOS/AgentBeacon"
if [ -z "$ARCHS" ]; then
  swiftc "$@" -O main.swift -o "$BIN" -lsqlite3
else
  PARTS=""
  for ARCH in $ARCHS; do
    swiftc "$@" -O -target "$ARCH-apple-macos13.0" main.swift -o "dist/AgentBeacon-$ARCH" -lsqlite3
    PARTS="$PARTS dist/AgentBeacon-$ARCH"
  done
  lipo -create $PARTS -output "$BIN"
  rm -f $PARTS
fi
strip -x "$BIN"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.agentbeacon</string>
  <key>CFBundleName</key><string>AgentBeacon</string>
  <key>CFBundleExecutable</key><string>AgentBeacon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
EOF
codesign --force --sign - "$APP"

if [ -n "$ARCHS" ]; then
  ditto -c -k --keepParent "$APP" "dist/AgentBeacon.zip"
  echo "dist/AgentBeacon.zip"
else
  echo "$APP"
fi
