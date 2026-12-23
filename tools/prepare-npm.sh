#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=build/signed/Build/Products/Release/Coronagraph.app
helper="$app/Contents/XPCServices/com.terencedotl.Coronagraph.Keychain.xpc"
if [[ ! -d "$helper" ]]; then
    echo 'Build the signed app with bash tools/sign-keychain-app.sh before packing.' >&2
    exit 1
fi
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
if [[ "$version" != "$(node -p 'require("./package.json").version')" ]]; then
    echo "Built app version $version differs from package.json." >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
codesign --verify --strict "$helper"
for file in LICENSE THIRD_PARTY_NOTICES.md PRIVACY.md SECURITY.md Shared/ChronoPicker-LICENSE.txt; do
    cmp "$file" "$app/Contents/Resources/${file##*/}"
done
swift build -c release --scratch-path build/cli >&2
mkdir -p bin
install -m 755 build/cli/release/coronagraph bin/coronagraph
archive=$(mktemp -d build/npm.XXXXXXXX)
ditto -ck --sequesterRsrc --keepParent "$app" "$archive/Coronagraph.zip"
mv "$archive/Coronagraph.zip" bin/Coronagraph.zip
rmdir "$archive"
