#!/usr/bin/env bash
# Usage from mobile/: scripts/sign-android-release.sh INPUT-unsigned.apk OUTPUT.apk
# Set ANDROID_BUILD_TOOLS to the SDK build-tools directory containing apksigner.
set -euo pipefail
umask 077
if [[ $# != 2 || ! -s "$1" || -e "$2" || -L "$2" ]]; then
  echo "Supply an unsigned APK and a new output path." >&2
  exit 1
fi
input=$1
output=$2
keys=${MUXAGENT_SIGNING_DIR:-"$HOME/.muxagent/android-signing"}
tools=${ANDROID_BUILD_TOOLS:-"$HOME/Library/Android/sdk/build-tools/36.0.0"}
work=$(mktemp -d "$(dirname "$output")/.muxagent-sign.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

"$tools/aapt" dump badging "$input" > "$work/badging"
grep "^package: name='ai.soloflux.muxagent'" "$work/badging"
if grep -q 'application-debuggable' "$work/badging"; then
  echo "Refusing to sign a debuggable APK." >&2
  exit 1
fi
if "$tools/apksigner" verify "$input" >/dev/null 2>&1; then
  echo "Input already signed." >&2
  exit 1
fi
"$tools/zipalign" -c 4 "$input"
"$tools/apksigner" sign --ks "$keys/muxagent-release.p12" --ks-type PKCS12 \
  --ks-key-alias muxagent-upload --ks-pass "file:$keys/keystore.password" \
  --v4-signing-enabled false --out "$work/release.apk" "$input"
"$tools/apksigner" verify --verbose --print-certs "$work/release.apk" > "$work/report"
cat "$work/report"
expected=$(shasum -a 256 "$keys/muxagent-release.der" | awk '{print $1}')
grep -Fxq "Signer #1 certificate SHA-256 digest: $expected" "$work/report"
"$tools/zipalign" -c 4 "$work/release.apk"
mv "$work/release.apk" "$output"
shasum -a 256 "$output"
