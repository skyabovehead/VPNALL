#!/bin/bash
# Снимает образцы вывода `status` с настоящего vpn-guard.sh для тестов разбора.
# Скрипт только подключается (source): системные программы заменены на /usr/bin/false,
# рабочая папка временная, sudo не нужен, в системе ничего не читается и не меняется.
#   bash scripts/make-fixtures.sh ПУТЬ_К_vpn-guard.sh ПАПКА
set -u
[ $# = 2 ] && [ -r "$1" ] && [ -d "$2" ] || { echo "Нужно: make-fixtures.sh ПУТЬ_К_vpn-guard.sh ПАПКА" >&2; exit 2; }
[ "$(id -u)" != 0 ] || { echo "Запускай без sudo" >&2; exit 1; }
OUT=$2
TMP=$(mktemp -d "${TMPDIR:-/tmp}/vpnall-fixtures.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT
# shellcheck disable=SC1090
. "$1" || exit 1

PFCTL=/usr/bin/false; IFCONFIG=/usr/bin/false; ROUTE=/usr/bin/false; SCUTIL=/usr/bin/false; LAUNCHCTL=/usr/bin/false
STAT=/usr/bin/false; WHO=/usr/bin/false; PS=/usr/bin/false; ID=/usr/bin/false; NETSETUP=/usr/bin/false
PING=/usr/bin/false; DEFAULTS=/usr/bin/false
BASE="$TMP/base"; set_paths; RUN="$TMP/run"; LOG="$TMP/log"
export TZ=UTC
mkdir -p "$BASE" "$RUN"

need_root() { :; }
now() { echo 1767225600; }
# MAIN_UP и WATCH_UP: 1 - загружена, 0 - нет, ? - launchd не ответил. AUTO: 0 - автозапуск включён, 1 - отключён.
service_loaded() { local v=$WATCH_UP; JOB_STATE=running; JOB_PID=1; [ "$1" != "$LABEL" ] || v=$MAIN_UP; case "$v" in 1) return 0 ;; 0) JOB_STATE=; JOB_PID=; return 1 ;; *) return 2 ;; esac; }
autostart() { return "$AUTO"; }
load_settings() { GUARD_USER=mac; OPEN_USER=$SECOND; [ "$SETTINGS_OK" = 1 ] || { log "ОШИБКА: нет файла настроек $SETTINGS_NAME"; return 1; }; }
SETTINGS_NAME='/Library/Application Support/vpn-guard/settings'
load_conf() { :; }
console_user() { echo "$SCREEN"; }
session_state() { SESSION=$SESS; LEFT='Finder (640), node (y) (711)'; }
fus_off() { [ "$FUS" = 0 ]; }
pf_enabled() { [ "$PF" = 1 ]; }
pf_main() { echo first; }
rules_intact() { :; }
detect_phys() { :; }
anchor_rules() { [ -z "$RULES" ] || echo "$RULES"; }
tunnel_ok() { [ "$TUN" = 1 ] || { WHY="сервер VPN молчит 200 с"; return 1; }; }
tun_name() { echo utun9; }
proxy_state() { echo "$PX"; }

reset() {
  MAIN_UP=1; WATCH_UP=1; AUTO=0; SETTINGS_OK=1; SCREEN=mac; SESS=present; FUS=0; PF=1; TUN=1; PX=off; SECOND=family; ALL_USERS=; OPEN_GONE=; RULES=
  rm -f "$RUN"/* "$BASE"/*
  verified 1
}
state() { printf 'mode=%s\ntime=%s\npid=1\ndetail=%s\n' "$1" "$(( $(now) - ${3:-1} ))" "$2" > "$RUN/state"; }
verified() { printf 'time=%s\nrouter=%s\n' "$(( $(now) - 7 ))" "$1" > "$RUN/verified"; }
save() { local rc; LAST_LOG=; status > "$OUT/$1.txt" 2>&1; rc=$?; echo "exit=$rc" >> "$OUT/$1.txt"; }

reset; state tunnel 'VPN через utun9'; save tunnel
reset; state tunnel 'VPN через utun9'; TUN=0; save tunnel-broken
reset; state closed 'VPN не работает: сервер VPN ещё не ответил'; save closed
reset; state closed 'mac ещё работает: Finder (640)'; SCREEN=family; FUS=1; verified 0; save closed-warnings
reset; state open 'обычный интернет для family'; SCREEN=family; SESS=absent; save open
reset; state failed 'pf не включается. Сеть закрыта запасным барьером'; PF=0; rm -f "$RUN/verified"; printf 'Wi-Fi\nUSB 10/100 LAN\n' > "$NETFILE"; save failed
reset; MAIN_UP=0; WATCH_UP=0; AUTO=1; rm -f "$RUN/verified"; save off
reset; MAIN_UP=0; WATCH_UP=0; rm -f "$RUN/verified"; save off-will-return
reset; MAIN_UP=0; WATCH_UP=0; AUTO=1; RULES='block drop all'; rm -f "$RUN/verified"; save off-unfinished
reset; state closed 'настройка профилей не завершена, повтори profiles'; : > "$SETTINGS.new"; save profiles-unfinished
reset; state tunnel 'VPN через utun9'; AUTO=1; save no-autostart
reset; state tunnel 'VPN через utun9'; MAIN_UP='?'; save launchd-silent
reset; MAIN_UP='?'; WATCH_UP='?'; rm -f "$RUN/verified"; save launchd-silent-off
reset; state closed 'запуск'; WATCH_UP=0; save no-watchdog
reset; state closed 'запуск' 500; save stale
reset; state closed 'запуск'; PF=0; save firewall-off
reset; state tunnel 'VPN через utun9'; echo $(( $(now) + 600 )) > "$TRIAL"; save trial
reset; state tunnel 'VPN через utun9'; printf '[Peer]\n# US-MA#301\n' > "$CONF"; mkdir "$SERVERS"
PX=on; for name in JP-FREE-5 NL-FREE-12; do : > "$SERVERS/$name.conf"; done; cp "$CONF" "$SERVERS/US-MA-301.conf"; save servers
echo >> "$SERVERS/US-MA-301.conf"; save server-new-file; rm -r "$SERVERS"
reset; state tunnel 'VPN через utun9'; SECOND=; FUS=1; save single
reset; state tunnel 'VPN через utun9'; SECOND=; ALL_USERS=1; SCREEN=guest; FUS=1; save all
reset; state closed 'пробный срок вышел: on - оставить защиту, off - снять'; SECOND=; ALL_USERS=1; SCREEN=family; echo 1 > "$TRIAL"; save all-expired
reset; state tunnel 'VPN через utun9'; OPEN_GONE=1; save second-gone
reset; SETTINGS_OK=0; SESS=unknown; state closed 'настройки не прочитаны'; save bad-settings
