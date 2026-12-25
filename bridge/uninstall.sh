#!/bin/bash
# Удаляет мост, его службу и право macOS. Защиту не меняет. Без --yes только показывает план.
set -u
# shellcheck source=bridge.sh
. "$(dirname "$0")/bridge.sh" || exit 1
case "$#:${1:-}" in 0:|1:--yes) ;; *) echo "bash bridge/uninstall.sh [--yes]"; exit 2 ;; esac
echo "Будет удалено: служба $BRIDGE_LABEL, $BRIDGE_PLIST, $BRIDGE_BIN, право $RIGHT, $(dirname "$BRIDGE_SOCKET")"
echo "Останется журнал $BRIDGE_LOG. Сама защита не меняется: on и off не вызываются."
[ "${1:-}" = --yes ] || { echo "Пробный прогон, ничего не изменено. Для удаления: sudo bash bridge/uninstall.sh --yes"; exit 0; }
need_root
steady_output; trap '' INT TERM HUP
# Пока идёт on или off, мост не трогаем. Метка лежит в папке vpn-guard. Если его уже удалили, создаём папку на время:
# иначе новая установка могла бы начаться посреди удаления.
[ -d "$BASE" ] || mkdir -m 700 "$BASE" || die "не создана папка $BASE"
acquire_lock
remove_bridge; rc=$?
# В папке одна метка - значит, она временная: наша или от прерванного удаления.
if [ "$(ls -A "$BASE")" = "${LOCK##*/}" ]; then rm -f "$LOCK" && rmdir "$BASE" || { echo "ОШИБКА: не удалена временная папка $BASE" >&2; rc=1; }; fi
[ "$rc" = 0 ] || die "мост удалён не полностью, см. сообщения выше. Повтори ту же команду"
echo "Удалено."
