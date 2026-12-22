#!/bin/sh
set -e
cd "$(dirname "$0")"

app=build/MiniRec.app/Contents
version=$(sed -n 's/^version = "\(.*\)"/\1/p' ../Cargo.toml | head -1)

rm -rf build
mkdir -p $app/MacOS $app/Resources
sed "s/VERSION/$version/" Info.plist > $app/Info.plist

swiftc Sources/Icon.swift icon/main.swift -o build/icon
build/icon $app/Resources/MiniRec.icns
rm build/icon

swiftc -O -wmo -swift-version 5 -enable-bare-slash-regex -module-name MiniRec -target "$(uname -m)-apple-macos15.2" Sources/*.swift -o $app/MacOS/MiniRec
strip -x $app/MacOS/MiniRec

identity="MiniRec Local"
security find-identity -p codesigning | grep -q "\"$identity\"" || identity=-
codesign --force --sign "$identity" build/MiniRec.app
echo "Built $(pwd)/build/MiniRec.app"
