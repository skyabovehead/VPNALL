#!/bin/bash
# Собирает build/VPNALL-<версия>.dmg для других Mac: Apple Silicon и Intel, macOS 14+. Ничего не устанавливает.
# Внутри приложение, папка «Защита» с установщиками и инструкция. Ключей WireGuard в образе нет.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(plutil -extract CFBundleShortVersionString raw Support/Info.plist)
DMG=build/VPNALL-$VERSION.dmg
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# Архитектуры независимы и собираются одновременно, каждая в своей папке.
for arch in arm64 x86_64; do
  ( for product in VPNALL vpnall-bridge; do
      swift build -c release --triple "$arch-apple-macosx14.0" --scratch-path ".build/dmg-$arch" --product "$product"
    done
    cp "$(swift build -c release --triple "$arch-apple-macosx14.0" --scratch-path ".build/dmg-$arch" --show-bin-path)"/{VPNALL,vpnall-bridge} "$(mkdir -p "$TMP/$arch" && echo "$TMP/$arch")/"
  ) > "$TMP/$arch.log" 2>&1 &
  pids="${pids:-} $!"
done
for pid in $pids; do wait "$pid" || { cat "$TMP"/*.log >&2; exit 1; }; done
for product in VPNALL vpnall-bridge; do
  lipo -create "$TMP/arm64/$product" "$TMP/x86_64/$product" -output "$TMP/$product"
  # Отладочная часть хранит пути этого Mac вместе с именем пользователя. Посторонним они не нужны.
  strip -S -x "$TMP/$product"
  ! LC_ALL=C grep -aqF "$HOME" "$TMP/$product" || { echo "в $product остался путь $HOME" >&2; exit 1; }
  # Сторонняя библиотека есть здесь, но не на другом Mac.
  if otool -L "$TMP/$product" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\//' | grep .; then echo "$product зависит от сторонних библиотек" >&2; exit 1; fi
done

ROOT="$TMP/image"
SAFE="$ROOT/Защита"
mkdir -p "$SAFE/vpn-guard" "$SAFE/bridge" "$SAFE/Support"
VPNALL_BIN="$TMP/VPNALL" VPNALL_OUT="$ROOT" bash scripts/build-app.sh
ln -s /Applications "$ROOT/Программы"
# Список перечислен явно: ничего лишнего, тем более *.conf, в образ не попадёт.
cp vpn-guard/{vpn-guard.sh,install.sh,update.sh,uninstall.sh,SKILL.md,local.vpn-guard.plist,local.vpn-guard-watchdog.plist} "$SAFE/vpn-guard/"
cp bridge/{bridge.sh,install.sh,uninstall.sh} "$SAFE/bridge/"
cp Support/{local.vpnall-bridge.plist,local.vpnall.weaken-protection.plist} "$SAFE/Support/"
cp "$TMP/vpnall-bridge" "$SAFE/vpnall-bridge"
codesign --force --sign - "$SAFE/vpnall-bridge"
cp Support/dmg-readme.txt "$ROOT/Прочти.txt"
cp LICENSE "$ROOT/Лицензия.txt"
xattr -cr "$ROOT"
mkdir -p build
rm -f "$DMG"
hdiutil create -quiet -volname VPNALL -srcfolder "$ROOT" -format UDZO "$DMG"
hdiutil verify -quiet "$DMG"
echo "Готово: $PWD/$DMG"
