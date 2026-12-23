#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
FIXTURE_DIRECTORY=$(mktemp -d)
export FIXTURE_DIRECTORY
app="$FIXTURE_DIRECTORY/Fixture.app"
exe="$app/Contents/MacOS/Fixture"
plist="$app/Contents/Info.plist"
mkdir -p "$app/Contents/MacOS"
xcrun swiftc -swift-version 6 -D KEYCHAIN_FIXTURE -D KEYCHAIN_XPC -parse-as-library \
    Coronagraph/KeychainSecret.swift tools/tests/KeychainFixture.swift -o "$exe"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string com.terencedotl.Coronagraph.Test "$plist"
plutil -insert CFBundleExecutable -string Fixture "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert CFBundleVersion -string 1 "$plist"
bash tools/sign-keychain-app.sh "$app" --fixture
"$exe" create
plutil -replace CFBundleVersion -string 2 "$plist"
bash tools/sign-keychain-app.sh "$app" --fixture
"$exe" update
"$exe" restart
codesign -f -s - "$app"
"$exe" denied
plutil -replace CFBundleIdentifier -string com.terencedotl.Coronagraph.Wrong "$plist"
bash tools/sign-keychain-app.sh "$app" --fixture
"$exe" denied
