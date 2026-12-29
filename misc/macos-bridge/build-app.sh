#!/bin/sh
# Builds "DeskHop macOS Bridge.app" into the given folder (default: ./build) and signs it.
#
# Signs with $SIGN_IDENTITY, else with a code signing identity named "DeskHop macOS Bridge Signing" if the
# keychain has one, else ad hoc. Ad hoc signatures change with every build, so macOS asks for Accessibility again.
set -e

cd "$(dirname "$0")"
APP="${1:-build}/DeskHop macOS Bridge.app"
DEFAULT_IDENTITY="DeskHop macOS Bridge Signing"

IDENTITY="${SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    if security find-identity -p codesigning | grep -q "\"$DEFAULT_IDENTITY\""; then
        IDENTITY="$DEFAULT_IDENTITY"
    else
        IDENTITY="-"
    fi
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp Info.plist "$APP/Contents/Info.plist"
swiftc -O -o "$APP/Contents/MacOS/deskhop-macos-bridge" main.swift KeyMapping.swift TrackpadMapping.swift
codesign --force --sign "$IDENTITY" "$APP"

echo "Built $APP (signed with: $IDENTITY)"
