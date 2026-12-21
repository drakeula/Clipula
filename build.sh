#!/bin/zsh
# Builds Clipula.app, runs the self-test, and installs it to /Applications.
# ./build.sh --package: builds a universal (Apple silicon + Intel) app and packages it as dist/Clipula.dmg instead of installing.
#   VERSION=1.2.0 sets the app's version number (the release workflow passes the tag).
set -e
cd "${0:A:h}"

swift build -c release
BIN=$(swift build -c release --show-bin-path)
# SKIP_SELFTEST=1: for CI, whose virtual Macs have no video hardware, so the test fails there.
[[ -n "$SKIP_SELFTEST" ]] || $BIN/Clipula --selftest
EXE=$BIN/Clipula

if [[ "$1" == "--package" ]]; then
  # One arch per build, then merge: building both at once needs full Xcode, not just the Command Line Tools.
  # The Intel build gets its own folder: sharing .build breaks the next native build.
  X86=(-c release --arch x86_64 --scratch-path .build/x86_64)
  swift build $X86
  mkdir -p .build/universal
  lipo -create $EXE "$(swift build $X86 --show-bin-path)/Clipula" -output .build/universal/Clipula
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
  # Disk image with the app next to an Applications shortcut, so installing is one drag.
  STAGE=.build/dmg
  rm -rf $STAGE dist/Clipula.dmg
  mkdir -p $STAGE dist
  cp -R $APP $STAGE/
  ln -s /Applications $STAGE/Applications
  hdiutil create -volname Clipula -srcfolder $STAGE -fs HFS+ -format UDZO -ov dist/Clipula.dmg
  echo "Packaged dist/Clipula.dmg"
  exit 0
fi

pkill -x Clipula 2>/dev/null || true
rm -rf /Applications/Clipula.app
cp -R $APP /Applications/
echo "Installed /Applications/Clipula.app"
