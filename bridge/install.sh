#!/bin/bash
# Ставит мост между приложением VPNALL и vpn-guard. Без --yes только проверяет и показывает план, ничего не меняя.
set -u
# shellcheck source=bridge.sh
. "$(dirname "$0")/bridge.sh" || exit 1

usage_install() {
  cat <<'U'
bash bridge/install.sh [--binary ФАЙЛ] [--yes]
Без --yes это пробный прогон. С --yes нужен sudo.
Сначала собрать мост без sudo: swift build -c release --product vpnall-bridge
U
}
SRC_BIN=$ROOT/.build/release/vpnall-bridge; YES=
while [ $# -gt 0 ]; do
  case "$1" in
    --yes) YES=1; shift ;;
    --binary) [ $# -ge 2 ] || die "нет значения у $1"; SRC_BIN=$2; shift 2 ;;
    *) usage_install; exit 2 ;;
  esac
done

# ---------- проверки, ничего не меняют ----------
# Программа, которую будет запускать root: для этого Mac, целая, без сторонних библиотек, и это действительно мост.
check_bridge() {
  local out bad rc
  out=$(T "$TMO" /usr/bin/codesign --verify --strict "$1" 2>&1) || die "подпись $1 повреждена: $out"
  out=$(T "$TMO" /usr/bin/otool -L "$1" 2>&1) || die "не прочитать зависимости $1: $out"
  # Библиотеки в строках с отступом. Без отступа - заголовки, у программы для двух процессоров их два.
  bad=$(printf '%s\n' "$out" | awk '/^\t/ && $1 !~ /^\/(usr\/lib|System\/Library)\// {print $1}')
  [ -z "$bad" ] || die "$1 зависит от сторонних библиотек: $bad"
  printf '%s\n' "$out" | grep -q '/usr/lib/libSystem' || die "$1 - не программа macOS"
  # От root запускаем только свою копию: исходник может подменить обычный пользователь.
  [ "$(/usr/bin/id -u)" != 0 ] || [ "$1" = "$BRIDGE_BIN" ] || return 0
  # С параметром мост сразу выходит, даже от root. Так видно, что он запускается на этом Mac.
  out=$(T "$FIRST_RUN_TMO" "$1" --check 2>&1 </dev/null); rc=$?
  [ "$rc" != 124 ] || die "$1 не ответила за $FIRST_RUN_TMO с. Возможно, macOS ещё проверяет её: убедись, что интернет работает, и повтори"
  case "$out" in "vpnall-bridge: параметры не поддерживаются") ;; *) die "$1 - не мост VPNALL или не запускается: $out" ;; esac
}
sum() { shasum -a 256 < "$1" | cut -d' ' -f1; }
plist_is_ours() {
  /usr/bin/plutil -lint "$1" >/dev/null &&
    [ "$(/usr/bin/plutil -extract Label raw -o - "$1")" = "$BRIDGE_LABEL" ] &&
    [ "$(/usr/bin/plutil -extract ProgramArguments.0 raw -o - "$1")" = "$BRIDGE_BIN" ] &&
    [ "$(/usr/bin/plutil -extract ProgramArguments raw -o - "$1")" = 1 ] &&
    ! /usr/bin/plutil -extract Program raw -o - "$1" >/dev/null 2>&1 # launchd предпочёл бы его первому аргументу
}
# Обновление - это удаление и новая установка: защита при этом не меняется.
not_installed() {
  local f
  # Всё, что было до нас, откат не должен удалить, поэтому на занятое место не ставим.
  for f in "$BRIDGE_PLIST" "$BRIDGE_BIN" "$(dirname "$BRIDGE_SOCKET")"; do ! exists "$f" || die "уже установлено ($f): сначала bridge/uninstall.sh"; done
  service_loaded "$BRIDGE_LABEL"
  case $? in 0) die "служба $BRIDGE_LABEL уже загружена: сначала bridge/uninstall.sh" ;; 1) ;; *) die "launchd не отвечает, загружена ли служба $BRIDGE_LABEL" ;; esac
  right_state
  case $? in 1) ;; 2) die "не проверить, есть ли право $RIGHT" ;; *) die "право $RIGHT уже есть: сначала bridge/uninstall.sh" ;; esac
}
[ -f "$SRC_BIN" ] && [ -x "$SRC_BIN" ] || die "нет программы $SRC_BIN. Собери без sudo: swift build -c release --product vpnall-bridge"
check_bridge "$SRC_BIN"
SUM=$(sum "$SRC_BIN") && [ -n "$SUM" ] || die "shasum не сработал"
plist_is_ours "$SRC_PLIST" || die "неверный $SRC_PLIST"
right_is_strict "$(cat "$SRC_RIGHT")" || die "право в $SRC_RIGHT слабее нужного"
# Внутрь папки без root не заглянуть, поэтому рядом проверяется файл службы: его убирает только удаление vpn-guard.
[ -d "$BASE" ] && [ -f "$PLIST" ] || die "vpn-guard не установлен, мосту нечем управлять. Сначала vpn-guard/install.sh"
[ ! -e "$BRIDGE_DIR" ] || check_root_path "$BRIDGE_DIR" || die "в $BRIDGE_DIR может писать не только root"
not_installed
echo "План:"
echo "  программа: $BRIDGE_BIN"
echo "  служба:    $BRIDGE_PLIST, работает от root, стартует вместе с Mac"
echo "  право:     $RIGHT, пароль администратора при каждом выключении защиты и добавлении VPN"
echo "  сокет:     $BRIDGE_SOCKET, доступен группе admin"
echo "Источник: $SRC_BIN"
echo "SHA-256:  $SUM"
echo "Сама защита не меняется: on и off установщик не вызывает."
if [ -z "$YES" ]; then echo "Пробный прогон завершён, ничего не изменено."; exit 0; fi

# ---------- установка ----------
need_root
steady_output
G=$BASE/vpn-guard.sh
check_root_path "$G" || die "$G может менять не только root"
grep -q '^lock_is_fd3()' "$G" || die "установлена старая версия vpn-guard без общей метки. Сначала обнови vpn-guard"
cmp -s "$G" "$ROOT/vpn-guard/vpn-guard.sh" || echo "ВНИМАНИЕ: установленный vpn-guard.sh отличается от версии в проекте. Если приложение покажет «неизвестно», обнови vpn-guard."
# Метка общая с on, off, set-conf и установщиком vpn-guard. Держим её до конца.
acquire_lock
# Пока ждали метку, мост мог поставить кто-то другой. Его установку откат удалил бы, поэтому проверка до trap.
not_installed
MADE_DIR=
rollback() {
  # Прерванный откат оставил бы половину.
  trap '' INT TERM HUP; trap - EXIT
  echo "Установка не удалась: откат" >&2
  if remove_bridge; then
    [ -z "$MADE_DIR" ] || rmdir "$BRIDGE_DIR" 2>/dev/null
    echo "Откат выполнен, защита не менялась" >&2
  else echo "ОТКАТ НЕ ЗАВЕРШЁН. Повтори: sudo bash bridge/uninstall.sh --yes" >&2; fi
  exit 1
}
trap rollback EXIT; trap 'exit 1' INT TERM HUP
step() { "$@" || { echo "ОШИБКА на шаге: $*" >&2; exit 1; }; }
if [ ! -d "$BRIDGE_DIR" ]; then step mkdir -m 755 "$BRIDGE_DIR"; MADE_DIR=1; step chown root:wheel "$BRIDGE_DIR"; fi
step install -o root -g wheel -m 755 "$SRC_BIN" "$BRIDGE_BIN"
# Проверяем уже скопированное: исходник мог измениться после показа плана.
[ "$(sum "$BRIDGE_BIN")" = "$SUM" ] || { echo "ОШИБКА: программа изменилась во время установки" >&2; exit 1; }
step check_root_path "$BRIDGE_BIN"
( check_bridge "$BRIDGE_BIN" ) || exit 1
out=$(T "$TMO" "$SECURITY" authorizationdb write "$RIGHT" < "$SRC_RIGHT" 2>&1) || { echo "ОШИБКА: право $RIGHT не записано: $out" >&2; exit 1; }
right_state || { echo "ОШИБКА: право $RIGHT записано не так, как нужно" >&2; exit 1; }
step install -o root -g wheel -m 644 "$SRC_PLIST" "$BRIDGE_PLIST"
step check_root_path "$BRIDGE_PLIST"
step plist_is_ours "$BRIDGE_PLIST"
step run "$LAUNCHCTL" enable "system/$BRIDGE_LABEL"
step run "$LAUNCHCTL" bootstrap system "$BRIDGE_PLIST"
# Загружена - ещё не работает: мост мог упасть, и launchd перезапускает его по кругу. Нужны два ответа одного процесса.
until_time=$((SECONDS + START_WAIT))
until bridge_answers; do
  [ "$SECONDS" -lt "$until_time" ] || { echo "ОШИБКА: мост не ответил за $START_WAIT с, см. $BRIDGE_LOG" >&2; exit 1; }
  sleep "$WAIT_STEP"
done
service_loaded "$BRIDGE_LABEL"; pid=$JOB_PID
sleep "$CONFIRM_GAP"
service_loaded "$BRIDGE_LABEL" && [ -n "$pid" ] && [ "$JOB_PID" = "$pid" ] && bridge_answers ||
  { echo "ОШИБКА: мост работает неустойчиво, см. $BRIDGE_LOG" >&2; exit 1; }
trap - EXIT INT TERM HUP
echo "Установлено: мост отвечает. Открой VPNALL и проверь состояние."
echo "Удаление: sudo bash bridge/uninstall.sh --yes"
