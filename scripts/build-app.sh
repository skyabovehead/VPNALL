#!/bin/bash
# Собирает build/VPNALL.app. Ничего не устанавливает и не запускает.
set -euo pipefail
cd "$(dirname "$0")/.."
# make-dmg.sh даёт готовую программу и другую папку, сам по себе скрипт собирает для этого Mac.
BIN=${VPNALL_BIN:-}
if [ -z "$BIN" ]; then
  swift build -c release --product VPNALL
  BIN="$(swift build -c release --product VPNALL --show-bin-path)/VPNALL"
fi
APP=${VPNALL_OUT:-build}/VPNALL.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/VPNALL"
cp Support/Info.plist "$APP/Contents/Info.plist"
cp Support/VPNALL.icns "$APP/Contents/Resources/VPNALL.icns"
# Подпись без сертификата: хватает для запуска на этом же Mac.
# runtime: чужая программа в том же профиле не подключится к процессу и не прочитает из его памяти пароль прокси.
codesign --force --options runtime --sign - "$APP"
codesign --verify --strict "$APP"
echo "Готово: $APP"
