#!/bin/sh
set -eu

changes=0
if [ "$(git rev-parse --show-toplevel 2>/dev/null || true)" = "$(pwd -P)" ] &&
   [ "$(git rev-parse --is-shallow-repository)" = false ] &&
   git rev-parse --verify HEAD >/dev/null 2>&1; then
    # The initial source commit already represents the base version.
    count=$(git rev-list --first-parent --count HEAD -- \
        Coronagraph CoronagraphActivity Shared Coronagraph.xcodeproj tools/version-info.sh .github/workflows/publish-npm.yml)
    changes=$((count - 1))
else
    echo "warning: Missing full Coronagraph history. Using the project's base version."
fi
version="${MARKETING_VERSION%.*}.$((${MARKETING_VERSION##*.} + changes))"
build=$((CURRENT_PROJECT_VERSION + changes))

# Leave the source plist and signed product untouched. Xcode expands the remaining settings.
output=$SCRIPT_OUTPUT_FILE_0
sed -e "s/\$(MARKETING_VERSION)/$version/g" -e "s/\$(CURRENT_PROJECT_VERSION)/$build/g" \
    "$SCRIPT_INPUT_FILE_0" > "$output.tmp"
if [ "${INFOPLIST_KEY_NSSupportsLiveActivities:-NO}" = YES ]; then
    plutil -insert NSSupportsLiveActivities -bool YES "$output.tmp"
fi
test "$(plutil -extract CFBundleShortVersionString raw "$output.tmp")" = "$version"
test "$(plutil -extract CFBundleVersion raw "$output.tmp")" = "$build"
if cmp -s "$output.tmp" "$output"; then
    rm "$output.tmp"
else
    mv "$output.tmp" "$output"
fi
echo "Coronagraph $version ($build)"
