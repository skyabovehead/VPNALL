#!/bin/bash
# Общее для install.sh и uninstall.sh моста. Сам ничего не делает, только подключается.
# Проверка прав, пределы времени, метка и остановка служб - из vpn-guard.sh: второй копии быть не должно.
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)" || exit 1
# shellcheck source=../vpn-guard/vpn-guard.sh
. "$ROOT/vpn-guard/vpn-guard.sh" || exit 1

BRIDGE_LABEL=local.vpnall-bridge
BRIDGE_DIR=/Library/PrivilegedHelperTools
BRIDGE_BIN=$BRIDGE_DIR/$BRIDGE_LABEL
BRIDGE_PLIST=/Library/LaunchDaemons/$BRIDGE_LABEL.plist
BRIDGE_SOCKET=/var/run/vpnall/bridge.sock
BRIDGE_LOG=/var/log/vpnall-bridge.launchd.log
RIGHT=local.vpnall.weaken-protection
SRC_PLIST=$ROOT/Support/$BRIDGE_LABEL.plist
SRC_RIGHT=$ROOT/Support/$RIGHT.plist
SECURITY=/usr/bin/security; NC=/usr/bin/nc
START_WAIT=20     # сколько ждать первого ответа моста, с
# Первый запуск новой программы. macOS спрашивает о ней сервер Apple и без интернета ждёт ровно 3 с, столько же, сколько TMO:
# с обычным пределом установка сразу после перезапуска vpn-guard не проходила (25.12.2026, журнал syspolicyd).
FIRST_RUN_TMO=15

exists() { [ -e "$1" ] || [ -L "$1" ]; }

# Право macOS на off. 0 - есть и строгое, 1 - нет, 2 - неизвестно, 3 - есть, но слабее нашего.
right_state() {
  local out rc
  out=$(T "$TMO" "$SECURITY" authorizationdb read "$RIGHT" 2>&1 </dev/null); rc=$?
  if [ "$rc" -ne 0 ]; then
    # -60005 (errAuthorizationDenied): такого права нет. Любой другой отказ ничего не доказывает.
    case "$out" in *-60005*) return 1 ;; *) return 2 ;; esac
  fi
  out=$(T "$TMO" "$SECURITY" authorizationdb read "$RIGHT" 2>/dev/null </dev/null) || return 2
  right_is_strict "$out" || return 3
}
# Те же условия, что проверяет мост перед каждым off (isStrict). Значения записаны здесь, а не берутся из шаблона:
# ошибка в самом шаблоне тоже должна быть видна.
right_is_strict() {
  local pair v
  for pair in class=user group=admin authenticate-user=true allow-root=false shared=false timeout=0; do
    [ "$(printf '%s' "$1" | /usr/bin/plutil -extract "${pair%%=*}" raw -o - - 2>/dev/null)" = "${pair#*=}" ] || return 1
  done
  # С session-owner хватило бы пароля того, кто вошёл, даже не администратора. Нет ключа - то же, что false.
  if v=$(printf '%s' "$1" | /usr/bin/plutil -extract session-owner raw -o - - 2>/dev/null); then [ "$v" = false ] || return 1; fi
}

# Мост отвечает по своему протоколу. Журнал, а не status: status при занятой метке ответил бы «занято».
bridge_answers() {
  local out
  out=$(printf 'VPNALL/1 journal\n' | T "$TMO" "$NC" -U "$BRIDGE_SOCKET" 2>/dev/null) || return 1
  case "$out" in *'"failure"'*) return 1 ;; *'"command":"journal"'*) return 0 ;; *) return 1 ;; esac
}

# Убирает всё, что ставит install.sh, в любом сочетании. Не останавливается на первой ошибке, но и не скрывает её.
# Работающие файлы не удаляет: пока не подтверждено, что служба выгружена, всё остаётся на месте.
remove_bridge() {
  local rc=0 dir
  stop_service "$BRIDGE_LABEL" || { log "ОШИБКА: не подтверждено, что служба $BRIDGE_LABEL остановилась. Файлы оставлены"; return 1; }
  rm -f "$BRIDGE_PLIST" || rc=1
  right_state
  case $? in
    1) ;;
    2) log "ОШИБКА: не проверить право $RIGHT"; rc=1 ;;
    *) run "$SECURITY" authorizationdb remove "$RIGHT"
       right_state; [ $? = 1 ] || { log "ОШИБКА: право $RIGHT не удалено"; rc=1; } ;;
  esac
  rm -f "$BRIDGE_BIN" || rc=1
  # /var/run открыта для записи не только root, поэтому чужую папку и ссылку не трогаем.
  dir=$(dirname "$BRIDGE_SOCKET")
  if [ -d "$dir" ] && [ ! -L "$dir" ] && [ -O "$dir" ] && { [ -S "$BRIDGE_SOCKET" ] || ! exists "$BRIDGE_SOCKET"; }; then
    # .output.* - вывод команд: мост стирает его имя сразу, но kill -9 мог успеть раньше.
    rm -f "$BRIDGE_SOCKET" "$dir"/.output.* && rmdir "$dir" || { log "ОШИБКА: не удалена папка $dir"; rc=1; }
  elif exists "$dir"; then log "ВНИМАНИЕ: $dir создана не мостом, оставлена"; fi
  for dir in "$BRIDGE_PLIST" "$BRIDGE_BIN"; do ! exists "$dir" || { log "ОШИБКА: остался $dir"; rc=1; }; done
  return "$rc"
}
