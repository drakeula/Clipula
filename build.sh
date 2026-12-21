#!/bin/zsh
# Builds Clipula.app, runs the self-test, and installs it to /Applications.
set -e
cd "${0:A:h}"

swift build -c release
.build/release/Clipula --selftest

if [[ ! -f AppIcon.icns ]]; then
  swift make-icon.swift .build/AppIcon.iconset
  iconutil -c icns .build/AppIcon.iconset -o AppIcon.icns
fi

APP=.build/Clipula.app
rm -rf $APP
mkdir -p $APP/Contents/MacOS $APP/Contents/Resources
cp .build/release/Clipula $APP/Contents/MacOS/
cp Info.plist $APP/Contents/
cp AppIcon.icns $APP/Contents/Resources/
codesign --force --sign - $APP

pkill -x Clipula 2>/dev/null || true
rm -rf /Applications/Clipula.app
cp -R $APP /Applications/
echo "Installed /Applications/Clipula.app"
