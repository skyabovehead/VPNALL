#!/bin/bash
# Обновляет установленный vpn-guard.sh. Защита не снимается, ключи, серверы и настройки остаются.
# Без --yes только показывает план.
set -u
SRC="$(cd "$(dirname "$0")" && pwd)" || exit 1
# shellcheck source=vpn-guard.sh
. "$SRC/vpn-guard.sh"
SCRIPT="$BASE/vpn-guard.sh"
[ -d "$BASE" ] && [ -f "$PLIST" ] && [ -f "$WATCH_PLIST" ] || die "vpn-guard не установлен: нужен install.sh"
[ -x "$TIMEOUT" ] || die "нет $TIMEOUT: нужна macOS 27 или новее"
/bin/bash -n "$SRC/vpn-guard.sh" || die "ошибка в новом vpn-guard.sh"
cmp -s "$SRC/local.vpn-guard.plist" "$PLIST" && cmp -s "$SRC/local.vpn-guard-watchdog.plist" "$WATCH_PLIST" ||
  die "изменились файлы служб: нужны uninstall.sh и install.sh"
echo "Будет заменён $SCRIPT. Если защита включена, сеть закроется на время перезапуска служб, обычно до минуты."
[ "${1:-}" = --yes ] || { echo "Пробный прогон, ничего не изменено. Для обновления: sudo bash update.sh --yes"; exit 0; }
need_root
# Начатое обновление не прерывается.
steady_output; trap '' INT TERM HUP
acquire_lock
[ -f "$SCRIPT" ] || die "нет $SCRIPT"
service_loaded "$WATCH_LABEL"; watch=$?
service_loaded "$LABEL"; main=$?
[ "$main" = "$watch" ] && [ "$main" != 2 ] || die "работает только одна служба или launchd не отвечает. Ничего не изменено, сначала on или off"
restart() {
  local w m
  [ "$main" = 0 ] || return 0
  service_loaded "$WATCH_LABEL" || return 1; w=$JOB_PID
  service_loaded "$LABEL" || return 1; m=$JOB_PID
  # Служба закрывает сеть сама перед выходом, поэтому без сторожа в эти секунды сеть не открыта.
  run "$LAUNCHCTL" kill SIGTERM "system/$WATCH_LABEL" && run "$LAUNCHCTL" kill SIGTERM "system/$LABEL" || return 1
  ( start_services "$m" "$w" )
}
install -o root -g wheel -m 700 "$SCRIPT" "$SCRIPT.old" || die "прежний скрипт не сохранён, ничего не изменено"
install -o root -g wheel -m 700 "$SRC/vpn-guard.sh" "$SCRIPT.new" && /bin/bash -n "$SCRIPT.new" || die "новый скрипт не скопирован, ничего не изменено"
# Работающие службы дочитывают прежний файл: mv его не меняет, а подставляет другой.
mv -f "$SCRIPT.new" "$SCRIPT" || die "скрипт не заменён"
if ! restart; then
  echo "Новая версия не подтвердила работу: возвращаю прежнюю" >&2
  mv -f "$SCRIPT.old" "$SCRIPT" || die "прежний скрипт не возвращён, он лежит в $SCRIPT.old"
  restart || die "прежняя версия возвращена, но работа служб не подтверждена. Сеть может быть закрыта. Проверь status"
  die "обновление отменено, работает прежняя версия"
fi
rm -f "$SCRIPT.old" || die "обновлено, но не удалён $SCRIPT.old"
echo "Обновлено. Проверка: sudo bash '$SCRIPT' status"
