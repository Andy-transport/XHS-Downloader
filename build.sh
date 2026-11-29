#!/bin/bash
# Build the XHS Downloader IPA on a macOS GitHub Actions runner.
# 1. Compile the Swift app with swiftc (no signing -> unsigned IPA)
# 2. Assemble Payload/XHSDownloader.app and zip it as an IPA
set -e
cd "$(dirname "$0")"

echo "== 0. select Xcode (iOS SDK 27.x) =="
echo "Installed Xcode versions:"
ls -d /Applications/Xcode*.app 2>/dev/null || echo "(none found)"
# Prefer the newest iOS SDK 27.x available: 27.3, then 27.2, 27.1, 27.0,
# then any other 27.x (highest version). Fall back to the default Xcode.
XCODE_SEL=""
for v in 27.3 27.2 27.1 27.0; do
  CAND=$(ls -d /Applications/Xcode_${v}*.app 2>/dev/null | head -n 1)
  if [ -n "$CAND" ]; then XCODE_SEL="$CAND"; break; fi
done
if [ -z "$XCODE_SEL" ]; then
  XCODE_SEL=$(ls -d /Applications/Xcode_27*.app 2>/dev/null | sort -V | tail -n 1)
fi
if [ -n "$XCODE_SEL" ]; then
  echo "Selecting Xcode: $XCODE_SEL"
  sudo xcode-select -s "$XCODE_SEL" || echo "xcode-select failed; continuing with default Xcode"
else
  echo "No Xcode 27.x found; using default Xcode"
fi
echo "Xcode version:"; xcodebuild -version
echo "iOS SDK version:"; xcrun -sdk iphoneos --show-sdk-version

echo "== 1. compile Swift app =="
rm -rf build
mkdir -p build/Payload/XHSDownloader.app
xcrun -sdk iphoneos swiftc -target arm64-apple-ios16.0 -O -parse-as-library \
  -framework UIKit -framework WebKit -framework Photos -framework AVFoundation \
  -o build/Payload/XHSDownloader.app/XHSDownloader app/AppDelegate.swift

echo "== 2. bundle resources =="
cp app/Info.plist build/Payload/XHSDownloader.app/Info.plist
xcrun ibtool --compile build/Payload/XHSDownloader.app/LaunchScreen.storyboardc --sdk iphoneos app/LaunchScreen.storyboard
python3 app/decode_icons.py build/Payload/XHSDownloader.app
# Splash images (build 12): user-supplied light/dark Professional Tool
# splash, stored as base64 text so the connector snapshot push (UTF-8
# only) can carry them; decoded into the bundle here.
python3 -c "import base64; open('build/Payload/XHSDownloader.app/SplashLight.jpg','wb').write(base64.b64decode(open('app/splash-light.b64').read()))"
python3 -c "import base64; open('build/Payload/XHSDownloader.app/SplashDark.jpg','wb').write(base64.b64decode(open('app/splash-dark.b64').read()))"

echo "== 3. package IPA =="
cd build
zip -r -y XHS-Downloader-1.0.0-unsigned.ipa Payload
ls -l XHS-Downloader-1.0.0-unsigned.ipa
unzip -l XHS-Downloader-1.0.0-unsigned.ipa
