#!/bin/bash
# Отключает Proton VPN при уходе из профиля владельца и возвращает при входе обратно.
# Действует только в момент смены профиля: VPN, включённый вручную в другом профиле, не трогает.
SCUTIL="${SCUTIL:-/usr/sbin/scutil}"
STAT="${STAT:-/usr/bin/stat}"
ME="${VPN_OWNER:-$(id -un)}"
DIR="${VPN_STATE_DIR:-$HOME/Library/Application Support/vpn-profile-switch}"
POLL="${POLL:-2}"
MARK="$DIR/paused-service"
LOG="$DIR/log.txt"
mkdir -p "$DIR"

log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
console() { "$STAT" -f %Su /dev/console; }
state() { "$SCUTIL" --nc status "$1" 2>/dev/null | head -1; }
active_id() {
  "$SCUTIL" --nc list | grep 'ch\.protonvpn\.mac' | grep -E '\((Connected|Connecting)\)' |
    grep -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' | head -1
}

leave() {
  local id i
  id=$(active_id)
  [ -n "$id" ] || { log "уход: VPN не был включён, ничего не делаю"; return; }
  echo "$id" > "$MARK"
  # Сначала выключаем конфигурацию, иначе On Demand сразу поднимет VPN снова.
  "$SCUTIL" --nc disablevpn "$id" >> "$LOG" 2>&1
  "$SCUTIL" --nc stop "$id" >> "$LOG" 2>&1
  for i in 1 2 3 4 5; do
    sleep "$POLL"
    [ "$(state "$id")" = "Disconnected" ] && { log "уход: VPN отключён"; return; }
  done
  log "ОШИБКА: VPN не отключился, статус: $(state "$id")"
}

back() {
  local id i
  [ -f "$MARK" ] || return
  id=$(cat "$MARK")
  "$SCUTIL" --nc enablevpn "$id" >> "$LOG" 2>&1
  "$SCUTIL" --nc start "$id" >> "$LOG" 2>&1
  for i in 1 2 3 4 5 6 7 8; do
    sleep "$POLL"
    [ "$(state "$id")" = "Connected" ] && { rm -f "$MARK"; log "возврат: VPN включён"; return; }
  done
  log "ОШИБКА: VPN не поднялся, статус: $(state "$id")"
  osascript -e 'display notification "VPN не включился, открой Proton VPN" with title "VPN"' >/dev/null 2>&1
}

case "${1:-run}" in
  leave) leave; exit ;;
  back) back; exit ;;
esac

# Выход из профиля завершает агент: отключаем VPN и тут.
trap '[ -f "$MARK" ] || leave; exit 0' TERM
prev="$ME"
[ "$(console)" = "$ME" ] && back
while :; do
  now=$(console)
  if [ "$now" != "$ME" ] && [ "$prev" = "$ME" ]; then leave
  elif [ "$now" = "$ME" ] && [ "$prev" != "$ME" ]; then back
  fi
  prev="$now"
  sleep "$POLL"
done
