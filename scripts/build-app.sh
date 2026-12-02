#!/bin/sh
# Builds build/DictationMac.app for the host architecture.
#
# Signing: CODESIGN_IDENTITY if set; otherwise the first valid "Apple Development" identity in the
# login keychain; otherwise ad hoc ("-"). A stable identity matters: macOS ties Keychain access
# ("Always Allow") and privacy permissions to the app's designated requirement. An ad hoc
# signature changes with every build, so each rebuild looks like a new app and asks again.
set -eu
cd "$(dirname "$0")/.."

config=${CONFIGURATION:-release}
app=build/DictationMac.app

swift build -c "$config" --product DictationMac
bin=$(swift build -c "$config" --show-bin-path)

rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$bin/DictationMac" "$app/Contents/MacOS/DictationMac"
cp Bundle/Info.plist "$app/Contents/Info.plist"

plutil -lint "$app/Contents/Info.plist"
for key in CFBundleIdentifier LSUIElement NSMicrophoneUsageDescription; do
  plutil -extract "$key" raw "$app/Contents/Info.plist" >/dev/null
done

identity=${CODESIGN_IDENTITY:-}
if [ -z "$identity" ]; then
  # Print only the SHA-1 of the first valid Apple Development identity, never its name.
  identity=$(security find-identity -v -p codesigning 2>/dev/null \
    | awk '/"Apple Development: / { print $2; exit }')
fi
if [ -n "$identity" ] && [ "$identity" != "-" ]; then
  codesign --force --sign "$identity" --timestamp=none "$app"
  echo "signed with a stable development identity"
else
  codesign --force --sign - "$app"
  echo "signed ad hoc: Keychain and privacy prompts may repeat after each rebuild"
fi
codesign --verify --strict "$app"
lipo -archs "$app/Contents/MacOS/DictationMac"
echo "$app"
