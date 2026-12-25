#!/bin/bash
# Снимает защиту, возвращает сеть и удаляет файлы. Без --yes только показывает план.
set -u
SRC="$(cd "$(dirname "$0")" && pwd)" || exit 1
# shellcheck source=vpn-guard.sh
. "$SRC/vpn-guard.sh"
echo "Будет удалено: $BASE (вместе с ключом WireGuard), $PLIST, $WATCH_PLIST"
echo "Останутся журналы: $LOG*, $WATCH_LOG*"
[ "${1:-}" = --yes ] || { echo "Пробный прогон, ничего не изменено. Для удаления: sudo bash uninstall.sh --yes"; exit 0; }
need_root
# Начатое удаление не прерывается.
steady_output; trap '' INT TERM HUP
# Папку могли удалить вручную, а метка лежит в ней.
[ -d "$BASE" ] || mkdir -m 700 "$BASE" || die "не создана папка $BASE"
acquire_lock
( off ) || die "защита не снята полностью, файлы оставлены"
# Список выключенных служб лежит в $BASE: удалять папку можно, только если сеть уже возвращена.
[ ! -e "$NETFILE" ] || die "сетевые службы ещё выключены, см. $NETFILE"
rm -f "$PLIST" "$WATCH_PLIST" || die "не удалены $PLIST, $WATCH_PLIST"
rm -rf "$RUN" || die "не удалена папка $RUN"
# Снимаем пометку disabled, чтобы новая установка могла запуститься.
for l in "$LABEL" "$WATCH_LABEL"; do run "$LAUNCHCTL" enable "system/$l" || die "пометка службы $l не снята"; done
# Последней: пока папка с меткой есть, другие команды ждут.
rm -rf "$BASE" || die "не удалена папка $BASE"
[ ! -e "$PLIST" ] && [ ! -e "$WATCH_PLIST" ] && [ ! -e "$BASE" ] || die "файлы остались"
echo "Удалено."
