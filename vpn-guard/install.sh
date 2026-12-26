#!/bin/bash
# Без --yes только проверяет параметры и показывает план, ничего не меняя.
set -u
SRC="$(cd "$(dirname "$0")" && pwd)" || exit 1
# shellcheck source=vpn-guard.sh
. "$SRC/vpn-guard.sh"

usage_install() {
  cat <<'U'
bash install.sh --wg-conf ФАЙЛ --wg ПУТЬ --wireguard-go ПУТЬ
     --guard-user ПРОФИЛЬ [--open-user ПРОФИЛЬ] [--trial СЕКУНДЫ] [--yes]
--guard-user: этот профиль выходит в интернет только через VPN.
--open-user: необязательно, второй профиль с обычным интернетом. Без него в других профилях интернета не будет.
Без --yes это пробный прогон. С --yes нужен sudo.
--trial: через указанное время сеть у охраняемого профиля закроется до решения on или off (60-86400).
U
}
SRC_CONF=; SRC_WG=; SRC_WGGO=; TRIAL_SEC=; YES=
GUARD_USER=; OPEN_USER=
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1; shift; continue ;;
    --wg-conf|--wg|--wireguard-go|--guard-user|--open-user|--trial) [ -n "${2:-}" ] || die "нет значения у $1" ;;
    *) usage_install; exit 2 ;;
  esac
  case "$1" in
    --wg-conf) SRC_CONF=$2 ;; --wg) SRC_WG=$2 ;; --wireguard-go) SRC_WGGO=$2 ;;
    --guard-user) GUARD_USER=$2 ;; --open-user) OPEN_USER=$2 ;; --trial) TRIAL_SEC=$2 ;;
  esac
  shift 2
done

# ---------- проверки, ничего не меняют ----------
# Без неё status всегда отвечает ошибкой, а зависшая команда не снимается.
[ -x "$TIMEOUT" ] || die "нет $TIMEOUT: нужна macOS 27 или новее"
[ -n "$SRC_CONF" ] && [ -n "$SRC_WG" ] && [ -n "$SRC_WGGO" ] && [ -n "$GUARD_USER" ] || { usage_install; exit 2; }
[ -r "$SRC_CONF" ] || die "не читается $SRC_CONF"
for f in "$SRC_WG" "$SRC_WGGO"; do [ -f "$f" ] && [ -x "$f" ] || die "нет программы $f"; done
case "$TRIAL_SEC" in *[!0-9]*) die "--trial: нужно число" ;; esac
if [ -n "$TRIAL_SEC" ]; then [ "$TRIAL_SEC" -ge 60 ] && [ "$TRIAL_SEC" -le 86400 ] || die "--trial: от 60 до 86400"; fi
check_users || exit 1
load_conf "$SRC_CONF" || exit 1
# Библиотеки из Homebrew может подменить обычный пользователь, root их загружать не должен.
check_binary() {
  if LC_ALL=C grep -aqE '(/opt/homebrew|/usr/local|@rpath|@loader_path|@executable_path)[^[:cntrl:]]*\.dylib' "$1"; then
    die "$1 зависит от сторонних библиотек, нужна самостоятельная сборка"
  fi
  # Любая папка, кроме системных: библиотеку в ней мог бы подменить обычный пользователь. Программы без библиотек otool читает тоже.
  local out
  out=$(T 20 /usr/bin/otool -L "$1" 2>&1) || die "не прочитать зависимости $1: $out"
  out=$(printf '%s\n' "$out" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\// {print $1}')
  [ -z "$out" ] || die "$1 зависит от сторонних библиотек: $out"
}
check_binary "$SRC_WG"; check_binary "$SRC_WGGO"
for f in local.vpn-guard.plist local.vpn-guard-watchdog.plist; do /usr/bin/plutil -lint "$SRC/$f" >/dev/null || die "неверный $f"; done
for m in closed 'connect en0' 'tunnel en0 utun9' open; do
  # shellcheck disable=SC2086
  out=$(render_rules $m | pf -nf - 2>&1) || die "правила '$m': $out"
done
[ ! -e "$BASE" ] && [ ! -e "$PLIST" ] && [ ! -e "$WATCH_PLIST" ] || die "уже установлено: обновить можно через update.sh, заменить конфиг через set-conf"
for old in /Library/LaunchDaemons/local.vpn-only.plist "$(dscl . -read "/Users/$GUARD_USER" NFSHomeDirectory | awk '{print $2}')/Library/LaunchAgents/local.vpn-profile-switch.plist"; do
  [ ! -e "$old" ] || die "стоит старая версия ($old): сначала удали её скриптами из legacy"
done
# Без списка служб не сработает запасной барьер.
list=$(net_services) || die "networksetup не отдал список сетевых служб"
echo "Сетевые службы, которые выключает запасной барьер:"; printf '%s\n' "$list" | cut -f2- | sed 's/^/  /'
( exec 3<"$SRC/vpn-guard.sh"; "$LOCKF" -s -t 0 3 ) || die "$LOCKF в этой macOS не умеет блокировать дескриптор: команды нельзя защитить друг от друга"
[ -z "$OPEN_USER" ] || fus_off || echo "ВНИМАНИЕ: включено быстрое переключение пользователей. Пока оно включено, у $OPEN_USER сети не будет."
if detect_phys; then echo "Сеть: $PHYS"; else echo "ВНИМАНИЕ: $WHY"; fi
if [ -n "$OPEN_USER" ]; then echo "План: $GUARD_USER (uid $GUARD_UID) только через VPN, $OPEN_USER - обычный интернет."
else echo "План: $GUARD_USER (uid $GUARD_UID) только через VPN. Второго профиля нет: в других профилях этого Mac интернета не будет."; fi
echo "Файлы: $BASE, $PLIST, $WATCH_PLIST, журналы $LOG и $WATCH_LOG"
echo "Программы (сверь источник):"
shasum -a 256 "$SRC_WG" "$SRC_WGGO" || die "shasum не сработал"
if [ -n "$TRIAL_SEC" ]; then echo "Пробный режим: $TRIAL_SEC с, потом у $GUARD_USER сеть закроется до on или off"; fi
if [ -z "$YES" ]; then echo "Пробный прогон завершён, ничего не изменено."; exit 0; fi

# ---------- установка ----------
need_root
steady_output
OURS=   # пусто, пока папку создали не мы: чужую установку откат не трогает
rollback() {
  # Прерванный откат оставил бы половину.
  trap '' INT TERM HUP; trap - EXIT
  [ -n "$OURS" ] || exit 1
  echo "Установка не удалась: откат" >&2
  if ( off ); then
    rm -f "$PLIST" "$WATCH_PLIST" && rm -rf "$BASE" && echo "Откат выполнен" >&2 && exit 1
  fi
  echo "ОТКАТ НЕ ЗАВЕРШЁН. Файлы оставлены: sudo bash '$BASE/vpn-guard.sh' off" >&2
  exit 1
}
trap rollback EXIT; trap 'exit 1' INT TERM HUP
step() { "$@" || { echo "ОШИБКА на шаге: $*" >&2; exit 1; }; }
mkdir -m 700 "$BASE" || die "уже установлено или другая установка ещё идёт, ничего не изменено"
OURS=1
step chown root:wheel "$BASE"
# До этого места от второй установки защищал mkdir, дальше - общая метка.
step acquire_lock
step mkdir -m 700 "$BASE/bin"
step install -o root -g wheel -m 700 "$SRC/vpn-guard.sh" "$BASE/vpn-guard.sh"
step install -o root -g wheel -m 700 "$SRC_WG" "$WG"
step install -o root -g wheel -m 700 "$SRC_WGGO" "$WGGO"
step install -o root -g wheel -m 600 "$SRC_CONF" "$CONF"
write_settings > "$SETTINGS" || exit 1
# Проверяем уже скопированное: исходники могли подменить между проверкой и копированием.
check_binary "$WG"; check_binary "$WGGO"
step load_conf "$CONF"
step "$WG" --version
step "$WGGO" --version
if [ -n "$TRIAL_SEC" ]; then echo $(( $(date +%s) + TRIAL_SEC )) > "$TRIAL" || exit 1; fi
step install -o root -g wheel -m 644 "$SRC/local.vpn-guard.plist" "$PLIST"
step install -o root -g wheel -m 644 "$SRC/local.vpn-guard-watchdog.plist" "$WATCH_PLIST"
for f in "$BASE/vpn-guard.sh" "$WG" "$WGGO" "$CONF" "$SETTINGS" "$PLIST" "$WATCH_PLIST"; do step check_root_path "$f"; done
rm -f "$RUN/state"
( start_services ) || exit 1
trap - EXIT INT TERM HUP
echo "Установлено. Проверка: sudo bash '$BASE/vpn-guard.sh' test"
echo "Файл $SRC_CONF содержит ключ: удали его сам, копия у root уже есть."
