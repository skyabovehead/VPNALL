#!/bin/bash
# Собирает приложение, кладёт его в «Программы» и ставит значок на рабочий стол.
# Без sudo. Защиту и мост не трогает. Повторный запуск обновляет приложение.
# Убрать: закрыть приложение и удалить /Applications/VPNALL.app и значок с рабочего стола.
set -euo pipefail
cd "$(dirname "$0")/.."
[ "$(id -u)" -ne 0 ] || { echo "Запускай без sudo" >&2; exit 1; }
APP=${VPNALL_APP_DIR:-/Applications}/VPNALL.app
ICON=${VPNALL_DESKTOP:-$HOME/Desktop}/VPNALL
ours() { [ ! -L "$1" ] && [ "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist" 2>/dev/null)" = local.vpnall ]; }
# Чужое не заменяем.
if [ -e "$APP" ] || [ -L "$APP" ]; then ours "$APP" || { echo "$APP занят другим приложением, ничего не изменено" >&2; exit 1; }; fi
if [ -e "$ICON" ] || [ -L "$ICON" ]; then
  [ -L "$ICON" ] && [ "$(readlink "$ICON")" = "$APP" ] || { echo "$ICON уже есть и это не наш значок, ничего не изменено" >&2; exit 1; }
fi
bash scripts/build-app.sh
# Сначала полная копия рядом, потом замена: на месте приложения не бывает половины.
NEW="$APP.new"
rm -rf "$NEW"
trap 'rm -rf "$NEW"' EXIT
ditto build/VPNALL.app "$NEW"
codesign --verify --strict "$NEW"
rm -rf "$APP"
mv "$NEW" "$APP"
ln -sfn "$APP" "$ICON"
echo "Готово: значок VPNALL в «Программах» и на рабочем столе"
