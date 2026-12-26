#!/bin/bash
# Безопасные тесты: без sudo, без сети, без изменений в системе. Команды, которые что-то меняют, заменены подставными.
# Настоящие только: timeout, pfctl -n (разбор правил без применения) и чтение настроек в пробном прогоне install.sh.
# VPN_GUARD_TEST_NO_PF=1: пропустить и их, настоящие pfctl и networksetup не запускаются.
set -u
HERE="$(cd "$(dirname "$0")/.." && pwd)" || exit 1
[ "$(id -u)" != 0 ] || { echo "Запускай без sudo"; exit 1; }
# Порядок запуска: долгие части первыми. Печатаются они по мере готовности.
STATUS_PARTS="testhang statushang1 statushang2 statushang3 statusall statusend"
PARTS="$STATUS_PARTS start unsure keep setup servers second proxy profiles flow2 flow3 flow4 allusers procs stale flow1 lock switch hang2 txn hang1 broken barrier crash1 crash2 crash3 trial service rollback logic cleanup static"
# Больше не запускать: предел одной команды в тестах 1 с, и под полной нагрузкой исправная команда в него не уложится.
SLOTS=11

# --- запуск частей ---
# Каждая часть работает в своей группе процессов и в общей временной папке прогона. Что бы часть ни оставила после себя
# (службы, остановленные и глухие к SIGTERM процессы, ожидающий lockf), группа завершается целиком, и только потом папка
# удаляется. Так же при SIGINT, SIGTERM и SIGHUP. От kill -9 самого прогона защищает уборщик: отдельный процесс, который
# ждёт его конца. Номера процессов из старых списков не убиваются: их мог получить кто-то чужой.
if [ "${1:-all}" != --worker ]; then
  PART=${1:-all}
  if [ "$PART" = statushang ]; then PARTS=$STATUS_PARTS; PART=all; fi
  case " all leftovers $PARTS " in *" $PART "*) ;; *) echo "Части: $PARTS"; exit 2 ;; esac
  O=$(mktemp -d "${TMPDIR:-/tmp}/vpn-guard-test.XXXXXX") || exit 1
  mkdir "$O/groups"; UP=${VPN_GUARD_TEST_GROUPS:-}
  # Список живых групп: пустой файл на группу. Прогон внутри части cleanup записывает свои группы и в список внешнего.
  note() { touch "$O/groups/$1"; [ -z "$UP" ] || touch "$UP/$1"; }
  forget() { rm -f "$O/groups/$1"; [ -z "$UP" ] || rm -f "$UP/$1"; }
  # Завершить группу целиком и сразу забыть её номер. Процесс, который не умирает и от SIGKILL, прогон не подвесит.
  reap() {
    local n=200
    while [ -n "$(pgrep -g "$1")" ]; do
      kill -KILL -- "-$1" 2>/dev/null; n=$((n-1))
      [ "$n" -gt 0 ] || { echo "Не завершились, папка $O оставлена:"; ps -o pid=,stat=,command= -g "$1"; return 1; }
      sleep 0.05
    done
    forget "$1"
  }
  sweep() {
    local g again=1 stuck=
    # Пока одна группа завершается, другая могла записать новую: повторять, пока список не опустеет.
    while [ -n "$again" ] && [ -z "$stuck" ]; do again=; for g in $(ls "$O/groups"); do again=1; reap "$g" || stuck=1; done; done
    [ -n "$stuck" ] || rm -rf "$O"
  }
  interrupted() {
    trap '' INT TERM HUP
    echo "ПРЕРВАНО сигналом $1. Не закончили:"
    for g in $(ls "$O/groups"); do ps -o pid=,stat=,etime=,command= -g "$g" | cut -c1-160; done
    exec 2>/dev/null # иначе bash сообщит о каждой завершённой части
    exit "$2"
  }
  # Группы нужны только фоновым задачам. Иначе Bash пытается выделить группу
  # даже для sleep в цикле ожидания и иногда сообщает об ошибке child setpgid.
  set -m
  ( trap '' INT TERM HUP; while kill -0 $$ 2>/dev/null; do sleep 0.3; done; [ ! -d "$O" ] || sweep ) </dev/null >/dev/null 2>&1 &
  [ -z "$UP" ] || touch "$UP/$!"
  disown
  trap sweep EXIT; trap 'interrupted INT 130' INT; trap 'interrupted TERM 143' TERM; trap 'interrupted HUP 129' HUP
  # На батарее Mac засыпает уже через минуту простоя, и прогон замирает вместе с ним. Закрытую крышку это не отменяет.
  /usr/bin/caffeinate -i -w $$ </dev/null >/dev/null 2>&1 & disown
  set +m
  launch() {
    set -m
    TMPDIR="$O" VPN_GUARD_TEST_GROUPS="$O/groups" /bin/bash "$0" --worker "$1" </dev/null > "$O/$1.out" 2>&1 & PID=$!
    set +m
    note "$PID"
  }
  if [ "$PART" != all ]; then
    launch "$PART"; wait "$PID"; rc=$?; reap "$PID" || rc=1; cat "$O/$PART.out"; exit "$rc"
  fi
  queue=$PARTS; busy=; bad=; total=0; SECONDS=0
  while [ -n "$queue$busy" ]; do
    next=; alive=" $(jobs -pr | tr '\n' ' ') "
    for e in $busy; do
      p=${e%:*}; pid=${e#*:}
      case "$alive" in *" $pid "*) next="$next $e"; continue ;; esac
      wait "$pid"; rc=$?; reap "$pid" || rc=1
      n=$(sed -n 's/^Прошло: \([0-9]*\), .*/\1/p' "$O/$p.out"); total=$((total + ${n:-0}))
      grep '^ПРОПУСК' "$O/$p.out"
      if [ "$rc" = 0 ] && [ -n "$n" ]; then echo "ok   часть $p: $n (${SECONDS} с от начала)"
      else bad="$bad $p"; echo "FAIL часть $p, код $rc"; cat "$O/$p.out"; fi
    done
    busy=$next
    while [ -n "$queue" ] && [ "$(echo $busy | wc -w)" -lt "$SLOTS" ]; do
      set -- $queue; p=$1; shift; queue=$*
      launch "$p"; busy="$busy $p:$PID"
    done
    sleep 0.1
  done
  if [ -z "$bad" ]; then echo "ИТОГ: все части прошли, проверок $total"; exit 0; fi
  echo "ИТОГ: есть ошибки:$bad"; exit 1
fi

PART=${2:?}
# Уборка посылает сигнал группе с номером процесса части. Проверить до запуска её потомков.
[ "$(ps -o pgid= -p $$ | tr -d ' ')" = "$$" ] || { echo "FAIL $PART: нет отдельной группы процессов"; exit 1; }
# Не начинать, пока группа не записана: иначе прерванный в этот миг прогон о ней не узнает.
while [ ! -f "$VPN_GUARD_TEST_GROUPS/$$" ]; do [ "$(ps -o ppid= -p $$ | tr -d ' ')" != 1 ] || exit 1; sleep 0.02; done
T=$(mktemp -d "${TMPDIR:?}/$PART.XXXXXX") || exit 1
PASS=0; FAIL=0
t() { local name=$1; shift; if "$@"; then PASS=$((PASS+1)); echo "ok   $name"; else FAIL=$((FAIL+1)); echo "FAIL $name" >&2; fi; } # в stderr: видно и при «t ... >/dev/null»
no() { ! "$@"; }
no_pf() { [ "${VPN_GUARD_TEST_NO_PF:-}" = 1 ]; }
eq() { [ "$1" = "$2" ] || { echo "     получено '$1', ожидалось '$2'"; return 1; }; }
has() { case "$1" in *"$2"*) return 0 ;; esac; echo "     нет '$2' в '$1'"; return 1; }

# --- подставные программы: состояние «Mac» лежит в файлах $S ---
mkdir -p "$T/base/bin" "$T/run" "$T/m" "$T/s"
export S="$T/s"
# Все программы, которыми guard меняет систему. Файл подключается сразу после vpn-guard.sh, в том числе в дочерних процессах.
cat > "$T/env.sh" <<M
BASE='$T/base'; set_paths; RUN='$T/run'; LOG='$T/log'; WATCH_LOG='$T/watch.log'; PLIST='$T/plist'; WATCH_PLIST='$T/wplist'
LOG_TO_FILE=1; HANDSHAKE_WAIT=1; TMO=1; NET_TMO=1
WAIT_STEP=0.1; CONFIRM_GAP=1; START_MAX=8; LOCKF=/usr/bin/lockf
PFCTL='$T/m/pfctl'; STAT='$T/m/stat'; LAUNCHCTL='$T/m/launchctl'; WHO='$T/m/who'; PS='$T/m/ps'; ID='$T/m/id'
IFCONFIG='$T/m/ifconfig'; ROUTE='$T/m/route'; SCUTIL='$T/m/scutil'; NETSETUP='$T/m/networksetup'; PING='$T/m/ping'; DEFAULTS='$T/m/defaults'; NC='$T/m/nc'
export WGGO GUARD_SH=\$\$
M
# killat: перед N-м изменяющим вызовом убить команду, номер которой лежит в victim. Так проверяется обрыв в каждой точке.
cat > "$T/m/killer" <<'M'
case "${0##*/} $*" in
  "launchctl disable "*|"launchctl enable "*|"launchctl bootout "*|"launchctl bootstrap "*|"pfctl "*" -F rules"*|"pfctl "*"-X "*|"networksetup -set"*|"ifconfig "*" up")
    n=$(( $(cat "$S/step" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/step"
    [ "$n" != "$(cat "$S/killat")" ] || { kill -KILL "$(cat "$S/victim")"; exit 1; } ;;
esac
M
mk() { { echo '#!/bin/bash'; echo "[ ! -f \"\$S/hang.$1\" ] || exec sleep 60"; echo 'ulimit -S -f unlimited'; echo '[ ! -f "$S/killat" ] || . "$S/../m/killer"'; cat; } > "$T/m/$1"; chmod +x "$T/m/$1"; }

# --- уборка за частями: этот же скрипт запускается ещё раз и получает «неубираемые» процессы ---
# Скрытая часть leftovers оставляет всё, что может пережить обычную уборку, и либо выходит, либо ждёт вечно.
if [ "$PART" = leftovers ]; then
  D=$LEFTOVERS; echo $$ >> "$D/pids"
  /bin/bash -c 'trap "" TERM INT HUP; echo $$ >> "$1/pids"; while :; do sleep 0.2; done' _ "$D" & disown
  /bin/bash -c 'echo $$ >> "$1/pids"; kill -STOP $$' _ "$D" & disown
  # Пишет в папку прогона до последнего: удалить её раньше, чем процесс, нельзя.
  /bin/bash -c 'echo $$ >> "$1/pids"; while :; do mkdir -p "$2/run"; echo x > "$2/run/state"; done' _ "$D" "$T" 2>/dev/null & disown
  ( exec 3<>"$T/lock"; /usr/bin/lockf -s 3; /bin/bash -c 'echo $$ >> "$1/pids"; exec sleep 600' _ "$D" ) & disown
  ( sleep 0.3; exec 3<>"$T/lock"; /bin/bash -c 'echo $$ >> "$1/pids"; exec /usr/bin/lockf -s 3' _ "$D" ) & disown
  while [ "$(wc -l < "$D/pids")" -lt 6 ]; do sleep 0.05; done
  touch "$D/ready"
  [ "$LEFTOVERS_END" = exit ] || while :; do sleep 0.2; done
  echo "Прошло: 1, не прошло: 0"; exit 0
fi
if [ "$PART" = cleanup ]; then
  poll() { local n=100; while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 0.1; n=$((n-1)); done; echo "     не дождались: $*"; return 1; }
  dead() { local p; for p in $(cat "$D/pids"); do ! kill -0 "$p" 2>/dev/null || return 1; done; }
  empty() { [ -z "$(ls -A "$D/tmp")" ]; }
  ended() { case " $(jobs -pr | tr '\n' ' ') " in *" $P "*) return 1 ;; esac; }
  closed() { ! kill -0 "$READER" 2>/dev/null; }
  for how in exit TERM INT HUP KILL; do
    D="$T/$how"; mkdir -p "$D/tmp"; mkfifo "$D/pipe"; : > "$D/pids"
    # Читатель канала ждёт, как «check.sh | tail»: канал закроется, только когда его отпустит последний потомок.
    cat "$D/pipe" > "$D/out" & READER=$!
    # Запуск в фоне («check.sh &») и nohup передают детям игнорируемые SIGINT и SIGHUP, а bash такой сигнал уже не ловит.
    # Без возврата к обычной обработке kill -INT ничего бы не сделал, и wait ждал бы вечно.
    set -m
    TMPDIR="$D/tmp" LEFTOVERS="$D" LEFTOVERS_END=$how /usr/bin/perl -e '$SIG{$_} = "DEFAULT" for qw(INT TERM HUP); exec @ARGV or die' \
      /bin/bash "$0" leftovers > "$D/pipe" 2>&1 & P=$!
    set +m; touch "$VPN_GUARD_TEST_GROUPS/$P"
    t "$how: процессы созданы" poll test -f "$D/ready"
    [ "$how" = exit ] || kill "-$how" "$P"
    t "$how: прогон завершился сам" poll ended; ended || kill -KILL "$P"
    wait "$P" 2>/dev/null; rc=$?; rm -f "$VPN_GUARD_TEST_GROUPS/$P"
    case "$how" in exit) want=0 ;; HUP) want=129 ;; INT) want=130 ;; KILL) want=137 ;; TERM) want=143 ;; esac
    t "$how: код выхода" eq "$rc" "$want"
    t "$how: все шесть процессов завершены" eval 'poll dead && eq "$(sort -u "$D/pids" | wc -l | tr -d " ")" 6'
    t "$how: временная папка удалена" poll empty
    t "$how: вывод никто не держит" poll closed
    case "$how" in exit|KILL) ;; *) t "$how: названо, кто не закончил" has "$(cat "$D/out")" "--worker leftovers" ;; esac
  done
fi

# --- статические проверки: идут первыми, до любого запуска кода ---
if [ "$PART" = static ]; then
  for f in "$HERE"/*.sh "$HERE"/tests/*.sh "$HERE"/legacy/*.sh; do t "bash -n ${f#"$HERE"/}" /bin/bash -n "$f"; done
  for f in "$HERE"/*.plist; do
    t "plutil ${f##*/}" plutil -lint -s "$f"
    t "${f##*/}: перезапуск всегда" eq "$(plutil -extract KeepAlive raw "$f")" true
  done
  t "ошибки не глушатся через || true" no grep -n '|| true' "$HERE/vpn-guard.sh" "$HERE/install.sh" "$HERE/uninstall.sh" "$HERE/update.sh"
  # 43 символа base64 и "=": вид ключа WireGuard. Тестовые ключи строятся здесь и ничего не открывают.
  t "нет ключей в файлах навыка" no grep -rEn '(^|[^A-Za-z0-9+/])[A-Za-z0-9+/]{43}=' "$HERE"
  # Иначе подмена в тестах не сработает, и тест тронет настоящую систему.
  t "системные программы только через переменные" no eval \
    'grep -vE "^ *#|log \"|WHY=\"|die \"|echo \"|ok \"|bad \"" "$HERE/vpn-guard.sh" | grep -nE "(^|[^A-Za-z_\"/-])(networksetup|pfctl|ifconfig|launchctl|scutil|route|ping|defaults) "'
  for v in $(grep -oE '\$\{?[A-Z]+\}?' "$HERE/vpn-guard.sh" | tr -d '${}' | sort -u); do
    if grep -qE "(^|; )$v=/(sbin|bin|usr)/" "$HERE/vpn-guard.sh" && [ "$v" != TIMEOUT ]; then t "подменяется в тестах: $v" grep -q "[ ;]*$v=" "$T/env.sh"; fi
  done
  t "нет входа через плагин или LoginHook" no grep -rnE 'authorizationdb|LoginHook' "$HERE/vpn-guard.sh" "$HERE/install.sh"
fi

mk pfctl <<'M'
echo "pfctl $*" >> "$S/calls"
case " $* " in
  *" -nf "*) cat >/dev/null; [ ! -f "$S/pf.badsyntax" ] ;;
  *" -f /etc/pf.conf "*) touch "$S/pf.main" ;;
  *" -a "*" -f "*) [ ! -f "$S/pf.failload" ] || { echo "load failed" >&2; exit 1; }; [ "${!#}" = - ] || exit 9; cat > "$S/pf.rules"; rm -f "$S"/count.* ;;
  *" -a "*" -F rules "*) [ ! -f "$S/pf.failrules" ] || { echo busy >&2; exit 1; }; : > "$S/pf.rules" ;;
  *" -a "*" -sr "*) [ ! -f "$S/pf.noread" ] || { echo "pfctl: /dev/pf: Permission denied" >&2; exit 1; }
    [ ! -f "$S/pf.noanchor" ] || [ -s "$S/pf.rules" ] || { echo "pfctl: Anchor does not exist." >&2; exit 1; }; cat "$S/pf.rules" ;;
  *" -a "*" -vsr "*) n=0; all=$(grep -c . "$S/pf.rules"); while IFS= read -r l; do n=$((n+1)); c=0
      [ "$n" = 1 ] && c=$(cat "$S/count.first" 2>/dev/null || echo 0); [ "$n" = "$all" ] && c=$(cat "$S/count.last" 2>/dev/null || echo 0)
      printf '%s\n  [ Evaluations: 9         Packets: %-8s  Bytes: 0           States: 0     ]\n' "$l" "$c"; done < "$S/pf.rules" ;;
  *" -F states "*) [ ! -f "$S/pf.failflush" ] ;;
  *" -s info "*) if [ -f "$S/pf.on" ]; then echo "Status: Enabled"; else echo "Status: Disabled"; fi ;;
  *" -sr "*) echo 'scrub-anchor "com.apple/*" all fragment reassemble'; [ ! -f "$S/pf.alien" ] || echo 'pass quick all'; [ ! -f "$S/pf.main" ] || echo 'anchor "com.apple/*" all' ;;
  *" -s References "*) echo "TOKENS:"; [ -f "$S/pf.lost" ] || echo "1 vpn-guard 777 0 days 00:01" ;;
  *" -E "*) [ ! -f "$S/pf.failenable" ] || exit 1; touch "$S/pf.on"; echo "Token : 777" >&2 ;;
  *" -X 777 "*) [ ! -f "$S/pf.failtoken" ] || { echo busy >&2; exit 1; }; rm -f "$S/pf.on" ;;
  *) echo "нежданный pfctl $*" >&2; exit 9 ;;
esac
M
# Пакет считается правилом, только если pf включён и действует. pf.ignored: правила загружены, но не работают (случай Mullvad).
mk ping <<'M'
echo "ping $*" >> "$S/calls"
for d; do :; done
bump() { echo $(( $(cat "$S/count.$1" 2>/dev/null || echo 0) + 1 )) > "$S/count.$1"; }
works() { [ -f "$S/pf.on" ] && [ -f "$S/pf.main" ] && [ ! -f "$S/pf.ignored" ]; }
if [ "$d" = 127.77.77.77 ]; then if works && grep -q 'to 127.77.77.77' "$S/pf.rules"; then bump first; fi; exit 2; fi
[ ! -f "$S/ping.drop" ] || { touch "$S/nonet"; exit 2; }   # Wi-Fi пропал посреди проверки
[ "$d" != 169.254.7.7 ] || exit 0   # свой адрес: пакет наружу не выходит
if works && [ ! -f "$S/pf.skip_en0" ] && [ "$(tail -1 "$S/pf.rules")" = 'block return out quick all' ]; then bump last; exit 2; fi
exit 0
M
mk networksetup <<'M'
echo "networksetup $*" >> "$S/calls"
case "$1" in
  -listnetworkserviceorder) echo 'An asterisk (*) denotes that a network service is disabled.'; n=0
    while read -r st name; do n=$((n+1)); [ "$st" = on ] && m=$n || m='*'; echo "($m) $name"
      case "$name" in ProtonVPN) echo '(Hardware Port: ch.protonvpn.mac, Device: )' ;; *) echo "(Hardware Port: $name, Device: en$n)" ;; esac; echo; done < "$S/services" ;;
  # Прокси службы: файл px.<вид>.<служба> с адресом и портом, если включён.
  -getwebproxy|-getsecurewebproxy) k=${1#-get}; k=${k%proxy}; [ ! -f "$S/px.noread" ] || { echo "error"; exit 0; }
    read -r h p < "$S/px.$k.${2//\//_}" 2>/dev/null && e=Yes || e=No; printf 'Enabled: %s\nServer: %s\nPort: %s\nAuthenticated Proxy Enabled: 0\n' "$e" "$h" "${p:-0}"; [ ! -f "$S/px.code" ] || exit 1 ;;
  -setwebproxystate|-setsecurewebproxystate) [ ! -f "$S/px.stuck" ] || exit 0; k=${1#-set}; k=${k%proxystate}; [ "$3" = off ] || exit 9; rm -f "$S/px.$k.${2//\//_}" ;;
  -setwebproxy|-setsecurewebproxy) [ ! -f "$S/px.fail" ] || { echo "denied" >&2; exit 1; }; k=${1#-set}; k=${k%proxy}; echo "$3 $4" > "$S/px.$k.${2//\//_}" ;;
  -setnetworkserviceenabled) [ ! -f "$S/net.fail" ] || { echo "denied" >&2; exit 1; }
    grep -Eq "^(on|off) $2\$" "$S/services" || exit 4; sed -i '' -E "s|^(on\|off) $2\$|$3 $2|" "$S/services" ;;
  *) exit 9 ;;
esac
M
mk nc <<'M'
echo "nc $*" >> "$S/calls"
[ ! -f "$S/relay.dead" ]
M
mk ifconfig <<'M'
echo "ifconfig $*" >> "$S/calls"
case "$*" in
  -lu) echo lo0; [ -f "$S/down" ] || echo en0; echo utun3 ;;
  'en0 down') touch "$S/down" ;;
  'en0 up') rm -f "$S/down" ;;
  utun9) echo "	inet 10.2.0.2 --> 10.2.0.2 netmask 0xffffffff" ;;
esac
M
mk stat <<'M'
if [ "${2:-}" = '%u:%Su' ]; then cat "$S/owner"; exit; fi
case "$*" in *"/dev/console") cat "$S/console" ;; *) exec /usr/bin/stat "$@" ;; esac
M
mk defaults <<'M'
echo "defaults $*" >> "$S/calls"
if [ "$1" = write ]; then
  [ "$*" = "write /Library/Preferences/.GlobalPreferences MultipleSessionEnabled -bool false" ] || exit 8
  [ ! -f "$S/fus.deny" ] || exit 1
  [ -f "$S/fus.ignore" ] || echo 0 > "$S/fus"
  [ ! -f "$S/fus.kill" ] || kill -KILL "$(cat "$S/victim")"
  exit 0
fi
cat "$S/fus" 2>/dev/null
[ ! -f "$S/fus.fail" ] || exit 1
M
# Служба, запущенная подставным launchd: основная обновляет state, сторож просто живёт.
cat > "$T/m/job" <<'M'
#!/bin/bash
[ "$1" != local.vpn-guard ] || mkdir -p "$S/../run"
while [ -d "$S/jobs" ]; do
  if [ "$1" = local.vpn-guard ] && [ ! -f "$S/job.silent" ] && [ ! -f "$S/stopping.$1" ]; then
    printf 'mode=%s\ntime=%s\npid=%s\ndetail=x\n' "$(cat "$S/job.mode" 2>/dev/null || echo closed)" "$(date +%s)" "$$" > "$S/../run/state.new" && mv -f "$S/../run/state.new" "$S/../run/state"
  fi
  sleep 0.2
done
M
chmod +x "$T/m/job"
mk launchctl <<'M'
echo "launchctl $*" >> "$S/calls"
# Раздел вышедшего профиля: закрывается сразу, не закрывается (agents.stay) или launchd отвечает ошибкой (agents.fail).
if [ "$1 ${2:-}" = "bootout user/502" ]; then
  [ ! -f "$S/agents.fail" ] || { echo "Boot-out failed: 5" >&2; exit 5; }
  [ -f "$S/agents.stay" ] || echo none > "$S/session"; exit 36
fi
# Папка jobs включает launchd с памятью: загруженные службы, автозапуск, медленная выгрузка.
if [ -d "$S/jobs" ]; then
  n=${2:-}; n=${n#system/}; j="$S/jobs/$n"
  case "$1 ${2:-}" in
    "print system/"*)
      [ ! -f "$S/lc.hang" ] || exec sleep 60
      [ ! -f "$S/lc.code" ] || exit "$(cat "$S/lc.code")"
      [ -f "$j" ] || exit 113
      [ ! -f "$S/lc.waiting" ] || { printf 'system/%s = {\n\tstate = not running\n}\n' "$n"; exit 0; }
      printf 'system/%s = {\n\tactive count = 1\n\tstate = running\n\n\tpid = %s\n}\n' "$n" "$(cat "$j")"; exit 0 ;;
    print-disabled*) echo 'disabled services = {'; for f in "$S"/disabled.*; do [ -f "$f" ] && printf '\t"%s" => disabled\n' "${f#"$S"/disabled.}"; done; echo '}'; exit 0 ;;
    disable*) [ ! -f "$S/fail.disable.$n" ] || { echo denied >&2; exit 1; }; touch "$S/disabled.$n"; exit 0 ;;
    enable*) [ ! -f "$S/fail.enable.$n" ] || { echo denied >&2; exit 1; }; rm -f "$S/disabled.$n"; exit 0 ;;
    bootout*)
      [ -f "$j" ] || exit 3
      [ ! -f "$S/fail.bootout.$n" ] || exit 5
      touch "$S/stopping.$n"; p=$(cat "$j")
      drop() { kill -KILL "$p" 2>/dev/null; rm -f "$j" "$S/stopping.$n"; }
      if [ -f "$S/slow.bootout" ]; then ( sleep 3; drop ) >/dev/null 2>&1 3>&- & exit 36; fi
      drop; [ ! -f "$S/lc.code.after" ] || cp "$S/lc.code.after" "$S/lc.code"; exit 0 ;;
    bootstrap*)
      case "$3" in *wplist) n=local.vpn-guard-watchdog ;; *) n=local.vpn-guard ;; esac
      [ ! -f "$S/disabled.$n" ] && [ ! -f "$S/jobs/$n" ] && [ ! -f "$S/fail.bootstrap.$n" ] || exit 5
      # Как у launchd: дескриптор метки службе не достаётся.
      "$S/../m/job" "$n" </dev/null >/dev/null 2>&1 3>&- &
      echo $! > "$S/jobs/$n"; exit 0 ;;
    # Служба с KeepAlive после сигнала запускается заново. fail.kill: сигнал принят, но служба не вышла.
    "kill SIGTERM")
      n=${3#system/}; j="$S/jobs/$n"
      [ -f "$j" ] || exit 3
      [ ! -f "$S/fail.kill.$n" ] || exit 0
      [ ! -f "$S/deny.kill" ] || { echo denied >&2; exit 1; }
      kill -KILL "$(cat "$j")"; [ "$n" != local.vpn-guard ] || rm -f "$S/../run/state"
      "$S/../m/job" "$n" </dev/null >/dev/null 2>&1 3>&- &
      echo $! > "$j"; exit 0 ;;
  esac
fi
case "$1 ${2:-}" in
  "print system/"*) exit 113 ;;
  "print gui/"*) ;;
  *) exit 0 ;;
esac
[ ! -f "$S/gui.code" ] || { echo "Could not find domain for user gui: 502" >&2; exit "$(cat "$S/gui.code")"; }
case "$(cat "$S/session")" in
  gui|guionly|agents+gui) echo "gui = {"; exit 0 ;;
  error) echo "Could not print domain: 1: Operation not permitted" >&2; exit 1 ;;
  *) echo "Could not find domain for user gui: 502" >&2; exit 112 ;;
esac
M
mk who <<'M'
[ ! -f "$S/who.bad" ] || { cat "$S/who.bad"; exit 0; }
echo "family console Dec 24 00:00"
case "$(cat "$S/session")" in who|agents+who) echo "mac ttys001 Dec 24 00:00" ;; esac
M
mk ps <<'M'
case "$*" in
  '-axo pid=,comm=') echo "    1 /sbin/launchd"; for p in $(cat "$S/wgpids" 2>/dev/null); do if kill -0 "$p" 2>/dev/null; then echo "$p $WGGO"; fi; done; exit 0 ;;
esac
case "$(cat "$S/ps.bad" 2>/dev/null)" in junk) echo "непонятно"; exit 0 ;; short) echo "    0   501   426 /System/x/loginwindow"; exit 0 ;; torn) echo "  502" ;; esac
[ ! -f "$S/ps.late" ] || { n=$(cat "$S/ps.late"); echo $((n-1)) > "$S/ps.late"; [ "$n" -gt 0 ] || echo "  502   502   930 /usr/libexec/late"; }
[ "$(cat "$S/ps.bad" 2>/dev/null)" = self ] || echo "    0     0 $GUARD_SH /bin/bash"
echo "    0     0     1 /sbin/launchd"
echo "    0   501   426 /System/x/loginwindow"
[ ! -f "$S/ps.noname" ] || echo "  501   501   427  "
case "$(cat "$S/session")" in
  agents*) echo "  502   502   920 /usr/sbin/cfprefsd"; echo "  502   502   921 /System/Library/Frameworks/Contacts.framework/Support/contactsd"
    echo "  502   502   922 /Library/Apple/System/Library/PrivateFrameworks/x.xpc/Contents/MacOS/remotepairingd" ;;
esac
case "$(cat "$S/session")" in
  gui) echo "    0   502   900 /System/x/loginwindow"; echo "  502   502   901 /Applications/My App.app/Contents/MacOS/My App" ;;
  nohup) echo "  502   502   910 /usr/bin/nohup" ;;
  evil) printf '  502   502   913 /tmp/x\r\033[2J\302\205\342\200\250ПЛОХО: a\n' ;;
  sftp) echo "  502   502   911 /usr/libexec/sftp-server" ;;
  ruid) echo "  502     0   912 /usr/bin/sudo" ;;
  agents+app) echo "  502   502   923 /Applications/Sync.app/Contents/MacOS/Sync" ;;
  agents+terminal) echo "  502   502   923 /System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal" ;;
  agents+finder) echo "  502   502   923 /System/Library/CoreServices/Finder.app/Contents/MacOS/Finder" ;;
  agents+sbin) echo "  502   502   923 /usr/sbin/tcpdump" ;;
  agents+tmux) echo "  502   502   923 tmux" ;;
  agents+sshd) echo "  502   502   923 /usr/libexec/sshd-session" ;;
  agents+sftp) echo "  502   502   923 /usr/libexec/sftp-server" ;;
  agents+euid) echo "    0   502   923 /usr/libexec/x" ;;
  euid) echo "    0   502   913 /opt/helper" ;;
  newuid) echo "  505   505   950 /opt/tool" ;;
  noname) echo "  502   502   951  " ;;
esac
M
mk id <<'M'
[ "$#" -eq 1 ] || [ ! -f "$S/hang.account" ] || exec sleep 60
case "$1 $2" in '-un 500') echo guest; exit ;; '-un 501') echo family; exit ;; '-un 502') echo mac; exit ;; '-u alias') echo 502; exit ;; '-u guest') echo 500; exit ;; esac
case "$1 $2" in '-u ') echo 0 ;; *' mac') cat "$S/uid" 2>/dev/null || echo 502 ;; *' family') echo 501 ;; *' root') echo 0 ;; *) echo "no such user" >&2; exit 1 ;; esac
M
mk route <<'M'
echo "route $*" >> "$S/calls"
[ "$2" = get ] || exit 0
for d; do :; done
if [ "$d" = 192.0.2.10 ]; then echo "destination: $d"; echo "gateway: $(cat "$S/gw")"; echo "interface: en0"
elif [ "$d" = 169.254.7.7 ]; then echo "interface: lo0"
elif [ -f "$S/route.leak" ]; then echo "interface: en0"
else echo "interface: utun9"; fi
[ ! -f "$S/route.fail" ] || exit 7
M
mk scutil <<'M'
if [ "$1" = --proxy ]; then
  echo '<dictionary> {'
  [ ! -f "$S/px.system" ] || cat "$S/px.system"
  for k in web secureweb; do n=HTTP; [ "$k" = web ] || n=HTTPS
    if [ ! -f "$S/px.ignored" ] && read -r h p < "$S/px.$k.Wi-Fi"; then printf '  %sEnable : 1\n  %sPort : %s\n  %sProxy : %s\n' $n $n "$p" $n "$h"; fi 2>/dev/null; done
  printf '  __SCOPED__ : <dictionary> {\n    en0 : <dictionary> {\n      HTTPEnable : 1\n    }\n  }\n}\n'; exit 0
fi
in=$(cat); echo "$in" >> "$S/scutil"
case "$in" in
  "show State:/Network/Global/IPv4"*) if [ -f "$S/down" ] || [ -f "$S/nonet" ] || ! grep -q '^on Wi-Fi' "$S/services"; then echo "  No such key"
    else echo "  PrimaryInterface : $(cat "$S/phys")"; echo "  Router : $(cat "$S/gw")"; fi ;;
  show*) if [ -f "$S/dns" ]; then echo "    0 : $(cat "$S/dns.is" 2>/dev/null || echo 10.2.0.1)"; else echo "  No such key"; fi ;;
  remove*) rm -f "$S/dns" ;;
  *) touch "$S/dns" ;;
esac
M

# shellcheck source=../vpn-guard.sh
. "$HERE/vpn-guard.sh"
. "$T/env.sh"
cat > "$WG" <<'M'
#!/bin/bash
echo "wg $1" >> "$S/calls"
[ ! -f "$S/hang.wg" ] || exec sleep 60
if [ "$1" = setconf ]; then cat "$3" > "$S/setconf"; [ ! -f "$S/wg.reject" ] || { echo "Key is not the correct length or format: \`$(sed -n 's/^PrivateKey = //p' "$S/setconf")'" >&2; exit 1; }; exit 0; fi
case "$(cat "$S/hs")" in ok) printf 'k\t%s\n' "$(date +%s)" ;; old) printf 'k\t1000\n' ;; future) printf 'k\t%s\n' $(( $(date +%s) + 500 )) ;; *) printf 'k\t0\n' ;; esac
M
cat > "$WGGO" <<'M'
#!/bin/bash
echo $$ >> "$S/wgpids"; echo utun9 > "$WG_TUN_NAME_FILE"
if [ -f "$S/wgnoise" ]; then for i in 1 2 3; do
  echo "ERROR: (utun9) 2026/01/01 09:00:0$i peer(AAAA…BBBB) - Failed to send data packets: write udp4: can't assign requested address"
  echo "ERROR: (utun9) 2026/01/01 09:00:0$i peer(AAAA…BBBB) - Failed to create message" >&2
done; fi
exec sleep 60
M
chmod +x "$WG" "$WGGO"

key() { printf "%042d0=" "$1"; }   # последний знак как у настоящего ключа
conf() { printf '[Interface]\n# Proton\nPrivateKey = %s\nAddress = 10.2.0.2/32, 2001:db8::2/128\nDNS = 10.2.0.1\n%s\n[Peer]\nPublicKey = %s\nAllowedIPs = 0.0.0.0/0, ::/0\nEndpoint = %s\n' "$(key 1)" "${1:-}" "$(key 2)" "${2:-192.0.2.10:51820}"; }
conf > "$CONF"
printf 'GUARD_USER=mac\nOPEN_USER=family\n' > "$SETTINGS"

reset() {
  # Подставные службы и wireguard-go прошлой проверки: только из своей группы и только по своему пути.
  while pkill -KILL -g 0 -f "$T/s/\.\./|^/bin/bash $WGGO"; do sleep 0.05; done
  rm -rf "$S" "$RUN" "$NETFILE" "$TRIAL" "$PROXYFILE"; mkdir -p "$S" "$RUN"; : > "$S/pf.rules"; : > "$S/calls"; touch "$S/pf.main"
  echo mac > "$S/console"; echo gui > "$S/session"; echo ok > "$S/hs"; echo en0 > "$S/phys"; echo 192.0.2.1 > "$S/gw"; echo 0 > "$S/fus"
  printf 'on Wi-Fi\non USB 10/100 LAN\noff Old Adapter\non ProtonVPN\n' > "$S/services"
  MODE=; LOADED=; FLUSH=; NEXT_TRY=0; FAILS=0; PHYS=; GW=; WHY=; RECHECK=1; CHECKED_AT=0; ROUTER_OK=; DEAD_SINCE=; MAIN_PID=; ROLE=; CLEAN_AT=0; CLEANED=; CLEAN_SEEN=; CALM=0; CALM_NEED=0; SETTINGS_AT=0; NO_RELAY=0
  load_conf "$CONF"; load_settings "$SETTINGS"
}
family_free() { echo family > "$S/console"; echo none > "$S/session"; }
start_open() { reset; family_free; tick; eq "$MODE" open; }
start_tunnel() { reset; tick; eq "$MODE" tunnel; }
# Состояние «Mac» на самом деле, а не по словам guard.
pf_acts() { [ -f "$S/pf.on" ] && [ -f "$S/pf.main" ] && [ ! -f "$S/pf.alien" ] && [ ! -f "$S/pf.ignored" ] && [ ! -f "$S/pf.skip_en0" ]; }
services_off() { ! grep -E '^on ' "$S/services" | grep -qv ProtonVPN; }
has_tun() { grep -q 'on utun9' "$S/pf.rules"; }
pf_shut() { pf_acts && ! has_tun && [ "$(tail -1 "$S/pf.rules")" = 'block return out quick all' ]; }
shut() { pf_shut || { services_off && [ -f "$S/down" ]; } || { echo "     сеть открыта: режим $MODE"; return 1; }; }
is_open() { ! shut >/dev/null; }
# Номер первой строки журнала вызовов с образцом.
at() { grep -n -- "$1" "$S/calls" | head -1 | cut -d: -f1; }
before() { local a b; a=$(at "$1"); b=$(at "$2"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ] || { echo "     '$1' ($a) не раньше '$2' ($b)"; return 1; }; }
wait_for() { local n=$(( $1 * 5 )); shift; while [ "$n" -gt 0 ]; do "$@" >/dev/null && return 0; sleep 0.2; n=$((n-1)); done; echo "     не дождались: $*"; return 1; }
fast() { local s; s=$(now); shift; "$@"; s=$(( $(now) - s )); [ "$s" -le "$MAXSEC" ] || { echo "     заняло $s с"; return 1; }; }

if [ "$PART" = logic ]; then
reset
# --- конфиг ---
t "конфиг принят" load_conf "$CONF"
t "endpoint разобран" eq "$EP_IP:$EP_PORT $TUN_ADDR $TUN_DNS $TUN_MTU" "192.0.2.10:51820 10.2.0.2 10.2.0.1 1420"
conf 'PostUp = touch /tmp/x' > "$T/c"; t "PostUp отклонён" no load_conf "$T/c"
conf '' vpn.example.com:51820 > "$T/c"; t "имя вместо IP отклонено" no load_conf "$T/c"
conf '' 192.0.2.10:99999 > "$T/c"; t "неверный порт отклонён" no load_conf "$T/c"
conf '[Peer]' > "$T/c"; t "два Peer отклонены" no load_conf "$T/c"
conf "junk$(key 3)x" > "$T/c"; t "мусор отклонён" no load_conf "$T/c"
conf "PresharedKey = $(key 3)" | sed '/^PresharedKey/d; /^\[Peer\]/a\
PresharedKey = '"$(printf '%043d=' 3)" > "$T/c"; t "ключ, который отвергнет wg, отклонён заранее" no load_conf "$T/c"
t "ключи не попали в журнал" no grep -Eq '0{40}' "$LOG"
t "vars без ключа" no eval 'parse_conf "$CONF" | grep -Eq "0{40}"'
printf 'EVIL=1\n' > "$T/c"; t "чужая настройка отклонена" no load_settings "$T/c"
printf 'GUARD_USER=mac\nOPEN_USER=mac\n' > "$T/c"; t "одинаковые профили отклонены" no load_settings "$T/c"
t "имя профиля с переносом строки отклонено" no valid_user "$(printf 'mac\nroot')"; t "обычное имя принято" valid_user anna.k-2
load_conf "$CONF"; t "настройки приняты" load_settings "$SETTINGS"

# --- выбор режима ---
want() { echo "$1" > "$S/console"; echo "$2" > "$S/session"; decide; eq "$WANT" "$3"; }
t "mac -> tunnel" want mac gui tunnel
t "family, mac вышел -> open" want family none open
t "family, сеанс mac открыт -> closed" want family gui closed
t "остатки названы, имя с пробелом цело" has "$WHY" "My App (901)"
t "family, у mac только nohup -> closed" want family nohup closed; t "остаток показан" has "$WHY" "nohup (910)"
t "имя с управляющими символами -> closed" want family evil closed; t "в status оно попадает без них" has "$WHY" "ещё работают: x?[2J?: a (913)"
t "family, ssh без терминала (sftp) -> closed" want family sftp closed; t "sftp показан" has "$WHY" "sftp-server (911)"
t "family, mac только в ruid -> closed" want family ruid closed
t "family, mac только в euid -> closed" want family euid closed
t "family, mac только в who -> closed" want family who closed
t "family, есть лишь домен gui -> closed" want family guionly closed
t "сеанс не определить -> closed" want family error closed
t "окно входа -> closed" want root none closed
t "чужой профиль -> closed" want guest none closed
echo 1 > "$S/fus"; t "быстрое переключение включено -> closed" want family none closed; t "причина названа" has "$WHY" "быстрое переключение"
rm "$S/fus"; t "настройки переключения нет -> closed" want family none closed; echo 0 > "$S/fus"
STAT=/usr/bin/false; t "консоль не определить -> closed" want family none closed; STAT="$T/m/stat"
PS=/usr/bin/false; t "ps не работает -> closed" want family none closed; PS="$T/m/ps"
GUARD_UID=; t "нет настроек -> closed" want family none closed; load_settings "$SETTINGS"
# Второго профиля нет: открытого режима не бывает ни при каких условиях.
cp "$SETTINGS" "$T/both"
printf 'GUARD_USER=mac\nOPEN_USER=\n' > "$SETTINGS"; t "второй профиль необязателен" load_settings "$SETTINGS"
t "один профиль: mac -> tunnel" want mac gui tunnel
for v in family guest root ''; do t "один профиль: на экране «$v» -> closed" want "$v" none closed; done
t "один профиль: причина названа" eq "$WHY" "на экране не mac"
printf 'OPEN_USER=family\n' > "$T/c"; t "без первого профиля настройки отклонены" no load_settings "$T/c"
printf 'GUARD_USER=mac\nOPEN_USER=a b\n' > "$T/c"; t "неверное имя второго профиля отклонено" no load_settings "$T/c"
mv "$T/both" "$SETTINGS"
load_settings "$SETTINGS"

# --- предел времени команд ---
t "T: код команды сохранён" eq "$(T 5 /bin/sh -c 'exit 7'; echo $?)" 7
t "T: ввод и вывод проходят" eq "$(echo abc | T 5 /bin/cat)" abc
printf 'ввод\n' | TIMEOUT=/no/such/timeout T 5 /bin/sh -c 'cat; echo ошибка >&2' > "$T/t.out" 2> "$T/t.err"
t "T без timeout: stdin сохранён" eq "$(cat "$T/t.out")" "ввод"
t "T без timeout: stderr отдельно" eq "$(cat "$T/t.err")" "ошибка"
hung() { T 1 /bin/sleep 20; [ $? = 124 ]; }
MAXSEC=3; t "T: зависшая команда снята за секунду" fast x hung

# --- kill получает только номера процессов ---
t "список номеров принят" only_numbers "$(printf '12\n345')"; t "пустой список принят" only_numbers ""
t "посторонний текст среди номеров отвергнут" no only_numbers "ОШИБКА 12"
( wg_pids() { echo "ВНИМАНИЕ 999999"; }; run() { echo "run $*" >> "$T/kills"; }; tunnel_down 2>/dev/null ); rc=$?
t "tunnel_down с непонятным списком: отказ без kill" eval '[ "$rc" != 0 ] && [ ! -e "$T/kills" ]'

# --- pf: порядок правил и счётчики ---
t "точка com.apple первая" eq "$(pf_main)" first
touch "$S/pf.alien"; t "чужое правило перед точкой замечено" eq "$(pf_main)" later; rm "$S/pf.alien"
rm "$S/pf.main"; t "scrub-anchor не принят за точку" eq "$(pf_main)" none; touch "$S/pf.main"
echo future > "$S/hs"; t "ответ сервера из будущего отклонён" no handshake_ok utun9; echo ok > "$S/hs"

# --- правила через настоящий разборщик pf, без применения ---
real() { render_rules "$@" | /sbin/pfctl -nf - >/dev/null 2>"$T/pf" || { cat "$T/pf"; return 1; }; }
if no_pf; then echo "ПРОПУСК: разбор правил настоящим pfctl -n (4 проверки)"
else
  t "pf: closed" real closed
  t "pf: connect" real connect en0
  t "pf: tunnel" real tunnel en0 utun9
  t "pf: open" real open
fi
for m in closed 'connect en0' 'tunnel en0 utun9' open; do
  # shellcheck disable=SC2086
  t "мишень первой: $m" eq "$(render_rules $m | head -1)" "block return out quick on lo0 inet proto icmp from any to $CANARY"
done
t "closed не пускает к серверу VPN" no eval 'render_rules closed | grep -q 192.0.2.10'
t "connect: ровно один внешний адрес" eq "$(render_rules connect en0 | grep -c '^pass.* on en')" 1
t "connect не пускает в utun" no eval 'render_rules connect en0 | grep -q utun'
t "IPv6 нигде не разрешён" no eval 'render_rules tunnel en0 utun9 | grep "^pass" | grep -v "on lo0" | grep -qv " inet "'
t "последнее правило - запрет" eq "$(render_rules tunnel en0 utun9 | tail -1)" "block return out quick all"
fi

# --- P0-1: отказ pf ---
if [ "$PART" = barrier ]; then
t "family: открыто" start_open; t "проверка модели: сеть и правда открыта" is_open
touch "$S/pf.failload"; echo mac > "$S/console"; echo gui > "$S/session"; tick
t "отказ pf из open, пришёл mac -> failed" eq "$MODE" failed; t "отказ pf из open: сеть закрыта без pf" shut
t "службы записаны на диск" eq "$(tr '\n' ';' < "$NETFILE")" "Wi-Fi;USB 10/100 LAN;"
t "профиль VPN без устройства не тронут" grep -q '^on ProtonVPN' "$S/services"
tick; t "отказ продолжается: закрыто" shut
rm "$S/pf.failload"; tick
t "pf починен: службы вернулись" grep -q '^on Wi-Fi' "$S/services"; t "выключенное владельцем не включено" grep -q '^off Old Adapter' "$S/services"
t "список на диске убран" test ! -e "$NETFILE"; t "после починки закрыто правилами" eval 'pf_shut || has_tun'
NEXT_TRY=0; tick; t "после починки VPN поднят" eq "$MODE" tunnel

start_open; : > "$S/pf.rules"; touch "$S/pf.failload"; tick; t "family, правила сброшены и не грузятся -> закрыто" shut
start_open; rm "$S/pf.on"; touch "$S/pf.failenable"; tick; t "pf выключен и не включается -> закрыто" shut
start_open; touch "$S/pf.alien"; tick; t "чужое правило перед точкой -> закрыто" shut
reset; touch "$S/pf.failenable"; tick; t "pf не включается с начала -> закрыто" shut

# Диск заполнен: ни одна запись службы в файл не проходит, подставные программы предел не трогает.
start_open; echo mac > "$S/console"; echo gui > "$S/session"
trap '' XFSZ; ulimit -S -f 0; tick >/dev/null 2>&1; tick >/dev/null 2>&1; ulimit -S -f unlimited; trap - XFSZ
t "полный диск, пришёл mac: закрыто правилами pf" pf_shut
t "полный диск: режим не подтверждён, службы выключены, а записать их некуда" eval 'eq "$MODE" failed && services_off && [ ! -s "$NETFILE" ]'
NEXT_TRY=0; tick; NEXT_TRY=0; tick
t "место появилось: сеть вернулась сама" eval 'eq "$MODE" tunnel && grep -q "^on Wi-Fi" "$S/services" && grep -q "^off Old Adapter" "$S/services" && [ ! -f "$S/down" ] && [ ! -e "$NETFILE" ]'

# Сеть называет роутером адрес самого Mac: пробный пакет не выходит наружу и pf не проверяет.
reset; echo 169.254.7.7 > "$S/gw"; tick
t "роутер - сам Mac: закрыто, защёлки нет" eval 'shut && eq "$MODE" closed && [ ! -e "$RUN/latch" ]'
t "роутер - сам Mac: причина названа" grep -q "выдаёт за роутер сам Mac" "$RUN/state"
echo 192.0.2.1 > "$S/gw"; NEXT_TRY=0; tick; t "в другой сети VPN поднялся сам" eq "$MODE" tunnel
start_open; echo 169.254.7.7 > "$S/gw"; CHECKED_AT=0; tick; t "обычный режим, роутер - сам Mac: защёлки нет" test ! -e "$RUN/latch"

# Профиль mac удалили и создали заново: у нового другой номер, а служба помнит прежний.
start_open; echo 505 > "$S/uid"; echo newuid > "$S/session"; tick; t "профиль с новым номером -> закрыто" shut
tick; tick; t "и его программу служба видит" eval 'shut && has "$WHY" tool'
echo none > "$S/session"; tick; tick; t "программа закрылась -> обычный интернет" eq "$MODE" open
grep -q "user 505" "$S/pf.rules"; t "запасное правило уже для нового номера" eq "$?" 0
echo 'no such user' > "$S/uid"; tick; t "номер не узнать -> закрыто" shut

# Программа без имени: её строку в ps не с чем сравнить, но номера в ней есть.
start_open; touch "$S/ps.noname"; tick; tick; t "чужая программа без имени интернета не лишает" eq "$MODE" open
echo noname > "$S/session"; tick; tick; t "программа без имени в закрытом профиле видна" eval 'shut && has "$WHY" "?"'
fi
# Правила загружены и совпадают, но не действуют.
if [ "$PART" = broken ]; then
start_open; touch "$S/pf.ignored"; CHECKED_AT=0; tick; t "pf не применяет правила в open -> закрыто" shut; t "режим failed" eq "$MODE" failed
start_tunnel; touch "$S/pf.ignored"; CHECKED_AT=0; tick; t "pf не применяет правила в tunnel -> закрыто" shut
reset; touch "$S/pf.ignored"; tick; t "pf не действует с начала -> закрыто" shut; t "VPN не поднимается" test ! -s "$S/wgpids"
reset; family_free; touch "$S/pf.skip_en0"; tick
t "роутер ответил сквозь запрет -> закрыто" shut; t "поставлена защёлка" test -s "$RUN/latch"
rm "$S/pf.skip_en0"; tick; t "защёлка держится до перезагрузки" eval 'eq "$MODE" failed && shut'
rm "$RUN/latch"; tick; tick; t "после снятия защёлки работает" eq "$MODE" open
start_open; touch "$S/pf.failload" "$S/net.fail"; : > "$S/pf.rules"; tick
t "отказали оба барьера: сказано прямо" has "$(cat "$RUN/state")" "НЕ гарантирована"
reset; touch "$S/pf.failflush"; tick; t "соединения не сброшены -> закрыто" shut
rm "$S/pf.failflush"; : > "$S/calls"; NEXT_TRY=0; tick; t "сброс соединений повторён" grep -q 'F states' "$S/calls"
fi

# --- P0-2: смена профиля и зависания ---
if [ "$PART" = switch ]; then
start_open; : > "$S/calls"; echo mac > "$S/console"; echo gui > "$S/session"; tick
t "прямой family -> mac: VPN поднят" eq "$MODE" tunnel; t "трафик разрешён только в туннель" has_tun
t "сначала загружен запрет" before 'pfctl -a .* -f ' 'wg setconf'
t "запрет раньше маршрутов" before 'pfctl -a .* -f ' 'route -n add'
t "старые соединения сброшены до туннеля" before 'F states' 'wg setconf'
t "запрет проверен пакетом к роутеру до туннеля" before 'ping .*192.0.2.1$' 'wg setconf'
t "в open процессам mac сеть закрыта" eval 'render_rules open | grep -q "user 502"'
start_open; echo mac > "$S/console"; echo none > "$S/hs"; tick; t "прямой family -> mac, VPN не отвечает -> закрыто" shut

start_open; echo 1 > "$S/fus"; tick; t "переключение включили при открытой сети -> закрыто" shut
start_open; echo nohup > "$S/session"; tick; t "процесс mac появился при открытой сети -> закрыто" shut
reset; family_free; touch "$S/nonet"; tick; t "нет сети: запрет не проверить -> не открываем" pf_shut
rm "$S/nonet"; tick; t "сеть появилась -> проверка и open" eq "$MODE" open
reset; : > "$LOG"; touch "$S/nonet"; tick; NEXT_TRY=0; tick
t "mac, Wi-Fi ещё не подключился: закрыто, ожидание не названо ошибкой" eval 'pf_shut && eq "$(grep -c "Жду Wi-Fi" "$LOG")" 1 && ! grep "ОШИБКА" "$LOG" && grep -q "жду Wi-Fi" "$RUN/state"'
rm "$S/nonet"; NEXT_TRY=0; tick; t "Wi-Fi подключился -> VPN" eq "$MODE" tunnel
start_open; t "перед open запрет проверен пакетом к роутеру" grep -q 'ping .*192.0.2.1$' "$S/calls"
fi

hangs() {
  local c
  for c; do
    start_open; touch "$S/hang.$c"; MAXSEC=10
    t "завис $c в open: проход конечен" fast x eval 'tick; true'; t "завис $c в open -> закрыто" shut
  done
}
if [ "$PART" = hang1 ]; then hangs launchctl ps who; fi
if [ "$PART" = hang2 ]; then hangs defaults stat pfctl; fi

# P2.3: status имеет общий предел и сообщает, какая внешняя проверка не ответила.
case "$PART" in statushang?|statusall|statusend|testhang)
  M=local.vpn-guard; W=local.vpn-guard-watchdog
  status_of() {
    /usr/bin/timeout -f -s KILL "$1" /bin/bash -c '. "$1"; . "$2"; need_root() { :; }; TMO="$3"; STATUS_TMPDIR="$4"; status' _ "$HERE/vpn-guard.sh" "$T/env.sh" "${2:-3}" "$T"
  }
  status_real_root() {
    /usr/bin/timeout -f -s KILL "$1" /bin/bash -c '. "$1"; . "$2"; TMO="$3"; STATUS_TMPDIR="$4"; status' _ "$HERE/vpn-guard.sh" "$T/env.sh" "${2:-3}" "$T"
  }
  test_of() {
    /usr/bin/timeout -f -s KILL "$1" /bin/bash -c '. "$1"; . "$2"; TMO=3; NET_TMO=10; LOG_TO_FILE=; STATUS_TMPDIR="$3"; selftest' _ "$HERE/vpn-guard.sh" "$T/env.sh" "$T"
  }
  status_tunnel() {
    reset; start_tunnel >/dev/null || return 1
    echo none > "$S/session"; echo family > "$S/console"; touch "$S/job.silent"; mkdir -p "$S/jobs"
    "$LAUNCHCTL" bootstrap system "$T/wplist" >/dev/null
    "$LAUNCHCTL" bootstrap system "$T/plist" >/dev/null
    wait_for 5 test -f "$S/jobs/$M" && wait_for 5 test -f "$S/jobs/$W"
  }
  ALL="launchctl id ps who defaults stat pfctl scutil ifconfig route wg"
  # Каждая часть ждёт настоящих сроков, поэтому они разделены и идут одновременно.
  case "$PART" in
    statushang1) LIST="launchctl id ps who" ;;
    statushang2) LIST="defaults stat pfctl scutil" ;;
    statushang3) LIST="ifconfig route wg" ;;
    *) LIST= ;;
  esac
  for c in $LIST; do
    status_tunnel; touch "$S/hang.$c"
    out=$(status_of 14 2); rc=$?
    case "$c" in
      launchctl) expected="служба local.vpn-guard" ;;
      id) expected="настройки" ;;
      ps|who) expected="остатки процессов mac" ;;
      defaults) expected="быстрое переключение" ;;
      stat) expected="текущий пользователь" ;;
      pfctl) expected="файрвол" ;;
      *) expected="VPN" ;;
    esac
    t "status завис на $c -> код ошибки" eq "$rc" 1
    t "status завис на $c -> названа именно проверка" has "$out" "ПЛОХО: проверка не ответила: $expected ($c)"
  done

if [ "$PART" = statusall ]; then
  status_tunnel
  for c in $ALL; do touch "$S/hang.$c"; done
  s=$(now); out=$(status_of 24 3); rc=$?; elapsed=$(( $(now) - s ))
  t "status: сам вернул ошибку за $elapsed с" eq "$rc" 1
  t "status: все команды зависли -> причина названа" has "$out" "ПЛОХО: проверка не ответила:"
  t "status: все команды зависли -> общий предел" test "$elapsed" -lt 23
fi

if [ "$PART" = statusend ]; then
  status_tunnel; rm -rf "$RUN"; touch "$S/hang.launchctl"
  out=$(status_of 14 2); rc=$?
  t "status без RUN -> код ошибки" test "$rc" != 0
  t "status без RUN -> причина названа" has "$out" "ПЛОХО: проверка не ответила: служба local.vpn-guard"
  t "status без RUN -> временных файлов нет" test -z "$(find "$T" -name 'vpn-guard-status.*' -print)"

  status_tunnel; touch "$S/hang.id"
  out=$(status_real_root 8 2 2>&1); rc=$?
  t "status: id до диагностики -> отказ" test "$rc" != 0
  t "status: id до диагностики -> причина" has "$out" "не определить uid root"
  t "status: отказ need_root -> временных файлов нет" test -z "$(find "$T" -name 'vpn-guard-status.*' -print)"

fi

if [ "$PART" = testhang ]; then
  status_tunnel
  # id -u отвечает, зависает уже поиск профилей. Проверку прав не подменяем.
  for c in ${ALL/id/account} networksetup; do touch "$S/hang.$c"; done
  s=$(now); out=$(test_of 48 2>&1); rc=$?; elapsed=$(( $(now) - s ))
  t "test: сам вернул ошибку за $elapsed с" eq "$rc" 1
  t "test: названа проверка прав" has "$out" "ПЛОХО: проверка не ответила: права"
  t "test: не выдаёт истечение срока за отказ id" no grep -q 'не определить uid root' <<< "$out"
  t "test: пропуск status указан явно" has "$out" "ПЛОХО: срок test истёк"
  t "test: все внешние команды зависли -> общий предел" test "$elapsed" -lt 48
  t "test: временных файлов нет" test -z "$(find "$T" \( -name 'vpn-guard-status.*' -o -name 'vpn-guard-test.*' \) -print)"
fi

if [ "$PART" = statusend ]; then
  # Без timeout общий срок не обеспечить, но состояние всё равно видно.
  for c in status selftest; do
    status_tunnel
    out=$(/bin/bash -c '. "$1"; . "$2"; need_root() { :; }; TIMEOUT=/no/such/timeout; STATUS_TMPDIR="$3"; "$4"' _ "$HERE/vpn-guard.sh" "$T/env.sh" "$T" "$c" 2>&1); rc=$?
    t "$c без timeout -> код ошибки" test "$rc" != 0
    t "$c без timeout -> сказано о сроке" has "$out" "срок ${c#self} не обеспечен"
    t "$c без timeout -> состояние показано" has "$out" "Служба $M: загружена"
  done

  for c in status selftest; do
    status_tunnel; touch "$S/hang.defaults"
    out=$(/bin/bash -c '. "$1"; . "$2"; need_root() { :; }; STATUS_TMPDIR=/no/such; "$3"' _ "$HERE/vpn-guard.sh" "$T/env.sh" "$c" 2>&1); rc=$?
    t "$c без файла диагностики -> код ошибки" test "$rc" != 0
    t "$c без файла диагностики -> сказано" has "$out" "ПЛОХО: не создать файл диагностики"
    t "$c без файла диагностики -> состояние показано" has "$out" "Служба $M: загружена"
  done

  # Мост прерывает status и test сигналом. Настоящая точка входа с её trap, системные команды подставные.
  { sed '/^if \[ "${BASH_SOURCE/,$d' "$HERE/vpn-guard.sh"; cat "$T/env.sh"; echo "TMO=3; STATUS_TMPDIR='$T'"
    sed -n '/^if \[ "${BASH_SOURCE/,$p' "$HERE/vpn-guard.sh"; } > "$T/entry.sh"
  diag() { find "$T" \( -name 'vpn-guard-status.*' -o -name 'vpn-guard-test.*' \) -print; }
  for c in status:1 test:2; do
    status_tunnel; touch "$S/hang.launchctl"
    /bin/bash "$T/entry.sh" "${c%:*}" >/dev/null 2>&1 & P=$!
    files() { [ "$(diag | wc -l)" -eq "${c#*:}" ]; }
    t "${c%:*}: файлы диагностики созданы" wait_for 20 files
    kill -TERM "$P"; wait "$P" 2>/dev/null; rc=$?
    t "${c%:*}: прерван сигналом SIGTERM" eq "$rc" 143
    t "${c%:*}: после SIGTERM файлов нет" test -z "$(diag)"
  done
fi
;;
esac

if [ "$PART" = flow1 ]; then
reset; tick; t "mac: VPN поднят" eq "$MODE" tunnel; t "mac: туннель разрешён" has_tun
t "setconf: только IPv4 и keepalive" eval 'eq "$(grep -c "^AllowedIPs" "$S/setconf")" 1 && grep -q "^AllowedIPs = 0.0.0.0/0$" "$S/setconf" && grep -q "^PersistentKeepalive = 25$" "$S/setconf"'
reset; touch "$S/wg.reject"; out=$(LOG_TO_FILE=; tick 2>&1); t "wg отверг ключ: сказано, но самого ключа в журнале нет" eval 'has "$out" "ОШИБКА (1): wg setconf не принял конфиг" && ! has "$out" "$(key 1)" >/dev/null'
rm "$S/wg.reject"; reset; tick
t "закрыто раньше, чем появились маршруты" before 'pfctl.* -f ' 'route -n add'
tick; t "повтор: режим держится" eq "$MODE" tunnel
echo old > "$S/hs"; tick; t "сервер молчит -> closed" eq "$MODE" closed; t "сервер молчит: сеть закрыта" shut
t "повтор отложен" test "$NEXT_TRY" -gt "$(date +%s)"
reset; echo none > "$S/hs"; tick; t "нет handshake -> closed" shut; t "нет handshake: DNS убран" test ! -f "$S/dns"
reset; touch "$S/route.leak"; tick; t "маршрут мимо utun -> closed" shut
reset; echo utun4 > "$S/phys"; tick; t "чужой VPN -> closed" shut
reset; tick; echo 192.0.2.254 > "$S/gw"; tick; t "сменилась сеть -> closed" shut; tick; t "после смены сети VPN вернулся" eq "$MODE" tunnel
fi
# Части flow2, flow3 и flow4 не зависят друг от друга, общие у них только эти функции.
swept() { grep -c 'launchctl bootout user/502$' "$S/calls"; }
left() { reset; tick; echo family > "$S/console"; echo "$1" > "$S/session"; : > "$S/calls"; }
# Закрытые службы macOS может запустить снова, поэтому сеть ждёт нескольких спокойных проверок подряд.
calm() { local i; for i in $(seq "$CALM_NEED"); do tick; [ "$MODE" = closed ] || return 1; done; shut && tick; [ "$MODE" = open ]; }
# Непонятный ответ - не доказательство выхода: сеть закрыта, и ничего не завершается.
unclear() {
  local v
  for v in 'fus.fail=' 'gui.code=124' 'gui.code=1' 'ps.bad=junk' 'ps.bad=short' 'ps.bad=torn' 'ps.bad=self' 'who.bad=непонятно'; do
    left "$1"; echo "${v#*=}" > "$S/${v%=*}"; tick; tick; t "ответ с ошибкой ($v, $1) -> закрыто" eval 'shut && eq "$(swept)" 0'; rm "$S/${v%=*}"
  done
}
if [ "$PART" = flow2 ]; then
reset; tick; kill "$(tail -1 "$S/wgpids")"; sleep 0.3; tick; t "процесс VPN упал -> closed" shut
reset; tick; echo family > "$S/console"; tick; t "family на экране, mac не вышел -> closed" shut
echo none > "$S/session"; tick; t "mac вышел -> open" eq "$MODE" open
t "open: туннель убран" eq "$(wg_pids)" ""
t "open: запрет для uid 502 остался" grep -q 'user 502' "$S/pf.rules"
echo root > "$S/console"; tick; t "окно входа -> closed" shut
# После выхода macOS оставляет фоновые службы mac: их закрывает служба, но сеть открывает только пустой список процессов.
left agents; tick; t "остались службы macOS: сеть ещё закрыта" shut; t "и раздел закрыт один раз" eq "$(swept)" 1
t "закрыт после запрета и уборки туннеля" eval 'has_tun; [ $? = 1 ] && eq "$(wg_pids)" "" && has "$(cat "$RUN/state")" "закрываю фоновые службы mac"'
tick; t "служб нет, но сеть ещё закрыта" eval 'shut && has "$(cat "$RUN/state")" "проверяю, что mac вышел полностью"'
echo agents > "$S/session"; tick; echo none > "$S/session"; t "службы мелькнули -> отсчёт заново" calm
t "только раздел этого профиля" no eval 'grep "launchctl bootout" "$S/calls" | grep -v "bootout user/502$"'
for v in app terminal finder sbin tmux sshd sftp euid gui who; do
  left "agents+$v"; tick; tick; t "кроме служб есть $v -> закрыто, ничего не завершено" eval 'shut && eq "$(swept)" 0'
done
for v in gui nohup sftp ruid error; do left "$v"; tick; t "остаток $v -> раздел не трогаем" eval 'shut && eq "$(swept)" 0'; done
left agents; echo 1 > "$S/fus"; tick; t "быстрое переключение -> раздел не трогаем" eval 'shut && eq "$(swept)" 0'
for c in root mac guest; do left agents; echo "$c" > "$S/console"; tick; t "на экране $c -> раздел не трогаем" eq "$(swept)" 0; done
fi
if [ "$PART" = flow3 ]; then
for v in stay fail; do
  left agents; touch "$S/agents.$v"; tick; tick; tick; t "службы не ушли ($v) -> закрыто, без частых повторов" eval 'shut && eq "$(swept)" 1'
  CLEAN_AT=$(( $(now) - CLEAN_GAP )); tick; t "повтор позже ($v), причина названа" eval 'shut && eq "$(swept)" 2 && has "$(cat "$RUN/state")" "фоновые службы mac не закрываются: cfprefsd (920)"'
done
rm -f "$S/agents.fail"; CLEAN_AT=$(( $(now) - CLEAN_GAP )); tick; t "повтор помог -> open" calm
echo agents > "$S/session"; tick; t "службы вернулись при открытой сети -> закрыто, без частых повторов" eval 'shut && eq "$(cat "$S/session")" agents'
need=$CALM_NEED; : > "$S/calls"; CLEAN_AT=$(( $(now) - CLEAN_GAP )); tick
t "позже убраны, и ждём вдвое дольше" eval 'shut && eq "$(swept)" 1 && eq "$CALM_NEED" $((need * 2)) && has "$(cat "$RUN/state")" "закрываю фоновые службы mac"'
t "и снова open" calm
left none; CLEAN_AT=$(now); CALM_NEED=3; tick; tick; tick; echo 1 > "$S/ps.late"; tick; rm "$S/ps.late"
t "процесс мелькнул перед самым открытием -> отсчёт заново" eval 'shut && eq "$CALM" 0'; t "и потом open" calm
CLEAN_AT=$(( $(now) - CALM_KEEP )); tick; t "долгая спокойная работа -> ожидание прежнее" eval 'eq "$MODE" open && eq "$CALM_NEED" 0'
unclear none
fi
if [ "$PART" = flow4 ]; then
unclear agents
left none; echo 1 > "$S/ps.late"; tick; t "процесс появился во время проверки -> закрыто" eval 'shut && eq "$SESSION" present'; rm "$S/ps.late"
reset; tick; rm -f "$RUN/tun.name"; echo family > "$S/console"; echo none > "$S/session"; tick
t "потерянный файл туннеля не прячет wireguard-go" eq "$(wg_pids)" ""
reset; touch "$S/wgnoise"; tick; wait_for 3 eval '[ "$(grep -c . "$RUN/wg.log")" = 6 ]'; out=$(LOG_TO_FILE=; tunnel_down 2>&1); rm -f "$S/wgnoise"
t "сообщения wireguard-go: повтор одной строкой" eq "$out" "wireguard-go: peer(AAAA…BBBB) - Failed to create message (повторов: 3)"
t "и в следующий раз не повторяются" eq "$(LOG_TO_FILE=; tunnel_down 2>&1)" ""
reset; tick; echo "ERROR: (utun9) 2026/01/01 09:00:00 x" >> "$RUN/wg.log"; out=$(LOG_TO_FILE=; tick 2>&1)
t "маленький файл сообщений не трогается" eval 'eq "$out" "" && [ -s "$RUN/wg.log" ]'
out=$(LOG_TO_FILE=; LOG_MAX=5; tick 2>&1)
t "файл сообщений не растёт без конца" eval 'has "$out" "wireguard-go: x" && [ ! -s "$RUN/wg.log" ]'
reset; tick; : > "$S/pf.rules"; tick; t "сброшенные правила восстановлены" has_tun
reset; tick; rm "$S/pf.on"; tick; t "выключенный pf включён снова" test -f "$S/pf.on"
reset; rm "$S/pf.main"; tick; t "точка com.apple восстановлена" test -f "$S/pf.main"
reset; EP_IP=; tick; t "нет конфига -> closed" shut
fi

# --- P0-2, P0-4: сторож, падение и нестарт службы, закрытое состояние на диске ---
if [ "$PART" = service ] || [ "$PART" = procs ]; then
# Правила и /var/run пропадают при перезагрузке, настройки сетевых служб - нет.
reboot_mac() { rm -rf "$RUN"; mkdir -p "$RUN"; : > "$S/pf.rules"; : > "$S/calls"; rm -f "$S/pf.on" "$S/down" "$S/wgpids"; MODE=; LOADED=; DEAD_SINCE=; RECHECK=1; ROUTER_OK=; }
as_watch() { local rc; ROLE=.watch; watch_once; rc=$?; ROLE=; return "$rc"; }
fi
if [ "$PART" = service ]; then
reset; as_watch; t "службы нет -> сторож закрыл сеть" shut
start_open; t "живая служба: сторож не вмешивается" eval 'as_watch && is_open'
sed -i '' 's/^pid=.*/pid=99999999/' "$RUN/state"; LOADED=; as_watch; t "служба упала в open -> сторож закрыл сеть" shut
start_open; sed -i '' "s/^time=.*/time=$(( $(now) - OPEN_MAX - 1 ))/" "$RUN/state"; as_watch; t "служба зависла в open -> сторож закрыл сеть" shut
t "сразу не перезапускает" no grep -q 'launchctl kill' "$S/calls"
DEAD_SINCE=$(( $(now) - KILL_AFTER )); as_watch; t "зависшая служба перезапущена" grep -q 'launchctl kill SIGKILL system/local.vpn-guard$' "$S/calls"
start_tunnel; sed -i '' "s/^time=.*/time=$(( $(now) - 40 ))/" "$RUN/state"; t "долгое подключение VPN - не зависание" as_watch
start_open; : > "$RUN/state"; as_watch; t "испорченный state -> сторож закрыл сеть" shut
reset; DEAD_SINCE=$(( $(now) - DOWN_AFTER )); as_watch; t "служба так и не стартовала -> закрыто и на диске" eval 'services_off && [ -s "$NETFILE" ]'
reset; touch "$S/pf.failload"; as_watch; t "нет службы и pf не работает -> сторож закрыл без pf" shut

fi
# Настоящие процессы службы и сторожа с подставными программами.
if [ "$PART" = procs ]; then
child() { /bin/bash -c '. "$1"; . "$2"; LOG_TO_FILE=1; "$3"' _ "$HERE/vpn-guard.sh" "$T/env.sh" "$1" 2>>"$T/child.err" & KID=$!; disown; }
# Режим именно этой службы: state мог остаться от убитой.
mode_is() { grep -q "^mode=$1\$" "$RUN/state" 2>/dev/null && grep -q "^pid=$D\$" "$RUN/state"; }
gone() { ! kill -0 "$1" 2>/dev/null; }
reset; family_free; child watchdog; W=$KID; child daemon; D=$KID
t "процессы: служба открыла сеть" wait_for 15 mode_is open; t "процессы: сеть открыта" wait_for 5 is_open
t "старт: запрет раньше выключения сети" before 'pfctl -a .* -f ' 'networksetup -set.*Wi-Fi off'
t "старт: старые соединения оборваны" before 'networksetup -set.*Wi-Fi off' 'networksetup -set.*Wi-Fi on'
t "процессы: сторож молчит" eval 'sleep 3; is_open'
kill -KILL "$D"; t "kill -9 службы в open -> закрыто" wait_for 8 pf_shut
child daemon; D=$KID; t "служба вернулась -> open" wait_for 15 mode_is open; t "сеть снова открыта" wait_for 5 is_open
kill -STOP "$D"; t "служба замерла в open -> закрыто" wait_for 14 pf_shut
t "сторож просит launchd перезапустить её" wait_for 12 grep -q 'launchctl kill SIGKILL' "$S/calls"
kill -KILL "$D"
child daemon; D=$KID; t "третий запуск -> open" wait_for 15 mode_is open; kill -TERM "$D"
t "выключение Mac: служба завершилась" wait_for 15 gone "$D"
t "выключение Mac: сетевые службы выключены" services_off; t "выключение Mac: список на диске" test -s "$NETFILE"
kill -TERM "$W"; t "сторож завершился" wait_for 5 gone "$W"
reboot_mac; t "после перезагрузки без службы: сеть закрыта" services_off
echo mac > "$S/console"; echo gui > "$S/session"; go_closed "запуск"
t "старт: сеть включена только после запрета" before 'pfctl -a .* -f ' 'networksetup -set.*Wi-Fi on'
t "старт: и после пробного пакета" before 'ping .*127.77.77.77' 'networksetup -set.*Wi-Fi on'
t "старт: список на диске убран" test ! -e "$NETFILE"; t "старт: закрыто" pf_shut
fi

# --- неясный ответ не считается хорошим ---
if [ "$PART" = unsure ]; then
reset; family_free; mkdir "$RUN/state.new"; tick; tick; t "режим не записать -> обычный интернет не открыт" shut
rmdir "$RUN/state.new"; tick; t "записался -> open" eq "$MODE" open
mkdir "$RUN/state.new"; tick; t "перестал записываться при открытой сети -> закрыто" shut
reset; mkdir "$RUN/state.new"; tick; t "режим не записать -> VPN не разрешён" eval 'shut && ! has_tun'
start_open; sed -i '' 's/^mode=.*/mode=x/' "$RUN/state"; t "непонятный режим: сторож не считает службу живой" no main_alive

start_tunnel; touch "$S/hang.ping"; CHECKED_AT=0; tick; t "ping завис -> закрыто, но pf не назван сломанным" eval 'shut && [ ! -e "$RUN/latch" ]'
rm "$S/hang.ping"; NEXT_TRY=0; tick; t "и проходит само" eq "$MODE" tunnel
touch "$S/ping.drop"; CHECKED_AT=0; tick; t "Wi-Fi пропал посреди проверки -> это не сломанный pf" eval '[ ! -e "$RUN/latch" ] && [ "$MODE" != failed ] && [ -z "$ROUTER_OK" ]'
rm "$S/ping.drop" "$S/nonet"; NEXT_TRY=0; tick; tick; t "Wi-Fi вернулся -> VPN" eq "$MODE" tunnel

start_tunnel; t "проверка туннеля проходит" tunnel_ok
touch "$S/route.fail"; t "route ответил с ошибкой -> туннель не подтверждён" no tunnel_ok; rm "$S/route.fail"
echo 10.2.0.10 > "$S/dns.is"; t "похожий адрес DNS не подходит" no tunnel_ok; rm "$S/dns.is"
( n=0; wg_pids() { [ ! -e "$T/asked" ] || return 1; touch "$T/asked"; echo 99999999; }; run() { return 1; }; tunnel_down 2>/dev/null ); rc=$?
t "список процессов перестал читаться -> туннель не считается убранным" eval '[ "$rc" != 0 ] && [ -e "$RUN/tun.name" ]'

# Второй профиль удалили из macOS.
printf 'GUARD_USER=mac\nOPEN_USER=gone\n' > "$SETTINGS"; reset; tick
t "второго профиля нет в macOS: у первого VPN" eq "$MODE" tunnel
echo gone > "$S/console"; echo none > "$S/session"; tick; t "и обычный интернет не открывается" shut
out=$(/bin/bash -c '. "$1"; . "$2"; need_root() { :; }; status' _ "$HERE/vpn-guard.sh" "$T/env.sh" 2>&1); t "status говорит об этом" has "$out" "ВНИМАНИЕ: профиля gone нет в macOS"
# Выбран вариант one, но команда оборвалась до перезапуска службы: она примет готовый выбор сама, а недописанный нет.
printf 'GUARD_USER=mac\nOPEN_USER=\n' > "$SETTINGS.new"; echo mac > "$S/console"; echo gui > "$S/session"
SETTINGS_AT=0; NEXT_TRY=0; tick; t "выбор не дописан -> закрыто" shut
mv "$SETTINGS.new" "$SETTINGS"; SETTINGS_AT=$(now); NEXT_TRY=0; tick; t "выбор записан, служба ещё не перечитала -> закрыто" shut
SETTINGS_AT=0; NEXT_TRY=0; tick; t "служба перечитала настройки -> VPN" eval 'eq "$MODE" tunnel && [ -z "$OPEN_USER" ]'
printf 'GUARD_USER=mac\nOPEN_USER=family\n' > "$SETTINGS"
# Разовый сбой при старте службы.
reset; GUARD_UID=; SETTINGS_AT=$(now); tick; t "настройки не прочитаны -> закрыто" shut
tick; t "повтор не сразу" test -z "$GUARD_UID"; SETTINGS_AT=0; tick; t "настройки прочитаны снова -> VPN" eq "$MODE" tunnel

# Откат: признаки незаконченной работы остаются до успеха.
start_tunnel; touch "$S/pf.failrules"; t "правила не снялись -> не успех" no cleanup_all
t "повтор снова пробует" eval ': > "$S/calls"; ! cleanup_all && grep -q "F rules" "$S/calls"'
rm "$S/pf.failrules" "$RUN"/rules*; t "даже без файлов rules повтор снимает запрет" eval 'cleanup_all && [ ! -s "$S/pf.rules" ]'
start_tunnel; touch "$S/pf.failtoken"; t "pf не освободился -> токен цел" eval '! cleanup_all && [ -s "$RUN/pf.token" ]'
touch "$S/pf.lost"; t "pf этого токена уже не знает -> готово" eval 'cleanup_all && [ ! -e "$RUN/pf.token" ]'
fi

# --- P1-1: конец пробного срока ---
if [ "$PART" = trial ]; then
start_tunnel; echo $(( $(now) + 100 )) > "$TRIAL"; tick; t "проба идёт: VPN работает" eq "$MODE" tunnel
echo 1 > "$TRIAL"; : > "$S/calls"; tick
t "срок вышел в сеансе mac -> закрыто" pf_shut; t "туннель убран" eq "$(wg_pids)" ""; t "причина в state" has "$(cat "$RUN/state")" "пробный срок вышел"
tick; tick; t "и остаётся закрыто" pf_shut
t "защита не снята" no grep -qE 'launchctl (disable|bootout)|-F rules|-X ' "$S/calls"
family_free; tick; t "family после пробы: обычные правила службы" eq "$MODE" open
echo mac > "$S/console"; echo gui > "$S/session"; tick; t "mac вошёл снова -> закрыто" pf_shut
reset; echo 1 > "$TRIAL"; echo family > "$S/console"; tick; t "срок вышел, у family остались процессы mac -> закрыто" pf_shut
reset; echo мусор > "$TRIAL"; tick; t "испорченный срок в сеансе mac -> закрыто" pf_shut
rm "$TRIAL"; tick; t "срок снят (on) -> VPN работает" eq "$MODE" tunnel
fi

# --- откат, журнал, права ---
if [ "$PART" = rollback ]; then
reset; tick; t "откат успешен" cleanup_all
t "откат: правил нет" test ! -s "$S/pf.rules"; t "откат: pf освобождён" test ! -f "$S/pf.on"; t "откат: DNS убран" test ! -f "$S/dns"
t "повторный откат безопасен" cleanup_all
reset; go_closed x; net_off; t "службы выключены" services_off; t "откат возвращает службы" cleanup_all
t "службы включены" grep -q '^on Wi-Fi' "$S/services"; t "интерфейс поднят" test ! -f "$S/down"
reset; go_closed x; net_off; touch "$S/net.fail"; t "службы не включились -> откат не завершён" no cleanup_all; t "список служб цел" test -s "$NETFILE"
reset; go_closed x; net_off; sed -i '' '/USB/d' "$S/services"; t "вынутый адаптер не мешает откату" cleanup_all
LOG_MAX=10; LOG_KEEP=3; for i in 1 2 3 4 5 6; do log "сообщение номер $i"; done
t "ротация: не больше 3 архивов" eval '[ -f "$LOG.3" ] && [ ! -f "$LOG.4" ]'
t "журнал закрыт от чужих" eq "$(/usr/bin/stat -f %Lp "$LOG")" 600
t "папка не root отклонена" no check_root_path "$CONF"
chmod 644 "$CONF"; t "открытый ключ отклонён" no check_secret_mode "$CONF"; chmod 600 "$CONF"

# --- установщик без --yes ничего не создаёт ---
# vpn-guard может по-настоящему стоять на этом Mac: сравниваем, что было до и после. Номера файлов без времени: службы живые.
REAL='/Library/Application Support/vpn-guard'
real() { ls -di "$REAL" /var/run/vpn-guard 2>&1; ls -li /Library/LaunchDaemons/local.vpn-guard.plist /Library/LaunchDaemons/local.vpn-guard-watchdog.plist 2>&1; }
was=$(real)
for f in wg wggo; do printf '#!/bin/sh\n' > "$T/$f"; chmod +x "$T/$f"; done
# Для пробного прогона достаточно одного обычного профиля. Системный nobody вторым быть не может.
try_install() { /bin/bash "$HERE/install.sh" --wg-conf "$CONF" --wg "$T/wg" --wireguard-go "$T/wggo" --guard-user "$(id -un)" "$@" 2>&1; }
t "install: системный профиль отклонён" has "$(try_install --open-user nobody)" "неверные имена профилей"
if no_pf; then echo "ПРОПУСК: пробный прогон install.sh (вызывает pfctl -n и networksetup)"
else
  out=$(try_install); rc=$?
  if [ -e "$REAL" ]; then t "install: поверх установленного отказал" has "$rc $out" "уже установлено"
  else
    t "install: пробный прогон" eq "$rc $(printf '%s\n' "$out" | tail -1)" "0 Пробный прогон завершён, ничего не изменено."
    [ "$rc" = 0 ] || printf '%s\n' "$out"
  fi
fi
printf '/opt/homebrew/lib/libx.dylib' >> "$T/wg"
t "install: зависимость от Homebrew отклонена" has "$(try_install)" "сторонних библиотек"
if [ -x /Library/Developer/CommandLineTools/usr/bin/clang ]; then
  # Библиотека не из известных мест: её мог бы подменить обычный пользователь.
  echo 'int x(void){return 1;}' > "$T/x.c"; echo 'int x(void); int main(void){return x();}' > "$T/y.c"
  /usr/bin/clang -dynamiclib -install_name "${T/\/\///}/x.so" -o "$T/x.so" "$T/x.c" && /usr/bin/clang -o "$T/wg" "$T/y.c" "$T/x.so"
  t "install: библиотека из чужой папки отклонена" eval 'out=$(try_install); has "$out" "сторонних библиотек: /" && has "$out" "${T##*/}/x.so"'
fi
t "install: без имён профилей не начинает" has "$(/bin/bash "$HERE/install.sh" --wg-conf "$CONF" --wg "$T/wg" --wireguard-go "$T/wggo" 2>&1)" "--guard-user ПРОФИЛЬ"
t "uninstall: пробный прогон" eval '/bin/bash "$HERE/uninstall.sh" | grep -q "ничего не изменено"'
t "система не тронута" eq "$(real)" "$was"
fi

# --- команды целиком: off, on и status как отдельные процессы на launchd с памятью ---
M=local.vpn-guard; W=local.vpn-guard-watchdog
command_of() { /bin/bash -c '. "$1"; . "$2"; need_root() { :; }; [ -z "${4:-}" ] || eval "$4"; echo $$ > "$S/victim"; "$3"' _ "$HERE/vpn-guard.sh" "$T/env.sh" "$1" "${2:-}" 2>&1; }
loaded() { [ -f "$S/jobs/$M" ] && [ -f "$S/jobs/$W" ] && kill -0 "$(cat "$S/jobs/$M")" 2>/dev/null && kill -0 "$(cat "$S/jobs/$W")" 2>/dev/null; }
unloaded() { [ ! -f "$S/jobs/$M" ] && [ ! -f "$S/jobs/$W" ]; }
disabled_count() { ls "$S" | grep -c '^disabled\.'; }
wifi() { grep -q "^$1 Wi-Fi" "$S/services"; }
# Защита работает, сеть закрыта обоими барьерами: в этом виде off застаёт её после остановки службы.
protected() {
  reset; mkdir "$S/jobs"; touch "$S/pf.on" "$S/pf.noanchor"; rm -f "$LOCK"
  "$LAUNCHCTL" bootstrap system "$T/wplist"; "$LAUNCHCTL" bootstrap system "$T/plist"
  render_rules closed | tee "$RUN/rules.conf" > "$S/pf.rules"; cp "$S/pf.rules" "$RUN/rules.snapshot"
  echo 777 > "$RUN/pf.token"; echo en0 > "$RUN/if-down"; touch "$S/down"
  printf 'Wi-Fi\nUSB 10/100 LAN\n' > "$NETFILE"; sed -i '' -E 's/^on (Wi-Fi|USB)/off \1/' "$S/services"
  wait_for 5 test -f "$RUN/state" || echo "     служба не ожила"
  : > "$S/calls"
}

if [ "$PART" = txn ]; then
protected; out=$(command_of off); rc=$?
t "off: код 0" eq "$rc" 0; t "off: сказано прямо" has "$out" "Защита ВЫКЛЮЧЕНА"
t "off: службы выгружены и не вернутся" eval 'unloaded && eq "$(disabled_count)" 2'; t "off: сеть открыта" wifi on
t "off: сеть открывается после выгрузки" before "bootout system/$M\$" 'networksetup -set.*Wi-Fi on'
t "off: автозапуск отключён последним" before 'networksetup -set.*USB.* on' "launchctl disable"
t "off: повтор безвреден" command_of off >/dev/null

# R13
protected; touch "$S/fail.disable.$M"; out=$(command_of off); rc=$?
t "R13: disable второй службы упал -> не успех" no eq "$rc" 0 >/dev/null
t "R13: названа причина" has "$out" "автозапуск не отключён: $M."; t "R13: успеха не объявлено" no eval 'has "$out" "ВЫКЛЮЧЕНА" >/dev/null'
t "R13: status показывает" has "$(command_of status)" "ВНИМАНИЕ: автозапуск службы $M не отключён"
rm "$S/fail.disable.$M"; t "R13: повтор off доводит до конца" eval 'command_of off >/dev/null && eq "$(disabled_count)" 2'
# Сторож один после перезагрузки держал бы сеть закрытой без VPN: пока он не отключён, служба остаётся с ним.
protected; touch "$S/fail.disable.$W"; out=$(command_of off); rc=$?
t "off: disable сторожа упал -> служба тоже не отключена" eval '[ "$rc" != 0 ] && eq "$(disabled_count)" 0 && has "$out" "автозапуск не отключён: $W $M." && ! grep -q "disable system/$M\$" "$S/calls"'
rm "$S/fail.disable.$W"; t "и повтор off доводит до конца" eval 'command_of off >/dev/null && eq "$(disabled_count)" 2'
protected; touch "$S/fail.disable.$W" "$S/disabled.$M"; out=$(command_of off); t "остаётся один сторож -> сказано, что будет" has "$out" "он закроет сеть, а VPN не включится"; rm "$S/fail.disable.$W"
# То же при включении: сторожу разрешаем запуск вторым.
command_of off >/dev/null; touch "$S/fail.enable.$M"; out=$(command_of on); rc=$?; rm "$S/fail.enable.$M"
t "on: служба не включена -> сторож тоже" eval '[ "$rc" != 0 ] && eq "$(disabled_count)" 2 && unloaded'
touch "$S/fail.enable.$W"; out=$(command_of on); rc=$?; rm "$S/fail.enable.$W"
t "on: сторож не включён -> ничего не запущено" eval '[ "$rc" != 0 ] && [ ! -e "$S/disabled.$M" ] && [ -e "$S/disabled.$W" ] && unloaded'
command_of off >/dev/null; touch "$S/pf.noread"; out=$(command_of status); rm "$S/pf.noread"
t "выключено, а правила не прочитать -> status говорит" has "$out" "ПЛОХО: не проверить, снят ли запрет, повтори off"
protected; sed -i '' 's/^on /off /' "$S/services"; rm -f "$NETFILE"; t "off: службы выключены, а записи о них нет -> сказано" has "$(command_of off)" "ВНИМАНИЕ: в macOS выключены все сетевые службы"
protected; touch "$S/disabled.$M"; t "загружена, но без автозапуска -> ПЛОХО" has "$(command_of status)" "ПЛОХО: автозапуск службы $M отключён"

# R14
untouched() { wifi off && [ -s "$S/pf.rules" ] && [ -f "$RUN/state" ] && ! grep -qE -- '-F rules|-X |-setnetwork' "$S/calls"; }
for c in hang 1 5 124; do
  protected; if [ "$c" = hang ]; then touch "$S/lc.hang"; else echo "$c" > "$S/lc.code"; fi
  out=$(command_of off); rc=$?
  t "R14: launchctl print ($c) -> off отказал" no eq "$rc" 0 >/dev/null
  t "R14 ($c): сеть и правила не тронуты, службы не выгружены" eval 'untouched && loaded && ! grep -q bootout "$S/calls"'
  t "R14 ($c): status не говорит «не загружена»" no eval 'command_of status | grep -q "НЕ загружена"'
done
protected; echo 5 > "$S/lc.code.after"; out=$(command_of off 'STOP_TRIES=3'); rc=$?
t "R14: неизвестность после bootout -> отказ до cleanup_all" eval '[ "$rc" != 0 ] && untouched && [ "$(disabled_count)" = 0 ]'
protected; touch "$S/fail.bootout.$M"; out=$(command_of off 'STOP_TRIES=3'); rc=$?
t "служба не выгрузилась -> сторож возвращён, сеть закрыта" eval '[ "$rc" != 0 ] && untouched && loaded'
fi

if [ "$PART" = start ]; then
protected; rm -f "$S"/disabled.*; t "on при работающей защите" command_of on >/dev/null
# R15
protected; touch "$S/slow.bootout"; "$LAUNCHCTL" bootout "system/$W"; "$LAUNCHCTL" bootout "system/$M"; rm "$S/slow.bootout"
# Промежуток больше времени выгрузки, как и на Mac: там 6 с против ExitTimeOut сторожа 5 с.
out=$(command_of on 'CONFIRM_GAP=4; START_MAX=20'); rc=$?
t "R15: on поверх идущей выгрузки" eq "$rc" 0; sleep 5; t "R15: через 5 с обе службы работают" loaded
protected; touch "$S/slow.bootout"; "$LAUNCHCTL" bootout "system/$W"; rm "$S/slow.bootout"
t "R15: выгружается только сторож" command_of on 'CONFIRM_GAP=4; START_MAX=20' >/dev/null; sleep 5; t "R15: через 5 с сторож на месте" loaded
fi

if [ "$PART" = stale ]; then
# R16
stale() { printf 'mode=closed\ntime=%s\npid=%s\ndetail=старый\n' "$(now)" "$$" > "$RUN/state"; }
protected; command_of off >/dev/null; stale; touch "$S/fail.bootstrap.$M"; out=$(command_of on 'START_MAX=3'); rc=$?
t "R16: старый state, служба не стартует -> ошибка" no eq "$rc" 0 >/dev/null; t "R16: старый state убран" test ! -e "$RUN/state"
t "R16: успеха не объявлено" no eval 'has "$out" "Обе службы работают" >/dev/null'
protected; command_of off >/dev/null; touch "$S/job.silent"; stale; t "R16: служба молчит -> ошибка" no command_of on 'START_MAX=3' >/dev/null
protected; touch "$S/job.silent"; sleep 0.5; stale; t "R16: state от чужого живого процесса -> ошибка" no command_of on 'START_MAX=3' >/dev/null
protected; echo 5 > "$S/lc.code"; t "launchd не отвечает -> on не успешен" no command_of on 'START_MAX=3' >/dev/null
fi

if [ "$PART" = lock ]; then
# R17
protected; touch "$S/slow.bootout"; command_of off > "$T/off.out" & P=$!
wait_for 5 grep -q "bootout" "$S/calls"; cp "$S/pf.rules" "$T/rules.was"; cp "$RUN/state" "$T/state.was"
for c in on off; do
  out=$(command_of "$c"); rc=$?
  t "R17: $c во время off отвергнут" no eq "$rc" 0 >/dev/null; t "R17: $c назвал причину" has "$out" "ещё выполняется"
done
t "R17: отвергнутый on ничего не запускал" no grep -qE 'launchctl (enable|bootstrap)' "$S/calls"
t "R17: правила целы" cmp -s "$S/pf.rules" "$T/rules.was"; t "R17: state цел" test -s "$RUN/state"
wait "$P"; t "R17: сам off закончил" eq "$?" 0
t "R17: после него on проходит" command_of on >/dev/null
t "метка снята, когда команд нет" "$LOCKF" -s -k -t 0 "$LOCK" /usr/bin/true
( exec 3<>"$LOCK"; "$LOCKF" -s -t 0 3 && command_of on > "$T/on.out" ); t "унаследованная от моста метка принята" eq "$?" 0
ln -sf "$T/victim-file" "$T/base/link"; t "метка-ссылка отклонена" no command_of on 'LOCK="$BASE/link"' >/dev/null; t "файл по ссылке не создан" test ! -e "$T/victim-file"
# R18
protected; ( while [ -d "$T" ] && [ ! -f "$T/stop" ]; do command_of status 'CMD=.status.$$' >/dev/null; done ) & A=$!
( while [ -d "$T" ] && [ ! -f "$T/stop" ]; do command_of status 'CMD=.status.$$' >/dev/null; done ) & B=$!
bad=0; for i in 1 2 3; do
  command_of off > "$T/off.out" || { bad=$((bad+1)); cat "$T/off.out"; }
  render_rules closed | tee "$RUN/rules.conf" > "$S/pf.rules"
done
touch "$T/stop"; wait "$A" "$B"; t "R18: status в цикле не портит off" eq "$bad" 0
t "R18: файл ошибок pf у команд свой" eval 'no grep -n "pf\$ROLE\.err" "$HERE/vpn-guard.sh" && no eval "ls \"$RUN\" | grep -q \"^pf.err\""'
fi

case "$PART" in setup|keep|servers|second|proxy|profiles|allusers)
# Копия исходников, в ней все пути и программы подставные, root не нужен.
SRC="$T/src"; mkdir "$SRC"; cp "$HERE"/*.sh "$HERE"/*.plist "$SRC/"
cat "$T/env.sh" - >> "$T/shim" <<'M'
need_root() { :; }
check_root_path() { [ -e "$1" ]; }
chown() { :; }
install() { local a=(); while [ $# -gt 0 ]; do case "$1" in -o|-g) shift 2 ;; *) a+=("$1"); shift ;; esac; done; /usr/bin/install "${a[@]}"; }
M
cat "$T/shim" >> "$SRC/vpn-guard.sh"
case "$(/bin/bash -c '. "$1"; echo "$BASE|$PLIST|$WATCH_PLIST|$RUN|$LAUNCHCTL|$PFCTL|$NETSETUP"' _ "$SRC/vpn-guard.sh")" in
  "$T/base|$T/plist|$T/wplist|$T/run|$T/m/launchctl|$T/m/pfctl|$T/m/networksetup") ;;
  *) echo "FAIL подмена путей не сработала, установщик не запускаю"; exit 1 ;;
esac
hold() { rm -f "$T/held"; ( exec 3<>"$LOCK"; "$LOCKF" -s -t 5 3 || exit 1; touch "$T/held"; exec sleep 60 ) & H=$!; wait_for 5 test -f "$T/held"; }
# Функция guard с аргументами: call set_conf ФАЙЛ
call() { /bin/bash -c '. "$1"; LOG_TO_FILE=; shift; "$@"' _ "$SRC/vpn-guard.sh" "$@" 2>&1; }
esac

if [ "$PART" = keep ]; then
list() { ls "$SERVERS" 2>/dev/null | tr '\n' ' '; }
conf '# US-MA#301' > "$T/us.conf"; conf '# JP#5' 192.0.2.30:51820 > "$T/jp.conf"; conf '# JP#5' 192.0.2.99:51820 > "$T/jp2.conf"; conf '# FR#8' 192.0.2.41:51820 > "$T/fr.conf"
protected; t "status: обе службы работают" no has "$(command_of status)" "не работает" >/dev/null
touch "$S/lc.waiting"; t "служба загружена, но не запущена -> ПЛОХО" has "$(command_of status)" "ПЛОХО: служба $M загружена, но не работает"; rm "$S/lc.waiting"
# Режим сменился, пока status проверял правила: показан новый.
out=$(command_of status 'pf_main() { if [ ! -e "$T/once" ]; then : > "$T/once"; echo tunnel > "$S/job.mode"; sleep 0.6; fi; echo first; }; T='"'$T'")
t "status: режим и правила из одного времени" eval 'has "$out" "Режим: tunnel" && ! has "$out" "Режим: closed" >/dev/null'; echo closed > "$S/job.mode"

# Импорт оборвался между заменами: список возвращается целиком.
cp "$T/us.conf" "$CONF"; rm -rf "$SERVERS"; call add_servers "$T/jp.conf" >/dev/null
out=$(cat "$T/jp2.conf" "$T/fr.conf" | call eval 'mv() { command mv "$@" || return; case "$*" in *"new/FR-8.conf "*) kill -KILL $$ ;; esac; }; add_servers -'); rc=$?
t "обрыв посреди импорта" eval 'eq "$rc" 137 && cmp -s "$SERVERS/JP-5.conf" "$T/jp2.conf" && [ -f "$SERVERS/FR-8.conf" ] && [ -d "$BASE/restore" ]'
out=$(command_of status); t "status: добавление прервалось, лишнего сервера нет" eval 'has "$out" "добавление серверов прервалось" && has "$out" "Можно выбрать: JP-5" && ! has "$out" "FR-8" >/dev/null'
call remove_server NL-1 >/dev/null; t "следующая команда вернула прежний список" eval 'cmp -s "$SERVERS/JP-5.conf" "$T/jp.conf" && eq "$(list)" "JP-5.conf " && [ ! -e "$BASE/restore" ] && [ ! -e "$BASE/incoming" ]'
out=$(cat "$T/jp2.conf" "$T/fr.conf" | call eval 'mv() { case "$*" in *"new/FR-8.conf "*|*"servers/new "*) return 1 ;; *) command mv "$@" ;; esac; }; add_servers -'); rc=$?
t "не вышла ни запись, ни возврат -> копия цела" eval '[ "$rc" != 0 ] && has "$out" "прежний вернёт" && cmp -s "$BASE/restore/JP-5.conf" "$T/jp.conf"'
out=$(call eval 'cp() { return 1; }; use_server JP-5'); rc=$?; t "пока список не восстановлен, менять сервер нельзя" eval '[ "$rc" != 0 ] && cmp -s "$CONF" "$T/us.conf" && [ -d "$BASE/restore" ]'
t "и повтор восстанавливает" eval 'call use_server JP-5 >/dev/null && cmp -s "$CONF" "$T/jp.conf" && eq "$(list)" "JP-5.conf US-MA-301.conf "'

# Новый файл того же сервера: прежний не теряется, и прежние друг друга не вытесняют.
old_is() { [ "$(tail -n +2 "$SERVERS/JP-5-OLD${2:-}.conf")" = "$(cat "$1")" ]; }
call add_servers "$T/jp2.conf" >/dev/null; touch "$S/deny.kill"; out=$(call use_server JP-5); rc=$?; rm "$S/deny.kill"
t "служба не приняла перезапуск -> конфиг прежний" eval '[ "$rc" != 0 ] && has "$out" "прежний конфиг оставлен" && has "$out" "остался в списке: JP-5-OLD" && cmp -s "$CONF" "$T/jp.conf" && [ ! -e "$CONF.prev" ]'
out=$(call use_server JP-5); t "новый файл применён, прежний в списке" eval 'cmp -s "$CONF" "$T/jp2.conf" && eq "$(tail -n +2 "$SERVERS/JP-5-OLD.conf")" "$(cat "$T/jp.conf")" && [ ! -e "$CONF.prev" ]'
t "к прежнему можно вернуться" eval 'call use_server JP-5-OLD >/dev/null && has "$(command_of status)" "Сервер VPN: JP-5-OLD"'
t "и копий копий не появляется" eval 'call use_server JP-5 >/dev/null && eq "$(list)" "JP-5-OLD.conf JP-5.conf US-MA-301.conf "'
call add_servers "$T/jp.conf" >/dev/null; call use_server US-MA-301 >/dev/null; t "уход к другому серверу сохраняет файл, который работал" eval 'old_is "$T/jp2.conf" 2 && old_is "$T/jp.conf"'
# То же для сервера, который сейчас не выбран: оба пути добавления.
call remove_server JP-5-OLD >/dev/null; cp "$SERVERS/JP-5.conf" "$T/jp.was"; conf '# JP#5' 192.0.2.77:51820 > "$T/jp3.conf"; conf '# JP#5' 192.0.2.78:51820 > "$T/jp4.conf"
out=$(call add_servers "$T/jp3.conf"); t "замена невыбранного сервера: прежний файл в списке" eval 'has "$out" "остался в списке: JP-5-OLD" && old_is "$T/jp.was" && cmp -s "$SERVERS/JP-5.conf" "$T/jp3.conf"'
out=$(call add_servers "$T/jp3.conf"); t "тот же файл ещё раз ничего не вытесняет" old_is "$T/jp.was"
out=$(cat "$T/jp4.conf" "$T/fr.conf" | call add_servers -); rc=$?
t "из приложения то же самое" eval 'eq "$rc" 0 && has "$out" "остался в списке: JP-5-OLD3" && ! has "$out" "Добавлен сервер JP-5-OLD" >/dev/null && old_is "$T/jp3.conf" 3 && old_is "$T/jp2.conf" 2 && old_is "$T/jp.was" && cmp -s "$SERVERS/JP-5.conf" "$T/jp4.conf" && [ -f "$SERVERS/FR-8.conf" ]'
out=$(cat "$T/jp.conf" "$T/fr.conf" | call eval 'mv() { case "$*" in *"new/JP-5-OLD4.conf "*) return 1 ;; *) command mv "$@" ;; esac; }; add_servers -'); rc=$?
t "копия не записалась -> список прежний" eval '[ "$rc" != 0 ] && [ ! -e "$SERVERS/JP-5-OLD4.conf" ] && old_is "$T/jp3.conf" 3 && cmp -s "$SERVERS/JP-5.conf" "$T/jp4.conf" && [ ! -e "$BASE/restore" ] && [ ! -e "$BASE/incoming" ]'
# Вернулись на прежний файл, а сервер получил ещё один новый: рабочий файл остаётся под своим именем.
rm -rf "$SERVERS"; cp "$T/jp.conf" "$CONF"; call add_servers "$T/jp2.conf" >/dev/null; call use_server JP-5 >/dev/null; call use_server JP-5-OLD >/dev/null
for v in 3 4; do call add_servers "$T/jp$v.conf" >/dev/null; done; cp "$SERVERS/JP-5.conf" "$T/now"
t "выбран JP-5-OLD, добавлены новые JP-5 -> его файл на месте" eval 'old_is "$T/jp.conf" && old_is "$T/jp2.conf" 2 && old_is "$T/jp3.conf" 3 && cmp -s "$T/now" "$T/jp4.conf" && cmp -s "$CONF" "$SERVERS/JP-5-OLD.conf"'
t "status не зовёт на другой файл" no eval 'has "$(command_of status)" "ещё не действует" >/dev/null'
# set-conf: и файл из списка, и нынешний конфиг, для которого уже добавлен новый.
rm -rf "$SERVERS"; cp "$T/us.conf" "$CONF"; call add_servers "$T/jp.conf" >/dev/null; call set_conf "$T/jp2.conf" >/dev/null
t "set-conf другого сервера: прежний его файл в списке" eval 'cmp -s "$CONF" "$T/jp2.conf" && old_is "$T/jp.conf"'
call add_servers "$T/jp3.conf" >/dev/null; call set_conf "$T/fr.conf" >/dev/null; t "set-conf: нынешний конфиг не потерян" eval 'cmp -s "$CONF" "$T/fr.conf" && old_is "$T/jp2.conf" 2'
# Испорченный файл в списке не мешает заменить его исправным.
for v in file -; do echo мусор > "$SERVERS/JP-5.conf"; if [ "$v" = file ]; then call add_servers "$T/jp4.conf"; else call add_servers - < "$T/jp4.conf"; fi >/dev/null
  t "испорченный файл заменён исправным ($v)" cmp -s "$SERVERS/JP-5.conf" "$T/jp4.conf"; done
# Имя предельной длины: хвост прежней копии в предел не входит.
v=$(printf 'A%.0s' $(seq 27)); conf "# NL-$v#1" > "$T/l1.conf"; conf "# NL-$v#1" 192.0.2.90:51820 > "$T/l2.conf"
call add_servers "$T/l1.conf" >/dev/null; call add_servers "$T/l2.conf" >/dev/null; t "длинное имя: прежний файл в списке, его можно выбрать" eval '[ -f "$SERVERS/NL-$v-1-OLD.conf" ] && call use_server "NL-$v-1-OLD" >/dev/null && eq "$(server_name "$CONF")" "NL-$v-1-OLD"'
command_of off >/dev/null; render_rules closed > "$S/pf.rules"; t "запрет остался без службы -> status говорит" has "$(command_of status)" "ПЛОХО: запрет ещё стоит, повтори off"
fi

if [ "$PART" = servers ]; then
list() { ls "$SERVERS" 2>/dev/null | tr '\n' ' '; }
main_pid() { cat "$S/jobs/$M"; }
conf '# US-MA#301' > "$T/us.conf"; conf '# NL-FREE#12' 192.0.2.20:51820 > "$T/nl.conf"; conf '# JP#5' 192.0.2.30:51820 | sed "s/\$/$(printf '\r')/" > "$T/jp.conf"
conf > "$T/noname.conf"
for v in 'US-MA#301=US-MA-301' 'NL#12=NL-12' 'US-FL#7-TOR=US-FL-7-TOR' 'Key for mac=' '../../x#1=' 'NL#1 $(id)=' 'nl#1=' "NL-$(printf 'A%.0s' $(seq 40))#1="; do
  conf "# ${v%=*}" > "$T/one.conf"; t "имя сервера: ${v%=*}" eq "$(server_name "$T/one.conf")" "${v#*=}"
done
{ cat "$T/us.conf"; printf 'PresharedKey = %s # NL#9\n' "$(key 3)"; } > "$T/psk.conf"
t "PresharedKey с решёткой в комментарии не мешает" eval 'load_conf "$T/psk.conf" && eq "$EP_IP" 192.0.2.10 && eq "$(server_name "$T/psk.conf")" US-MA-301'

protected; cp "$T/us.conf" "$CONF"; rm -rf "$SERVERS"
t "status: только нынешний сервер" eval 'out=$(command_of status); has "$out" "Сервер VPN: US-MA-301" && ! has "$out" "Можно выбрать" >/dev/null'
was=$(main_pid)
out=$(call add_servers "$T/nl.conf" "$T/noname.conf" "$T/none" /etc/hosts "$T/jp.conf"); rc=$?
t "add-server: годные добавлены, об остальных сказано" eval '[ "$rc" != 0 ] && eq "$(list)" "JP-5.conf NL-FREE-12.conf " && eq "$(echo "$out" | grep -c "не добавлен")" 3'
t "add-server: ключ в вывод не попал" no eval 'has "$out" "$(key 1)" >/dev/null'
t "add-server: права" eq "$(stat -f %Lp "$SERVERS" "$SERVERS/JP-5.conf" | tr '\n' ' ')" "700 600 "
t "add-server: службу и конфиг не тронул" eval 'cmp -s "$CONF" "$T/us.conf" && eq "$(main_pid)" "$was"'
t "status: список" eval 'out=$(command_of status); has "$out" "Можно выбрать: JP-5 NL-FREE-12"'
# add-server -: файлы подряд из stdin, как их присылает мост. Либо все, либо ни один.
conf '# DE#7' 192.0.2.40:51820 > "$T/de.conf"; conf '# FR#8' 192.0.2.41:51820 > "$T/fr.conf"
kept() { eq "$(list)" "JP-5.conf NL-FREE-12.conf " && [ ! -e "$BASE/incoming" ] && cmp -s "$CONF" "$T/us.conf" && eq "$(main_pid)" "$was"; }
for v in 'fr noname=нет имени сервера' 'fr fr=прислан дважды' 'fr postup=не подошёл' 'junk=это не файлы WireGuard' 'empty=файлов нет' 'huge=слишком большие'; do
  conf 'PostUp = touch /tmp/x' > "$T/postup.conf"; echo привет > "$T/junk.conf"; : > "$T/empty.conf"; { cat "$T/fr.conf"; head -c 40000 /dev/zero | tr '\0' '#'; } > "$T/huge.conf"
  out=$(for f in ${v%%=*}; do cat "$T/$f.conf"; done | call add_servers -); rc=$?
  t "add-server - (${v%%=*}): отказ, список прежний" eval '[ "$rc" != 0 ] && has "$out" "${v#*=}" && kept'
done
out=$(cat "$T/de.conf" "$T/fr.conf" | call add_servers -); rc=$?
t "add-server -: добавлены оба" eval 'eq "$rc" 0 && eq "$(list)" "DE-7.conf FR-8.conf JP-5.conf NL-FREE-12.conf " && cmp -s "$SERVERS/DE-7.conf" "$T/de.conf" && cmp -s "$SERVERS/FR-8.conf" "$T/fr.conf"'
t "add-server -: ключей нет ни в выводе, ни в лишних файлах" eval '! has "$out" "$(key 1)" >/dev/null && [ ! -e "$BASE/incoming" ] && eq "$(stat -f %Lp "$SERVERS/DE-7.conf")" 600'
t "add-server -: службу и конфиг не тронул" eval 'cmp -s "$CONF" "$T/us.conf" && eq "$(main_pid)" "$was"'
rm "$SERVERS/DE-7.conf" "$SERVERS/FR-8.conf"
# Запись сорвалась на втором файле: первый возвращается к прежнему виду.
conf '# JP#5' 192.0.2.99:51820 > "$T/jp2.conf"; cp "$SERVERS/JP-5.conf" "$T/jp.was"
out=$(cat "$T/jp2.conf" "$T/de.conf" "$T/fr.conf" | call eval 'mv() { case "$*" in *"new/FR-8.conf "*) return 1 ;; *) command mv "$@" ;; esac; }; add_servers -'); rc=$?
t "add-server -: сбой записи -> список прежний" eval '[ "$rc" != 0 ] && has "$out" "ничего не добавлено" && kept && cmp -s "$SERVERS/JP-5.conf" "$T/jp.was"'
mkdir "$BASE/incoming"; cp "$T/us.conf" "$BASE/incoming/all"; call add_servers "$T/jp.conf" >/dev/null; t "add-server: ключи после прежней аварии убраны" test ! -e "$BASE/incoming"
out=$(call add_servers "$T/none"); t "add-server: при отказе не советует удалить исходник" eval '! has "$out" "удали" >/dev/null'

out=$(call use_server NL-FREE-12); rc=$?
t "use: код 0" eq "$rc" 0
t "use: конфиг заменён, прежний сохранён" eval 'cmp -s "$CONF" "$T/nl.conf" && cmp -s "$SERVERS/US-MA-301.conf" "$T/us.conf" && [ ! -e "$BASE/wg.conf.new" ]'
t "use: служба перезапущена, сторож прежний" eval 'loaded && [ "$(main_pid)" != "$was" ] && ! grep -q "kill SIGTERM system/$W" "$S/calls"'
t "use: защита не снималась" no grep -qE 'launchctl (bootout|disable)|pfctl .*-F rules|setnetworkserviceenabled .* on' "$S/calls"
t "status: новый сервер" eval 'out=$(command_of status); has "$out" "Сервер VPN: NL-FREE-12" && has "$out" "Можно выбрать: JP-5 US-MA-301"'
call use_server US-MA-301 >/dev/null; t "use: назад" cmp -s "$CONF" "$T/us.conf"

: > "$S/calls"; was=$(main_pid)
for bad in '' ../wg nl-free-12 'NL-FREE-12 x' NL-FREE-12/../JP-5; do
  out=$(call use_server "$bad"); rc=$?; t "use «$bad» отказал" eval '[ "$rc" != 0 ] && has "$out" "укажи сервер"'
done
t "use: сервера нет в списке" no call use_server NL-99 >/dev/null
sed 's/^AllowedIPs.*/AllowedIPs = 10.0.0.0\/8/' "$T/nl.conf" > "$SERVERS/NL-1.conf"; cp "$T/jp.conf" "$SERVERS/NL-2.conf"
for bad in NL-1 NL-2; do t "use: файл $bad испорчен -> отказ" no call use_server "$bad" >/dev/null; done; rm "$SERVERS"/NL-[12].conf
hold; out=$(call use_server JP-5); t "use при занятой метке отказал" has "$out" "ещё выполняется"; kill -KILL "$H"; wait "$H" 2>/dev/null
echo 5 > "$S/lc.code"; t "use: launchd молчит -> отказ" no call use_server JP-5 >/dev/null; rm "$S/lc.code"
t "после отказов ничего не изменилось" eval 'cmp -s "$CONF" "$T/us.conf" && [ ! -e "$BASE/wg.conf.new" ] && eq "$(main_pid)" "$was" && no grep -q "launchctl kill" "$S/calls"'
touch "$S/fail.kill.$M"; t "use: прежняя служба не вышла -> не успех" no call eval 'START_MAX=3; use_server JP-5' >/dev/null; rm "$S/fail.kill.$M"

cp "$T/noname.conf" "$CONF"; was=$(main_pid); call add_servers "$T/jp.conf" >/dev/null
t "конфиг без имени получает имя, служба не тронута" eval 'has "$(command_of status)" "Сервер VPN: XX-1" && eq "$(main_pid)" "$was" && eq "$(tail -n +2 "$CONF")" "$(cat "$T/noname.conf")" && eq "$(stat -f %Lp "$CONF")" 600'
t "и не теряется при смене" eval 'call use_server JP-5 >/dev/null && cmp -s "$CONF" "$T/jp.conf" && eq "$(tail -n +2 "$SERVERS/XX-1.conf")" "$(cat "$T/noname.conf")"'
t "set-conf: файл без имени годится" call set_conf "$T/noname.conf" >/dev/null
rm -rf "$SERVERS"; cp "$T/us.conf" "$CONF"; call set_conf "$T/nl.conf" >/dev/null; t "set-conf: оба сервера в списке" eq "$(list)" "NL-FREE-12.conf US-MA-301.conf "
t "set-conf: негодный файл" eval '! call set_conf /etc/hosts >/dev/null && cmp -s "$CONF" "$T/nl.conf"'
conf '# NL-FREE#12' 192.0.2.21:51820 > "$T/nl2.conf"; out=$(call add_servers "$T/nl2.conf"); t "новый файл нынешнего сервера: подсказка" has "$out" "use NL-FREE-12"
t "status: новый файл ждёт" eval 'has "$(command_of status)" "Новый файл этого сервера ещё не действует: use NL-FREE-12"'
t "нынешний сервер не удалить" no call remove_server NL-FREE-12 >/dev/null
call use_server NL-FREE-12 >/dev/null; t "use: повторный выбор берёт новый файл" eval 'cmp -s "$CONF" "$T/nl2.conf" && ! has "$(command_of status)" "Новый файл" >/dev/null'
t "remove-server" eval 'call remove_server US-MA-301 >/dev/null && eq "$(list)" "NL-FREE-12-OLD.conf NL-FREE-12.conf "'

# Защита выключена: сервер меняется, но ничего не запускается.
call add_servers "$T/jp.conf" >/dev/null; command_of off >/dev/null; : > "$S/calls"
out=$(call use_server JP-5); rc=$?
t "use при выключенной защите" eval 'eq "$rc" 0 && has "$out" "после on" && unloaded && cmp -s "$CONF" "$T/jp.conf" && no grep -qE "launchctl (kill|enable|bootstrap)" "$S/calls"'

# update.sh: старая и новая версии отличаются строкой в конце.
update() { /bin/bash "$SRC/update.sh" "$@" 2>&1; }
installed() { cp "$SRC/vpn-guard.sh" "$BASE/vpn-guard.sh"; echo '# old' >> "$BASE/vpn-guard.sh"; cp "$SRC/local.vpn-guard.plist" "$T/plist"; cp "$SRC/local.vpn-guard-watchdog.plist" "$T/wplist"; }
is_old() { tail -1 "$BASE/vpn-guard.sh" | grep -q '# old' && [ ! -e "$BASE/vpn-guard.sh.new" ]; }
is_new() { cmp -s "$SRC/vpn-guard.sh" "$BASE/vpn-guard.sh" && [ ! -e "$BASE/vpn-guard.sh.old" ] && [ ! -e "$BASE/vpn-guard.sh.new" ]; }
t "update: не установлено -> отказ" no update --yes >/dev/null
protected; installed; was=$(main_pid) w=$(cat "$S/jobs/$W")
update >/dev/null; t "update без --yes ничего не меняет" eval 'is_old && eq "$(main_pid)" "$was"'
hold; update --yes >/dev/null; t "update при занятой метке отказал" is_old; kill -KILL "$H"; wait "$H" 2>/dev/null
: > "$S/calls"; out=$(update --yes); rc=$?
t "update: код 0, файл новый" eval 'eq "$rc" 0 && is_new || { echo "$out"; false; }'
t "update: обе службы новые" eval 'loaded && [ "$(main_pid)" != "$was" ] && [ "$(cat "$S/jobs/$W")" != "$w" ]'
t "update: защита не снималась" no grep -qE 'launchctl (bootout|disable)|pfctl .*-F rules|setnetworkserviceenabled .* on' "$S/calls"
t "update: серверы и конфиг целы" eval 'cmp -s "$CONF" "$T/jp.conf" && eq "$(list)" "JP-5.conf NL-FREE-12-OLD.conf NL-FREE-12.conf "'
installed; touch "$S/job.silent"; out=$(update --yes); rc=$?; rm "$S/job.silent"
t "update: службы молчат -> прежняя версия" eval '[ "$rc" != 0 ] && is_old && has "$out" "возвращаю прежнюю"'
installed; echo failed > "$S/job.mode"; out=$(update --yes); rc=$?; rm "$S/job.mode"
t "update: службы работают, но запрет не подтверждён -> прежняя версия" eval '[ "$rc" != 0 ] && is_old'
echo '# changed' >> "$T/plist"; t "update: другой plist -> отказ" eval '! update --yes >/dev/null && is_old'
installed; "$LAUNCHCTL" bootout "system/$W"; t "update: одна служба -> отказ" eval '! update --yes >/dev/null && is_old'
command_of off >/dev/null; t "update при выключенной защите ничего не запускает" eval 'update --yes >/dev/null && is_new && unloaded'
fi

if [ "$PART" = profiles ]; then
users() { tr '\n' ' ' < "$SETTINGS"; }
both="GUARD_USER=mac OPEN_USER=family "; one="GUARD_USER=mac OPEN_USER= "; all="${one}ALL_USERS=1 "
protected; was=$(cat "$S/jobs/$M"); echo 1 > "$S/fus"
for bad in '' root alias mac 'x y' 'x;id' --none gone "$(printf 'a%.0s' {1..33})" $'home\nroot'; do
  t "profiles second отклоняет «$bad»" no call profiles second "$bad" >/dev/null
done
for bad in 'one x' 'all x' 'second' 'second family x' 'second-user' '--none' ''; do
  t "profiles отклоняет «$bad»" no call profiles $bad >/dev/null
done
t "ошибки до изменения настроек" eval 'eq "$(users)" "$both" && eq "$(cat "$S/jobs/$M")" "$was" && eq "$(cat "$S/fus")" 1'
hold; t "общая метка" no call profiles all >/dev/null; kill -KILL "$H"; wait "$H" 2>/dev/null
echo 5 > "$S/lc.code"; t "неизвестно состояние служб" no call profiles second family >/dev/null; rm "$S/lc.code"
t "при отказе без записи" eval 'eq "$(users)" "$both" && ! grep -q "defaults write" "$S/calls"'
echo 1 > "$TRIAL"; out=$(call profiles all); rc=$?
t "all сохранил первый профиль, убрал второй" eval 'eq "$rc" 0 && eq "$(users)" "$all" && eq "$(stat -f %Lp "$SETTINGS")" 600'
t "перезапущена только служба, запрет остался" eval 'loaded && [ "$(cat "$S/jobs/$M")" != "$was" ] && ! grep -qE "kill SIGTERM system/$W|launchctl (bootout|disable)|pfctl .*-F rules|setnetworkserviceenabled .* on" "$S/calls"'
out=$(command_of status)
t "all: вариант, проба, переключение не проверяется" eval 'has "$out" "Вариант профилей: all" && has "$out" "сеть закрыта во всех профилях" && ! grep -q defaults "$S/calls"'
t "старый процесс при новом файле держит сеть закрытой" eval 'family_free; decide; eq "$WANT" closed'
t "one: прежний формат, проба на месте" eval 'call profiles one >/dev/null && eq "$(users)" "$one" && [ -f "$TRIAL" ]'
out=$(call profiles second family); rc=$?
t "second: прежний формат, выключено переключение, нужна перезагрузка" eval 'eq "$rc" 0 && eq "$(users)" "$both" && has "$out" "Перезагрузи Mac" && eq "$(cat "$S/fus")" 0'
t "status напоминает о перезагрузке" has "$(command_of status)" "перезагрузи Mac"
rm "$RUN/fus-restart"
: > "$S/calls"; out=$(call profiles second guest); rc=$?
t "уже выключено, повторной записи нет" eval 'eq "$rc" 0 && has "$out" "уже выключено" && ! grep -q "defaults write" "$S/calls"'
load_settings "$SETTINGS"; echo guest > "$S/console"; echo 1 > "$S/fus"
for kind in deny ignore fail; do
  touch "$S/fus.$kind"; out=$(call profiles second family); rc=$?; rm "$S/fus.$kind"
  t "ошибка defaults $kind: замены нет" eval '[ "$rc" != 0 ] && has "$out" "не подтверждено" && eq "$(users)" "GUARD_USER=mac OPEN_USER=guest "'
  decide; t "старому профилю закрыто" eq "$WANT" closed
done
t "status предупреждает о незавершённой настройке" has "$(command_of status)" "настройка профилей не завершена"
echo 1 > "$S/fus"; touch "$S/fus.kill"
out=$(command_of profiles 'profiles() { apply_profiles second family; }'); rc=$?; rm "$S/fus.kill"
t "обрыв сразу после defaults" eval 'eq "$rc" 137 && eq "$(cat "$S/fus")" 0 && [ -e "$SETTINGS.new" ]'
decide; t "обычный интернет не открылся прежнему профилю" eq "$WANT" closed
out=$(call profiles second family); rc=$?
t "повтор завершает запись и напоминает о перезагрузке" eval 'eq "$rc" 0 && has "$out" "Перезагрузи Mac" && eq "$(users)" "$both" && [ ! -e "$SETTINGS.new" ]'
was=$(cat "$S/jobs/$M")
out=$(call eval 'mv() { return 1; }; profiles all'); rc=$?
t "ошибка mv не трогает прежний файл или службу" eval '[ "$rc" != 0 ] && eq "$(users)" "$both" && eq "$(cat "$S/jobs/$M")" "$was" && [ -f "$SETTINGS.new" ]'
load_settings "$SETTINGS"; family_free
out=$(call eval 'mv() { command mv "$@" && kill -KILL $$; }; profiles all'); rc=$?
t "обрыв после mv до перезапуска" eval 'eq "$rc" 137 && eq "$(users)" "$all" && eq "$(cat "$S/jobs/$M")" "$was" && [ ! -e "$SETTINGS.new" ]'
decide; t "после обрыва старый процесс не откроет сеть" eq "$WANT" closed
out=$(call eval 'run() { return 1; }; profiles one'); rc=$?
t "сигнал службе не дошёл" eval '[ "$rc" != 0 ] && has "$out" "не перезапущена" && eq "$(users)" "$one"'
t "повтор после обрыва перезапускает службу" eval 'call profiles all >/dev/null && loaded && [ "$(cat "$S/jobs/$M")" != "$was" ]'
command_of off >/dev/null; : > "$S/calls"
t "all при выключенной защите" eval 'call profiles all >/dev/null && eq "$(users)" "$all" && unloaded && ! grep -qE "launchctl (kill|enable|bootstrap)" "$S/calls"'
out=$(command_of off); t "off говорит обо всех" eval 'has "$out" "программы всех профилей" && ! grep -q defaults "$S/calls"'
t "second-user по-прежнему доступен после all" eval 'call second_user family >/dev/null && eq "$(users)" "$both"'
fi

if [ "$PART" = allusers ]; then
for bad in 'OPEN_USER=family\nALL_USERS=1' 'ALL_USERS=0' 'ALL_USERS=1\nALL_USERS=1' 'ALL_USERS=1\nUNKNOWN=1'; do
  printf 'GUARD_USER=mac\n%b\n' "$bad" > "$T/c"
  t "повреждённый вариант отвергнут" no load_settings "$T/c"
done
printf 'GUARD_USER=mac\nOPEN_USER=\nALL_USERS=1\n' > "$SETTINGS"
reset; echo 1 > "$S/fus"; echo error > "$S/session"
for owner in 0:root 499:guest 502:root 501:mac 501:loginwindow 502:502 503:unknown -1:mac 0x501:family ''; do
  echo "$owner" > "$S/owner"; decide; t "all, $owner закрыто" eq "$WANT" closed
done
echo 500:guest > "$S/owner"; tick
t "uid 500 через VPN с DNS" eval 'eq "$MODE" tunnel && has_tun && [ -f "$S/dns" ]'
t "физический выход только к VPN от root, нет открытого режима" eval 'grep -q "port 51820 user root" "$S/pf.rules" && ! grep -q "user 502" "$S/pf.rules" && ! grep -q defaults "$S/calls"'
echo 501:family > "$S/owner"; tick
t "смена обычного профиля сохраняет проверенный туннель" eval 'eq "$MODE" tunnel && eq "$(wc -l < "$S/wgpids" | tr -d " ")" 1 && [ -f "$S/dns" ]'
t "служба подтвердила свой вариант" settings_applied
t "состояние прежней службы не годится" no eval '( ALL_USERS=; settings_applied )'
rm "$S/dns"; tick; t "пропал DNS, сеть закрыта" shut
NEXT_TRY=0; tick; echo 0:root > "$S/owner"; tick
t "окно входа закрывает туннель и убирает DNS" eval 'shut && [ ! -f "$S/dns" ]'
echo 502:mac > "$S/owner"; tick; echo 1 > "$TRIAL"; echo 501:family > "$S/owner"; tick
t "конец пробы закрывает сеть любому профилю" eval 'shut && [ ! -f "$S/dns" ]'
rm "$TRIAL"; tick; rm "$S/owner"; tick 2>/dev/null; t "ошибка чтения консоли закрывает сеть" shut
echo 501:family > "$S/owner"; touch "$PROXYFILE" "$S/px.stuck"; echo "127.0.0.1 17895" > "$S/px.web.Wi-Fi"
tick; t "не убран оставшийся прокси, туннель закрыт" eval 'shut && [ -f "$PROXYFILE" ]'
rm "$S/px.stuck"; tick; t "повтор убрал прокси и вернул VPN" eval 'has_tun && [ ! -f "$PROXYFILE" ]'
protected; echo tunnel > "$S/job.mode"; wait_for 10 grep -q '^mode=tunnel' "$RUN/state"
t "proxy-on в all запрещён" has "$(call proxy_command on)" "прокси приложения недоступен"
printf 'GUARD_USER=mac\nOPEN_USER=\n' > "$SETTINGS"
for kind in web secureweb; do echo "127.0.0.1 17895" > "$S/px.$kind.Wi-Fi"; done
t "при потере метки системная настройка не меняется, all отклонён" eval '! call profiles all >/dev/null && [ -f "$S/px.web.Wi-Fi" ] && ! grep -q ALL_USERS "$SETTINGS"'
touch "$PROXYFILE" "$S/px.stuck"; echo "127.0.0.1 17895" > "$S/px.web.Wi-Fi"
t "свой прокси не убирается -> all не включается" eval '! call profiles all >/dev/null && [ -f "$PROXYFILE" ] && ! grep -q ALL_USERS "$SETTINGS"'
rm "$S/px.stuck"; t "при переходе к all прокси убран" eval 'call profiles all >/dev/null && [ ! -e "$PROXYFILE" ] && [ ! -e "$S/px.web.Wi-Fi" ]'
fi

if [ "$PART" = second ]; then
users() { tr '\n' ' ' < "$SETTINGS"; }
both="GUARD_USER=mac OPEN_USER=family "; one="GUARD_USER=mac OPEN_USER= "
protected; was=$(cat "$S/jobs/$M")
out=$(call second_user --none); rc=$?
t "second-user --none: убран" eval 'eq "$rc" 0 && has "$out" "Второй профиль убран" && eq "$(users)" "$one"'
t "second-user: служба перезапущена, защита не снималась" eval 'loaded && [ "$(cat "$S/jobs/$M")" != "$was" ] && no grep -qE "launchctl (bootout|disable)|pfctl .*-F rules|setnetworkserviceenabled .* on" "$S/calls"'
echo 1 > "$S/fus"; out=$(command_of status)
t "status: второго профиля нет, переключение не важно" eval 'has "$out" "Профиль с VPN: mac" && has "$out" "Второй профиль: не задан" && no has "$out" "ереключение" && no has "$out" "mac: "' >/dev/null
out=$(call second_user family); t "second-user: задан, о переключении сказано" eval 'eq "$(users)" "$both" && has "$out" "быстрое переключение" && has "$(command_of status)" "Второй профиль: family"'
was=$(cat "$S/jobs/$M")
for bad in '' mac 'a b' nouser; do t "second-user «$bad» отказал" no call second_user "$bad" >/dev/null; done
hold; t "second-user при занятой метке отказал" no call second_user --none >/dev/null; kill -KILL "$H"; wait "$H" 2>/dev/null
echo 5 > "$S/lc.code"; t "second-user: launchd молчит -> отказ" no call second_user --none >/dev/null; rm "$S/lc.code"
t "после отказов ничего не изменилось" eval 'eq "$(users)" "$both" && eq "$(cat "$S/jobs/$M")" "$was" && [ ! -e "$SETTINGS.new" ]'
# Второй профиль удалили из macOS: защита закрыта, но убрать его можно.
printf 'GUARD_USER=mac\nOPEN_USER=gone\n' > "$SETTINGS"; t "исчезнувший профиль можно убрать" eval 'call second_user --none >/dev/null && eq "$(users)" "$one"'
echo 'EVIL=1' > "$SETTINGS"; t "испорченные настройки не перезаписаны" eval '! call second_user family >/dev/null && eq "$(users)" "EVIL=1 "'
printf 'GUARD_USER=mac\nOPEN_USER=\n' > "$SETTINGS"; command_of off >/dev/null; : > "$S/calls"
t "second-user при выключенной защите ничего не запускает" eval 'call second_user family >/dev/null && eq "$(users)" "$both" && unloaded && no grep -qE "launchctl (kill|enable|bootstrap)" "$S/calls"'

# Установка без второго профиля.
/bin/bash "$SRC/uninstall.sh" --yes >/dev/null 2>&1
for f in wg wggo; do printf '#!/bin/sh\n' > "$T/$f"; chmod +x "$T/$f"; done; conf > "$T/new.conf"
out=$(/bin/bash "$SRC/install.sh" --wg-conf "$T/new.conf" --wg "$T/wg" --wireguard-go "$T/wggo" --guard-user mac --yes 2>&1); rc=$?
t "install без второго профиля" eval 'eq "$rc" 0 && eq "$(users)" "$one" && loaded && has "$out" "Второго профиля нет"'
t "install: пустое имя второго профиля -> отказ" has "$(/bin/bash "$SRC/install.sh" --guard-user mac --open-user "" 2>&1)" "нет значения"
fi

if [ "$PART" = proxy ]; then
px() { cat "$S"/px.*web.* 2>/dev/null | sort | uniq -c | tr -s ' ' | tr '\n' ';'; }
ours=" 4 127.0.0.1 17895;"   # две включённые службы, по два вида
protected; echo tunnel > "$S/job.mode"; wait_for 10 grep -q '^mode=tunnel' "$RUN/state"
rm -f "$NETFILE" "$S/down"; sed -i '' -E 's/^off (Wi-Fi|USB)/on \1/' "$S/services"
t "status: прокси выключен" eval 'has "$(command_of status)" "Прокси: выключен"'
was=$(cat "$S/pf.rules"); : > "$S/calls"
out=$(call proxy_command on); rc=$?
t "proxy-on: включён" eval 'eq "$rc:$out" "0:Прокси включён" && eq "$(px)" "$ours" && [ -f "$PROXYFILE" ]'
t "proxy-on: выключенную службу и VPN Proton не тронул" no grep -qE 'set.*proxy (Old Adapter|ProtonVPN)' "$S/calls"
t "proxy-on: правила pf прежние" eq "$(cat "$S/pf.rules")" "$was"
t "status: прокси включён" eval 'has "$(command_of status)" "Прокси: включён"'
t "proxy-on: повтор безвреден" eval 'call proxy_command on >/dev/null && eq "$(px)" "$ours"'
echo "192.0.2.77 8080" > "$S/px.web.Old Adapter"
t "proxy-off: убрана только наша настройка" eval 'eq "$(call proxy_command off)" "Прокси выключен" && eq "$(px)" " 1 192.0.2.77 8080;" && [ ! -f "$PROXYFILE" ]'
: > "$S/calls"; t "proxy-off: повтор ничего не меняет" eval 'call proxy_command off >/dev/null && ! grep -q "networksetup.*-set" "$S/calls"'
rm -f "$S"/px.*; call proxy_command on >/dev/null; rm "$PROXYFILE"; t "proxy-off: метка пропала, а настройка осталась -> убрана" eval 'call proxy_command off >/dev/null && [ -z "$(px)" ]'
echo "192.0.2.77 8080" > "$S/px.web.Old Adapter"
rm -f "$S"/px.*

for v in 'HTTPEnable : 1' 'SOCKSEnable : 1' 'ProxyAutoConfigEnable : 1'; do echo "  $v" > "$S/px.system"
  out=$(call proxy_command on); rc=$?; t "чужой прокси (${v% : 1}) -> отказ" eval '[ "$rc" != 0 ] && has "$out" "другой прокси" && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'; done
t "status: чужой прокси" eval 'has "$(command_of status)" "Прокси: в macOS стоит другой"'; rm "$S/px.system"
echo "192.0.2.77 8080" > "$S/px.secureweb.USB 10_100 LAN"; out=$(call proxy_command on); rc=$?
t "чужой прокси на другой сетевой службе не затёрт" eval '[ "$rc" != 0 ] && has "$out" "стоит другой прокси" && eq "$(px)" " 1 192.0.2.77 8080;" && [ ! -f "$PROXYFILE" ]'; rm -f "$S"/px.*
touch "$S/px.ignored"; out=$(call proxy_command on); rc=$?; rm "$S/px.ignored"
t "macOS не применила -> отказ, всё убрано" eval '[ "$rc" != 0 ] && has "$out" "Настройка возвращена" && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
touch "$S/px.fail"; out=$(call proxy_command on); rc=$?; rm "$S/px.fail"
t "networksetup отказал -> отказ, всё убрано" eval '[ "$rc" != 0 ] && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
call proxy_command on >/dev/null
for v in stuck noread code; do touch "$S/px.$v"; out=$(call proxy_command off); rc=$?; rm "$S/px.$v"
  t "proxy-off ($v): не убран -> не успех, метка осталась" eval '[ "$rc" != 0 ] && [ -f "$PROXYFILE" ]'; done
hold; t "при занятой метке отказ" no call proxy_command off >/dev/null; kill -KILL "$H"; wait "$H" 2>/dev/null
out=$(call off); rc=$?; t "off убирает прокси" eval 'eq "$rc" 0 && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
out=$(call proxy_command on); rc=$?; t "защита выключена -> прокси не включить" eval '[ "$rc" != 0 ] && has "$out" "поверх работающего VPN" && [ -z "$(px)" ]'

start_tunnel; WHY=; proxy_on; t "прокси стоит" eq "$(px)" "$ours"
tick; touch "$S/relay.dead"; tick; tick; rm "$S/relay.dead"; tick; t "посредник пропал ненадолго: прокси на месте" eq "$(px)" "$ours"
touch "$S/relay.dead"; tick; tick; tick; t "приложение закрылось, не убрав прокси: убирает служба, VPN работает" eval 'eq "$MODE" tunnel && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
rm "$S/relay.dead"; proxy_on; touch "$S/relay.dead"
# Идёт команда, например proxy-on снова открытого приложения: уборка стёрла бы её метку.
hold; for v in 1 2 3 4; do tick; done; t "идёт команда: служба прокси не трогает" eval 'eq "$(px)" "$ours" && [ -f "$PROXYFILE" ]'
kill -KILL "$H"; wait "$H" 2>/dev/null; tick; t "команда закончилась: прокси убран" eval '[ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
rm "$S/relay.dead"; proxy_on
echo closed > "$S/hs"; tick; t "VPN пропал: прокси остаётся, сеть закрыта" eval 'shut && eq "$(px)" "$ours"'
family_free; NEXT_TRY=0; tick; tick; t "второй профиль: прокси убран" eval 'eq "$MODE" open && [ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
start_tunnel; proxy_on; touch "$S/px.stuck"; family_free; tick; tick
t "прокси не убирается -> сеть всё равно по правилам" eval 'eq "$MODE" open && [ -f "$PROXYFILE" ]'
rm "$S/px.stuck"; tick; t "и убирается при следующей попытке" eval '[ -z "$(px)" ] && [ ! -f "$PROXYFILE" ]'
fi

if [ "$PART" = setup ]; then
# Непонятный владелец метки: ни одна команда не начинается.
idle() { ! grep -qE 'launchctl (enable|disable|bootout|bootstrap)|pfctl .*-F|-setnetwork' "$S/calls"; }
protected; rm -f "$LOCK"; mkdir "$LOCK"; for c in on off; do t "метка - не файл: $c отказал" no command_of "$c" >/dev/null; done; rmdir "$LOCK"
for c in on off; do t "lockf ответил непонятно: $c отказал" no command_of "$c" 'LOCKF=/usr/bin/false' >/dev/null; done
( exec 3<"$HERE/SKILL.md"; command_of on 'STAT=/usr/bin/false' ) >/dev/null; t "stat молчит, дескриптор 3 чужой: on отказал" no eq "$?" 0 >/dev/null
t "после отказов ничего не тронуто" eval 'idle && loaded && wifi off'
( exec 3<"$HERE/SKILL.md"; command_of on ) >/dev/null; t "чужой дескриптор 3 не мешает" eq "$?" 0
# Метку ждали, а файл удалили.
protected; ( exec 3<>"$LOCK"; "$LOCKF" -s -t 5 3 || exit 1; touch "$T/held"; sleep 1; rm -f "$LOCK" ) & P=$!
wait_for 5 test -f "$T/held"; out=$(command_of on); rc=$?; wait "$P"
t "метка удалена во время ожидания -> отказ" eval '[ "$rc" != 0 ] && idle && has "$out" "заменён"'

# set-conf, install.sh и uninstall.sh целиком.
for f in wg wggo; do printf '#!/bin/sh\n' > "$T/$f"; chmod +x "$T/$f"; done
conf > "$T/new.conf"
setup() { /bin/bash "$SRC/install.sh" --wg-conf "$T/new.conf" --wg "$T/wg" --wireguard-go "$T/wggo" --guard-user mac --open-user family --yes 2>&1; }

protected; touch "$T/plist" "$T/wplist"; hold; cp "$CONF" "$T/conf.was"
out=$(HERE=$SRC; command_of 'set_conf_new' "set_conf_new() { set_conf '$T/new.conf'; }"); rc=$?
t "set-conf при занятой метке отказал" eval '[ "$rc" != 0 ] && has "$out" "ещё выполняется" && cmp -s "$CONF" "$T/conf.was" && [ ! -e "$BASE/wg.conf.new" ]'
out=$(/bin/bash "$SRC/uninstall.sh" --yes 2>&1); rc=$?
t "uninstall при занятой метке отказал" eval '[ "$rc" != 0 ] && has "$out" "ещё выполняется"'
t "uninstall ничего не тронул" eval 'idle && loaded && [ -f "$CONF" ] && [ -f "$T/plist" ]'
out=$(setup); t "install поверх установленного отказал" eval 'has "$out" "уже установлено" && loaded'
kill -KILL "$H"; wait "$H" 2>/dev/null
out=$(HERE=$SRC; command_of 'set_conf_new' "set_conf_new() { set_conf '$T/new.conf'; }"); t "set-conf со свободной меткой" eq "$?" 0
# off внутри uninstall берёт ту же метку второй раз: взаимной блокировки нет.
MAXSEC=20; t "uninstall прошёл, метка взята дважды" fast x eval '/bin/bash "$SRC/uninstall.sh" --yes > "$T/un.out" 2>&1 || { cat "$T/un.out"; false; }'
t "uninstall: всё удалено, сеть открыта" eval 'unloaded && wifi on && [ ! -e "$BASE" ] && [ ! -e "$T/plist" ] && eq "$(disabled_count)" 0'
MAXSEC=25; t "install прошёл, метка взята один раз" fast x eval 'setup > "$T/in.out" || { cat "$T/in.out"; false; }'
t "install: обе службы работают, метка свободна" eval 'loaded && "$LOCKF" -s -k -t 0 "$LOCK" /usr/bin/true'
/bin/bash "$SRC/uninstall.sh" --yes >/dev/null 2>&1
# Папку между проверкой и установкой создала другая установка: её файлы откат не трогает.
sed 's/^\. "\$SRC\/vpn-guard.sh"$/&; mkdir() { command mkdir -p "$BASE"; : > "$BASE\/other"; command mkdir "$@"; }/' "$SRC/install.sh" > "$SRC/race.sh"
out=$(/bin/bash "$SRC/race.sh" --wg-conf "$T/new.conf" --wg "$T/wg" --wireguard-go "$T/wggo" --guard-user mac --yes 2>&1); rc=$?
t "две установки сразу: чужая не откатывается" eval '[ "$rc" != 0 ] && has "$out" "другая установка" && [ -f "$BASE/other" ] && ! has "$out" "Откат" >/dev/null'; rm -rf "$BASE"
# Служба не стартует: откат внутри install берёт метку повторно и тоже не зависает.
touch "$S/fail.bootstrap.$M"; out=$(setup); rc=$?
t "install с ошибкой откатился" eval '[ "$rc" != 0 ] && has "$out" "Откат выполнен" && unloaded && [ ! -e "$BASE" ]'
# Вывод закрылся после плана, но раньше отката, как при Ctrl-C с «| tee». Последняя строка плана - сумма wggo.
: > "$S/calls"; setup | sed '/wggo$/q' >/dev/null; t "install дошёл до запуска служб" grep -q 'launchctl bootstrap' "$S/calls"
t "install: закрытый вывод не обрывает откат" eval 'unloaded && [ ! -e "$BASE" ] && [ ! -e "$T/plist" ]'
fi

# R12: off убит перед каждым изменяющим шагом. Шагов девять, части делят их между собой.
case "$PART" in crash*)
n=${PART#crash}
while [ "$n" -le 9 ]; do
  for then in off on; do
    protected; echo "$n" > "$S/killat"; ( command_of off ) >/dev/null 2>&1; rc=$?; rm "$S/killat"
    t "R12: обрыв перед шагом $n сработал" eq "$rc" 137
    # Последний шаг - второй disable: к нему первый уже сделан, а оставшаяся служба вернёт защиту после перезагрузки.
    if [ "$n" -lt 9 ]; then t "R12.$n: автозапуск обеих служб цел" eq "$(disabled_count)" 0
    else t "R12.$n: автозапуск основной службы цел" test ! -f "$S/disabled.$M"; fi
    if [ "$n" -le 5 ]; then t "R12.$n: сеть ещё закрыта" eval 'services_off && [ -s "$NETFILE" ]'; fi
    t "R12.$n: повтор $then проходит" command_of "$then" >/dev/null
    if [ "$then" = off ]; then t "R12.$n: выключено полностью" eval 'unloaded && wifi on && eq "$(disabled_count)" 2'
    else t "R12.$n: защита вернулась" eval 'loaded && eq "$(disabled_count)" 0'; fi
  done
  n=$((n+3))
done
if [ "$PART" = crash1 ]; then
  protected; echo 99 > "$S/killat"; command_of off >/dev/null; rm "$S/killat"; t "R12: шагов ровно девять" eq "$(cat "$S/step")" 9
fi ;;
esac

echo "Прошло: $PASS, не прошло: $FAIL"
[ "$FAIL" = 0 ]
