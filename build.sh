#!/bin/zsh
# Builds Clipula.app, runs the self-test, and installs it to /Applications.
# ./build.sh --package: builds a universal (Apple silicon + Intel) app and zips it to dist/Clipula.zip instead of installing.
#   VERSION=1.2.0 sets the app's version number (the release workflow passes the tag).
set -e
cd "${0:A:h}"

swift build -c release
BIN=$(swift build -c release --show-bin-path)
$BIN/Clipula --selftest
EXE=$BIN/Clipula

if [[ "$1" == "--package" ]]; then
  # One arch per build, then merge: building both at once needs full Xcode, not just the Command Line Tools.
  swift build -c release --arch x86_64
  mkdir -p .build/universal
  lipo -create $EXE "$(swift build -c release --arch x86_64 --show-bin-path)/Clipula" -output .build/universal/Clipula
  EXE=.build/universal/Clipula
fi

if [[ ! -f AppIcon.icns ]]; then
  swift make-icon.swift .build/AppIcon.iconset
  iconutil -c icns .build/AppIcon.iconset -o AppIcon.icns
fi

APP=.build/Clipula.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp $EXE $APP/Contents/MacOS/
cp Info.plist $APP/Contents/
cp AppIcon.icns $APP/Contents/Resources/
[[ -n "$VERSION" ]] && /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" $APP/Contents/Info.plist
codesign --force --sign - $APP

if [[ "$1" == "--package" ]]; then
  mkdir -p dist
  rm -f dist/Clipula.zip
  ditto -c -k --keepParent $APP dist/Clipula.zip  # ditto keeps the signature intact; plain zip can break it
  echo "Packaged dist/Clipula.zip"
  exit 0
fi

pkill -x Clipula 2>/dev/null || true
rm -rf /Applications/Clipula.app
cp -R $APP /Applications/
echo "Installed /Applications/Clipula.app"
