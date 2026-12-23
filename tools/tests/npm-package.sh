#!/bin/bash
# Test the actual tarball without installing globally or starting the app.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'node -e "require(\"node:fs\").rmSync(process.argv[1], { recursive: true, force: true })" "$work"' EXIT
version=$(node -p 'require("./package.json").version')
npm pack --pack-destination "$work" >/dev/null
npm install --offline --no-audit --no-fund --prefix "$work" "$work/coronagraph-$version.tgz"
bin="$work/node_modules/.bin"
"$bin/coronagraph" --help >/dev/null
test ! -e "$work/Applications/Coronagraph.app"
"$bin/coronagraph-install-gui" "$work/Applications"
app="$work/Applications/Coronagraph.app"
helper="$app/Contents/XPCServices/com.terencedotl.Coronagraph.Keychain.xpc"
test "$(stat -f %Lp "$app")" = 755
test "$(stat -f %Lp "$app/Contents/MacOS/Coronagraph")" = 755
test "$(stat -f %Lp "$helper/Contents/MacOS/CoronagraphKeychain")" = 755
test "$(stat -f %Lp "$app/Contents/Resources/LICENSE")" = 644
test "$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")" = "$version"
if "$bin/coronagraph-install-gui" "$work/Applications"; then
    echo 'The installer accepted an existing app.' >&2
    exit 1
fi
codesign --verify --deep --strict "$app"
echo "CLI and opt-in GUI checks passed."
