#!/bin/bash
# Sign an XPC-enabled build with a persistent local signing identity.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
pin=${CORONAGRAPH_SIGNER:?Set CORONAGRAPH_SIGNER to the signing certificate fingerprint}
[[ $pin =~ ^[0-9a-fA-F]{40}$ ]] || exit 2
service=com.terencedotl.Coronagraph.Keychain
cache="$HOME/Library/Application Support/Coronagraph/Signing/$pin"
flags=(-D KEYCHAIN_HELPER)
if [[ ${2:-} == --fixture ]]; then
    app=$1
    service=com.terencedotl.Coronagraph.Test.vault.Keychain
    cache="${FIXTURE_DIRECTORY:?}/signing"
    flags+=(-D KEYCHAIN_FIXTURE)
else
    umask 022
    build="${1:-$PWD/build/signed}"
    xcodebuild -project Coronagraph.xcodeproj -scheme Coronagraph -configuration Release \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$build" \
        SWIFT_ACTIVE_COMPILATION_CONDITIONS=KEYCHAIN_XPC CODE_SIGN_IDENTITY=- \
        CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO build
    app="$build/Build/Products/Release/Coronagraph.app"
fi
src=Coronagraph/KeychainSecret.swift
digest=$(shasum -a 256 "$src" | cut -d' ' -f1)
helper="$cache/$service.xpc"
requirement="identifier \"$service\" and certificate leaf = H\"$pin\""
if [[ ! -d "$cache" ]]; then
    umask 077
    mkdir -p "$(dirname "$cache")"
    tmp=$(mktemp -d "$cache.tmp.XXXXXXXX")
    contents="$tmp/$service.xpc/Contents"
    mkdir -p "$contents/MacOS"
    xcrun swiftc -O -swift-version 6 -target arm64-apple-macos26.0 -parse-as-library \
        "${flags[@]}" "$src" -o "$contents/MacOS/CoronagraphKeychain"
    plist="$contents/Info.plist"
    plutil -create xml1 "$plist"
    plutil -insert CFBundleIdentifier -string "$service" "$plist"
    plutil -insert CFBundleName -string "Coronagraph Keychain" "$plist"
    plutil -insert CFBundleExecutable -string CoronagraphKeychain "$plist"
    plutil -insert CFBundlePackageType -string 'XPC!' "$plist"
    plutil -insert CFBundleVersion -string '1' "$plist"
    plutil -insert XPCService -json '{"ServiceType":"Application","JoinExistingSession":true,"RunLoopType":"dispatch_main"}' "$plist"
    plutil -insert CoronagraphSigner -string "$pin" "$plist"
    plutil -insert CoronagraphSource -string "$digest" "$plist"
    codesign -f -s "$pin" --options runtime --timestamp=none "$tmp/$service.xpc"
    codesign -dvvv "$tmp/$service.xpc" 2>&1 | grep '^CDHash=' > "$tmp/hash"
    mv "$tmp" "$cache"
fi
codesign --verify --strict -R="$requirement" "$helper"
if [[ $(plutil -extract CoronagraphSource raw "$helper/Contents/Info.plist") != "$digest" ]]; then
    echo "Helper source changed. Review the change and move the old signing cache aside before rebuilding." >&2
    exit 1
fi
umask 022
dest="$app/Contents/XPCServices/$service.xpc"
mkdir -p "$app/Contents/XPCServices"
ditto "$helper" "$dest"
plutil -replace CoronagraphSigner -string "$pin" "$app/Contents/Info.plist"
# Normalize only the distributable copy, including a helper copied from the private cache.
chmod -R u=rwX,go=rX "$app"
codesign -f -s "$pin" --options runtime --timestamp=none "$app"
codesign --verify --deep --strict "$app"
codesign --verify --strict -R="$requirement" "$dest"
codesign -dvvv "$dest" 2>&1 | grep '^CDHash=' | cmp - "$cache/hash"
cat "$cache/hash"
printf "Signed %s\n" "$app"
